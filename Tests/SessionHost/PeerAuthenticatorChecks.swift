import ApelinCore
import Darwin
import Foundation

// PeerAuthenticator fast path and generic container-mirror verification checks.

func peerAuthenticatorChecks() throws {
    let uid = getuid()
    let base = scratchPath + "/peer-auth-\(UUID().uuidString)"
    let installRoot = base + "/root"
    let containerAppsRoot = base + "/containers/Bundle/Application"
    let installedApp = installRoot + "/Applications/Apelin.app"
    let installedExec = installedApp + "/Apelin"
    let validUUID = "12345678-1234-4321-89AB-1234567890AB"
    let lowerUUID = "abcdef01-2345-4678-9abc-def012345678"

    func setDirPermissions(_ root: String, mode: mode_t = 0o755) {
        var current = root
        let enumerator = FileManager.default.enumerator(atPath: root)
        chmod(current, mode)
        while let rel = enumerator?.nextObject() as? String {
            current = root + "/" + rel
            var st = stat()
            if lstat(current, &st) == 0, st.st_mode & S_IFMT == S_IFDIR {
                chmod(current, mode)
            }
        }
    }

    func writeBytes(_ path: String, _ data: Data, mode: mode_t = 0o644) {
        let dir = (path as NSString).deletingLastPathComponent
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: data)
        chmod(path, mode)
    }

    func makeSymlink(_ target: String, at path: String) {
        let dir = (path as NSString).deletingLastPathComponent
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        _ = unlink(path)
        precondition(symlink(target, path) == 0, "symlink \(path) -> \(target) failed")
        // Ensure symlink itself is not group/world writable regardless of process umask.
        lchmod(path, 0o755)
    }

    func populateBundle(at appDir: String, execByte: UInt8 = 0xAA, frameworkByte: UInt8 = 0xBB, plistVersion: String = "1.0") {
        try? FileManager.default.removeItem(atPath: appDir)
        let largePayload = Data(repeating: execByte, count: 150 * 1024)
        writeBytes(appDir + "/Apelin", largePayload, mode: 0o755)
        write(appDir + "/Info.plist", "<plist><string>\(plistVersion)</string></plist>\n", mode: 0o644)
        writeBytes(appDir + "/Frameworks/Helper.framework/Versions/A/Helper", Data(repeating: frameworkByte, count: 4096), mode: 0o755)
        makeSymlink("A", at: appDir + "/Frameworks/Helper.framework/Versions/Current")
        makeSymlink("Versions/Current/Helper", at: appDir + "/Frameworks/Helper.framework/Helper")
        setDirPermissions(appDir, mode: 0o755)
    }

    try FileManager.default.createDirectory(atPath: containerAppsRoot, withIntermediateDirectories: true)
    populateBundle(at: installedApp)

    let auth = PeerAuthenticator(installRoot: installRoot, trustedOwner: uid, containerAppsRoot: containerAppsRoot)

    // 1. Fast path succeeds without invoking container-mirror hashing.
    check(auth.isAuthorizedClientPath(installedExec) && auth.mirror.hashVerificationCount == 0, "fast path authorizes installed executable without mirror hashing")

    // Fast path rejects non-executable or group/world writable executable.
    chmod(installedExec, 0o644)
    check(!auth.isAuthorizedClientPath(installedExec), "fast path rejects non-executable installed binary")
    chmod(installedExec, 0o775)
    check(!auth.isAuthorizedClientPath(installedExec), "fast path rejects group-writable installed binary")
    chmod(installedExec, 0o757)
    check(!auth.isAuthorizedClientPath(installedExec), "fast path rejects world-writable installed binary")
    chmod(installedExec, 0o755)

    // 2. Valid mirror copy under <containerAppsRoot>/<UUID>/Apelin.app succeeds and caches.
    let containerApp = containerAppsRoot + "/" + validUUID + "/Apelin.app"
    let containerExec = containerApp + "/Apelin"
    populateBundle(at: containerApp)
    check(auth.isAuthorizedClientPath(containerExec), "valid container mirror copy succeeds")
    check(auth.mirror.hashVerificationCount == 1, "first mirror verification computes SHA-256 digests")
    check(auth.isAuthorizedClientPath(containerExec) && auth.mirror.hashVerificationCount == 1, "subsequent unchanged connection hits metadata cache")

    let lowerContainerApp = containerAppsRoot + "/" + lowerUUID + "/Apelin.app"
    populateBundle(at: lowerContainerApp)
    check(auth.isAuthorizedClientPath(lowerContainerApp + "/Apelin"), "lowercase RFC 4122 UUID container mirror succeeds")
    check(auth.mirror.hashVerificationCount == 2, "distinct container bundle path hashes independently")

    // 3. Modified main executable (same byte size and different byte size) is rejected and invalidates cache.
    usleep(5000)
    writeBytes(containerExec, Data(repeating: 0xCC, count: 150 * 1024), mode: 0o755)
    check(!auth.isAuthorizedClientPath(containerExec), "modified main executable with identical length is rejected")
    writeBytes(containerExec, Data(repeating: 0xAA, count: 1024), mode: 0o755)
    check(!auth.isAuthorizedClientPath(containerExec), "modified main executable with different length is rejected")
    populateBundle(at: containerApp)
    check(auth.isAuthorizedClientPath(containerExec) && auth.mirror.hashVerificationCount == 3, "restored container mirror re-hashes and succeeds")

    // 4. Modified nested file under Frameworks/ or Info.plist is rejected.
    usleep(5000)
    writeBytes(containerApp + "/Frameworks/Helper.framework/Versions/A/Helper", Data(repeating: 0xDD, count: 4096), mode: 0o755)
    check(!auth.isAuthorizedClientPath(containerExec), "modified nested framework binary with identical length is rejected")
    populateBundle(at: containerApp)
    write(containerApp + "/Info.plist", "<plist><string>2.0</string></plist>\n", mode: 0o644)
    check(!auth.isAuthorizedClientPath(containerExec), "modified Info.plist is rejected")
    populateBundle(at: containerApp)
    check(auth.isAuthorizedClientPath(containerExec), "clean mirror succeeds after restoring Info.plist")

    // Updating installed bundle invalidates cache and rejects stale container copy.
    usleep(5000)
    write(installedApp + "/Info.plist", "<plist><string>9.9</string></plist>\n", mode: 0o644)
    check(!auth.isAuthorizedClientPath(containerExec), "updating installed bundle invalidates cache and rejects stale container")
    populateBundle(at: installedApp)
    check(auth.isAuthorizedClientPath(containerExec), "matching installed bundle re-verifies cleanly")

    // 5. Extra unexpected file or missing file inside container bundle is rejected.
    write(containerApp + "/Frameworks/Injected.dylib", "evil", mode: 0o755)
    check(!auth.isAuthorizedClientPath(containerExec), "extra unexpected dylib inside container bundle is rejected")
    try FileManager.default.removeItem(atPath: containerApp + "/Frameworks/Injected.dylib")
    check(auth.isAuthorizedClientPath(containerExec), "removing extra file restores mirror validity")

    try FileManager.default.removeItem(atPath: containerApp + "/Info.plist")
    check(!auth.isAuthorizedClientPath(containerExec), "missing file inside container bundle is rejected")
    populateBundle(at: containerApp)

    // 6. Wrong owner (non-trusted uid) or group/world writable permissions are rejected.
    let untrustedOwnerAuth = PeerAuthenticator(installRoot: installRoot, trustedOwner: uid + 1, containerAppsRoot: containerAppsRoot)
    check(!untrustedOwnerAuth.isAuthorizedClientPath(installedExec), "wrong owner rejects fast path")
    check(!untrustedOwnerAuth.isAuthorizedClientPath(containerExec), "wrong owner rejects container mirror")

    // Default production trustedOwner is root (0); non-root test files must be rejected.
    if uid != 0 {
        let rootAuth = PeerAuthenticator(installRoot: installRoot, containerAppsRoot: containerAppsRoot)
        check(!rootAuth.isAuthorizedClientPath(installedExec), "default root trustedOwner rejects non-root fast path")
        check(!rootAuth.isAuthorizedClientPath(containerExec), "default root trustedOwner rejects non-root container mirror")
    }

    chmod(containerApp + "/Info.plist", 0o664)
    check(!auth.isAuthorizedClientPath(containerExec), "group-writable file in container bundle is rejected")
    chmod(containerApp + "/Info.plist", 0o646)
    check(!auth.isAuthorizedClientPath(containerExec), "world-writable file in container bundle is rejected")
    chmod(containerApp + "/Info.plist", 0o644)

    chmod(containerApp + "/Frameworks", 0o775)
    check(!auth.isAuthorizedClientPath(containerExec), "group-writable nested directory in container bundle is rejected")
    chmod(containerApp + "/Frameworks", 0o755)

    chmod(containerApp, 0o757)
    check(!auth.isAuthorizedClientPath(containerExec), "world-writable root .app directory in container bundle is rejected")
    chmod(containerApp, 0o755)

    chmod(installedApp + "/Info.plist", 0o664)
    check(!auth.isAuthorizedClientPath(containerExec), "group-writable file in installed bundle is rejected")
    chmod(installedApp + "/Info.plist", 0o644)
    check(auth.isAuthorizedClientPath(containerExec), "restored permissions allow mirror again")

    // 7. Invalid UUIDs, path traversal, symlinked bundle paths, and wrong app names are rejected.
    let badUUIDs = [
        "not-a-uuid",
        ".jbroot-0123456789ABCDEF",
        "12345678-1234-4321-89AB-1234567890A", // 35 chars
        "12345678-1234-4321-89AB-1234567890ABC", // 37 chars
        "12345678-1234-4321-89AG-1234567890AB", // non-hex G
        "123456781234-4321-89AB-1234567890AB-", // misplaced hyphens
    ]
    for bad in badUUIDs {
        let badApp = containerAppsRoot + "/" + bad + "/Apelin.app"
        populateBundle(at: badApp)
        check(!auth.isAuthorizedClientPath(badApp + "/Apelin"), "invalid UUID '\(bad)' is rejected")
    }

    let traversalPaths = [
        "\(containerAppsRoot)/\(validUUID)/../\(validUUID)/Apelin.app/Apelin",
        "\(containerAppsRoot)/\(validUUID)/./Apelin.app/Apelin",
        "\(containerAppsRoot)/\(validUUID)//Apelin.app/Apelin",
        "\(containerAppsRoot)/\(validUUID)/Apelin.app/Apelin/",
        "\(containerAppsRoot)/\(validUUID)/Apelin.app/Apelin\0",
    ]
    for path in traversalPaths {
        check(!auth.isAuthorizedClientPath(path), "path traversal or non-canonical path rejected")
    }

    // Wrong bundle name under valid UUID.
    let otherApp = containerAppsRoot + "/" + validUUID + "/Other.app"
    populateBundle(at: otherApp)
    check(!auth.isAuthorizedClientPath(otherApp + "/Apelin"), "non-Apelin bundle name under valid UUID is rejected")

    // Symlinked UUID directory or symlinked Apelin.app directory is rejected.
    let symlinkUUID = "22222222-2222-4222-8222-222222222222"
    makeSymlink(containerAppsRoot + "/" + validUUID, at: containerAppsRoot + "/" + symlinkUUID)
    check(!auth.isAuthorizedClientPath(containerAppsRoot + "/" + symlinkUUID + "/Apelin.app/Apelin"), "symlinked UUID directory is rejected")

    let symlinkAppUUID = "33333333-3333-4333-8333-333333333333"
    try FileManager.default.createDirectory(atPath: containerAppsRoot + "/" + symlinkAppUUID, withIntermediateDirectories: true)
    makeSymlink(installedApp, at: containerAppsRoot + "/" + symlinkAppUUID + "/Apelin.app")
    check(!auth.isAuthorizedClientPath(containerAppsRoot + "/" + symlinkAppUUID + "/Apelin.app/Apelin"), "symlinked Apelin.app bundle is rejected")

    // 8. Symlink security inside bundles: absolute, .. escape, chained .. escape, mismatched target, and special files.
    let symlinkCaseUUID = "44444444-4444-4444-8444-444444444444"
    let symContainerApp = containerAppsRoot + "/" + symlinkCaseUUID + "/Apelin.app"
    let symContainerExec = symContainerApp + "/Apelin"
    populateBundle(at: symContainerApp)

    // Mismatched symlink target in container bundle.
    makeSymlink("B", at: symContainerApp + "/Frameworks/Helper.framework/Versions/Current")
    check(!auth.isAuthorizedClientPath(symContainerExec), "mismatched symlink target is rejected")

    // Absolute symlink target even when present identically on both sides.
    populateBundle(at: installedApp)
    populateBundle(at: symContainerApp)
    makeSymlink("/etc/hosts", at: installedApp + "/AbsLink")
    makeSymlink("/etc/hosts", at: symContainerApp + "/AbsLink")
    check(!auth.isAuthorizedClientPath(symContainerExec), "absolute symlink inside bundle is rejected")

    // Relative symlink escaping bundle via '..' even when identical on both sides.
    populateBundle(at: installedApp)
    populateBundle(at: symContainerApp)
    makeSymlink("../../outside", at: installedApp + "/Frameworks/Escape")
    makeSymlink("../../outside", at: symContainerApp + "/Frameworks/Escape")
    check(!auth.isAuthorizedClientPath(symContainerExec), "relative symlink escaping bundle via '..' is rejected")

    // Chained symlinks escaping bundle via '..' (a/b -> .., a/c -> b/..).
    populateBundle(at: installedApp)
    populateBundle(at: symContainerApp)
    makeSymlink("..", at: installedApp + "/Sub/Back")
    makeSymlink("Back/..", at: installedApp + "/Sub/ChainEscape")
    makeSymlink("..", at: symContainerApp + "/Sub/Back")
    makeSymlink("Back/..", at: symContainerApp + "/Sub/ChainEscape")
    setDirPermissions(installedApp, mode: 0o755)
    setDirPermissions(symContainerApp, mode: 0o755)
    check(!auth.isAuthorizedClientPath(symContainerExec), "chained symlink escaping bundle via '..' is rejected")

    // Special file type (FIFO) rejected even when present identically on both sides.
    populateBundle(at: installedApp)
    populateBundle(at: symContainerApp)
    precondition(mkfifo(installedApp + "/pipe", 0o644) == 0 && mkfifo(symContainerApp + "/pipe", 0o644) == 0)
    check(!auth.isAuthorizedClientPath(symContainerExec), "special file type (FIFO) inside bundle is rejected")

    // Missing installed bundle rejects container mirror.
    populateBundle(at: symContainerApp)
    try FileManager.default.removeItem(atPath: installedApp)
    check(!auth.isAuthorizedClientPath(symContainerExec), "missing installed canonical bundle rejects container mirror")
}
