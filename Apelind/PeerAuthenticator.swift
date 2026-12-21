import ApelinCore
import ApelinProtocol
import CommonCrypto
import Darwin
import Foundation
import XPC

/// Authenticates peer before decoding any request: euid (root/mobile), entitlements, and root-owned client binary.
struct PeerAuthenticator {
    private static let requiredEntitlements = [
        AppProtocol.clientEntitlement,
        "com.apple.private.security.no-sandbox",
        "platform-application",
    ]

    let installRoot: String
    let trustedOwner: uid_t
    let mirror: ContainerBundleMirror

    init(
        installRoot: String,
        trustedOwner: uid_t = 0,
        containerAppsRoot: String = ContainerBundleMirror.defaultAppsRoot,
    ) {
        self.installRoot = installRoot
        self.trustedOwner = trustedOwner
        mirror = ContainerBundleMirror(trustedOwner: trustedOwner, containerAppsRoot: containerAppsRoot)
    }

    func authenticate(_ connection: xpc_connection_t) -> Bool {
        var token = audit_token_t()
        daemonConnectionAuditToken(connection, &token)
        let euid = token.val.1
        let pid = Int32(bitPattern: token.val.5)
        guard pid > 1, euid == 0 || euid == SpawnIdentity.mobile.uid,
              Self.requiredEntitlements.allSatisfy({ tokenHasEntitlement($0, token: &token) }),
              let path = executablePath(pid: pid) else { return false }
        return isAuthorizedClientPath(path)
    }

    func isAuthorizedClientPath(_ clientPath: String) -> Bool {
        if isDirectInstalledClient(clientPath) {
            return true
        }
        return isVerifiedContainerMirror(clientPath)
    }

    private func isDirectInstalledClient(_ clientPath: String) -> Bool {
        AppProtocol.clientPaths.contains { CanonicalPath.resolve(bootstrapPath($0, installRoot: installRoot)) == clientPath }
            && isTrustedExecutable(clientPath)
    }

    private func isVerifiedContainerMirror(_ clientPath: String) -> Bool {
        guard !CanonicalPath.containsNUL(clientPath),
              let canonicalClientPath = CanonicalPath.resolve(clientPath),
              canonicalClientPath == clientPath,
              isTrustedExecutable(canonicalClientPath)
        else { return false }

        for relativeClientPath in AppProtocol.clientPaths {
            guard let layout = ClientBundleLayout(relativeClientPath: relativeClientPath),
                  let containerBundlePath = mirror.containerBundlePath(
                      forClientPath: canonicalClientPath,
                      bundleName: layout.bundleName,
                      executableName: layout.executableName,
                  )
            else { continue }

            let installedExecRaw = bootstrapPath(relativeClientPath, installRoot: installRoot)
            let installedBundleRaw = bootstrapPath(layout.bundleRelativePath, installRoot: installRoot)
            guard let installedExecPath = CanonicalPath.resolve(installedExecRaw),
                  let installedBundlePath = CanonicalPath.resolve(installedBundleRaw),
                  installedExecPath == "\(installedBundlePath)/\(layout.executableName)",
                  isTrustedExecutable(installedExecPath)
            else { continue }

            if mirror.verifyExactMirror(installedBundlePath: installedBundlePath, containerBundlePath: containerBundlePath) {
                return true
            }
        }
        return false
    }

    private func isTrustedExecutable(_ path: String) -> Bool {
        if trustedOwner == 0 {
            return isRootOwnedExecutable(path)
        }
        var metadata = stat()
        guard stat(path, &metadata) == 0 else { return false }
        return metadata.st_uid == trustedOwner && metadata.st_mode & S_IFMT == S_IFREG
            && metadata.st_mode & S_IXUSR != 0 && metadata.st_mode & (S_IWGRP | S_IWOTH) == 0
    }
}

private struct ClientBundleLayout {
    let bundleRelativePath: String
    let bundleName: String
    let executableName: String

    init?(relativeClientPath: String) {
        guard !CanonicalPath.containsNUL(relativeClientPath), relativeClientPath.hasPrefix("/") else { return nil }
        let parts = relativeClientPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts.first == "" else { return nil }
        let exec = String(parts[parts.count - 1])
        let bundle = String(parts[parts.count - 2])
        guard !exec.isEmpty, bundle.hasSuffix(".app"), bundle.count > 4 else { return nil }
        bundleRelativePath = "/" + parts[1 ..< (parts.count - 1)].joined(separator: "/")
        bundleName = bundle
        executableName = exec
    }
}

/// Verifies that a container-hosted `.app` bundle is a root-owned, non-group/world-writable,
/// byte-for-byte mirror of the canonical installed `.app` bundle, caching verified tree metadata.
final class ContainerBundleMirror: @unchecked Sendable {
    static let defaultAppsRoot = "/private/var/containers/Bundle/Application"

    private static let maxDirectoryDepth = 64
    private static let maxSymlinkExpansions = 40
    private static let maxCacheEntries = 16
    private static let hashChunkBytes = 64 * 1024

    private enum EntryKind: Equatable {
        case directory
        case regular
        case symlink
    }

    private struct EntryMetadata: Equatable {
        let relativePath: String
        let kind: EntryKind
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let mode: mode_t
        let symlinkTarget: String?

        init(relativePath: String, kind: EntryKind, stat info: stat, symlinkTarget: String?) {
            self.relativePath = relativePath
            self.kind = kind
            dev = info.st_dev
            ino = info.st_ino
            size = info.st_size
            mtimeSec = info.st_mtimespec.tv_sec
            mtimeNsec = info.st_mtimespec.tv_nsec
            ctimeSec = info.st_ctimespec.tv_sec
            ctimeNsec = info.st_ctimespec.tv_nsec
            mode = info.st_mode
            self.symlinkTarget = symlinkTarget
        }

        func matchesOpenStat(_ info: stat) -> Bool {
            info.st_dev == dev && info.st_ino == ino && info.st_size == size
                && info.st_mtimespec.tv_sec == mtimeSec && info.st_mtimespec.tv_nsec == mtimeNsec
                && info.st_ctimespec.tv_sec == ctimeSec && info.st_ctimespec.tv_nsec == ctimeNsec
                && info.st_mode == mode
        }
    }

    private struct TreeSnapshot: Equatable {
        let entries: [EntryMetadata]
    }

    private struct CacheKey: Hashable {
        let installedBundlePath: String
        let containerBundlePath: String
    }

    private struct CacheValue: Equatable {
        let installed: TreeSnapshot
        let container: TreeSnapshot
    }

    let trustedOwner: uid_t
    let containerAppsRoot: String

    private let lock = PthreadLock()
    private var cache: [CacheKey: CacheValue] = [:]
    private var _hashVerificationCount = 0

    var hashVerificationCount: Int {
        lock.withLock { _hashVerificationCount }
    }

    init(trustedOwner: uid_t = 0, containerAppsRoot: String = ContainerBundleMirror.defaultAppsRoot) {
        self.trustedOwner = trustedOwner
        self.containerAppsRoot = containerAppsRoot
    }

    static func isRFC4122UUID(_ text: Substring) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                let isHex = (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                    || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
                    || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F"))
                guard isHex else { return false }
            }
        }
        return true
    }

    func containerBundlePath(forClientPath clientPath: String, bundleName: String, executableName: String) -> String? {
        guard !CanonicalPath.containsNUL(clientPath),
              clientPath.hasPrefix("/"),
              let canonicalRoot = CanonicalPath.resolve(containerAppsRoot)
        else { return nil }

        let prefix = canonicalRoot == "/" ? "/" : canonicalRoot + "/"
        guard clientPath.hasPrefix(prefix) else { return nil }

        let remainder = clientPath.dropFirst(prefix.count)
        let parts = remainder.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3,
              Self.isRFC4122UUID(parts[0]),
              parts[1] == bundleName,
              parts[2] == executableName
        else { return nil }

        let bundlePath = "\(prefix)\(parts[0])/\(bundleName)"
        guard CanonicalPath.resolve(bundlePath) == bundlePath else { return nil }
        return bundlePath
    }

    func verifyExactMirror(installedBundlePath: String, containerBundlePath: String) -> Bool {
        guard let installedRoot = openTrustedRootDirectory(at: installedBundlePath) else { return false }
        defer { close(installedRoot.fd) }
        guard let containerRoot = openTrustedRootDirectory(at: containerBundlePath) else { return false }
        defer { close(containerRoot.fd) }

        guard let installedSnapshot = captureSnapshot(rootFD: installedRoot.fd, rootStat: installedRoot.stat),
              let containerSnapshot = captureSnapshot(rootFD: containerRoot.fd, rootStat: containerRoot.stat),
              Self.treesMatchStructureAndMetadata(installedSnapshot, containerSnapshot)
        else {
            invalidateCache(installedBundlePath: installedBundlePath, containerBundlePath: containerBundlePath)
            return false
        }

        let key = CacheKey(installedBundlePath: installedBundlePath, containerBundlePath: containerBundlePath)
        let candidate = CacheValue(installed: installedSnapshot, container: containerSnapshot)
        let cacheHit = lock.withLock { () -> Bool in
            if cache[key] == candidate {
                return true
            }
            cache.removeValue(forKey: key)
            return false
        }
        if cacheHit {
            return true
        }

        var buffer = [UInt8](repeating: 0, count: Self.hashChunkBytes)
        for (installedEntry, containerEntry) in zip(installedSnapshot.entries, containerSnapshot.entries) where installedEntry.kind == .regular {
            guard verifyRegularFilePair(
                installedEntry: installedEntry,
                installedRootFD: installedRoot.fd,
                containerEntry: containerEntry,
                containerRootFD: containerRoot.fd,
                buffer: &buffer,
            ) else { return false }
        }

        lock.withLock {
            _hashVerificationCount += 1
            if cache.count >= Self.maxCacheEntries, cache[key] == nil {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = candidate
        }
        return true
    }

    private func invalidateCache(installedBundlePath: String, containerBundlePath: String) {
        let key = CacheKey(installedBundlePath: installedBundlePath, containerBundlePath: containerBundlePath)
        lock.withLock { _ = cache.removeValue(forKey: key) }
    }

    private func isTrustedStat(_ info: stat, expectedType: mode_t? = nil) -> Bool {
        if let expectedType, info.st_mode & S_IFMT != expectedType {
            return false
        }
        return info.st_uid == trustedOwner && info.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    private func openTrustedRootDirectory(at path: String) -> (fd: Int32, stat: stat)? {
        var lstatInfo = stat()
        guard lstat(path, &lstatInfo) == 0, isTrustedStat(lstatInfo, expectedType: S_IFDIR) else { return nil }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var openedInfo = stat()
        guard fstat(fd, &openedInfo) == 0,
              openedInfo.st_dev == lstatInfo.st_dev,
              openedInfo.st_ino == lstatInfo.st_ino,
              isTrustedStat(openedInfo, expectedType: S_IFDIR)
        else {
            close(fd)
            return nil
        }
        return (fd, openedInfo)
    }

    private func captureSnapshot(rootFD: Int32, rootStat: stat) -> TreeSnapshot? {
        var entries: [EntryMetadata] = [
            EntryMetadata(relativePath: "", kind: .directory, stat: rootStat, symlinkTarget: nil),
        ]
        var symlinks: [String: String] = [:]
        guard walkDirectory(dirFD: rootFD, relativeDir: "", depth: 0, entries: &entries, symlinks: &symlinks), Self.validateSymlinkChains(symlinks) else {
            return nil
        }
        return TreeSnapshot(entries: entries)
    }

    private func walkDirectory(
        dirFD: Int32,
        relativeDir: String,
        depth: Int,
        entries: inout [EntryMetadata],
        symlinks: inout [String: String],
    ) -> Bool {
        guard depth <= Self.maxDirectoryDepth, let names = try? SafeFile.entries(in: dirFD) else { return false }
        for name in names.sorted() {
            guard !name.isEmpty, !name.contains("/"), !CanonicalPath.containsNUL(name) else { return false }
            let relativePath = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"
            var info = stat()
            guard fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0, isTrustedStat(info) else { return false }

            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                entries.append(EntryMetadata(relativePath: relativePath, kind: .directory, stat: info, symlinkTarget: nil))
                let childFD = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else { return false }
                defer { close(childFD) }
                var childInfo = stat()
                guard fstat(childFD, &childInfo) == 0,
                      childInfo.st_dev == info.st_dev,
                      childInfo.st_ino == info.st_ino,
                      isTrustedStat(childInfo, expectedType: S_IFDIR),
                      walkDirectory(dirFD: childFD, relativeDir: relativePath, depth: depth + 1, entries: &entries, symlinks: &symlinks)
                else {
                    return false
                }

            case S_IFREG:
                entries.append(EntryMetadata(relativePath: relativePath, kind: .regular, stat: info, symlinkTarget: nil))

            case S_IFLNK:
                guard let target = Self.readSymlinkTarget(dirFD: dirFD, name: name),
                      Self.isLexicallyContainedSymlink(target: target, relativePath: relativePath)
                else { return false }
                entries.append(EntryMetadata(relativePath: relativePath, kind: .symlink, stat: info, symlinkTarget: target))
                symlinks[relativePath] = target

            default:
                return false
            }
        }
        return true
    }

    private static func readSymlinkTarget(dirFD: Int32, name: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        let length = readlinkat(dirFD, name, &buffer, buffer.count)
        guard length > 0, length < buffer.count else { return nil }
        let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
        guard !bytes.contains(0), let target = String(bytes: bytes, encoding: .utf8), !target.isEmpty else { return nil }
        return target
    }

    private static func isLexicallyContainedSymlink(target: String, relativePath: String) -> Bool {
        guard !target.hasPrefix("/"), !CanonicalPath.containsNUL(target) else { return false }
        var depth = relativePath.split(separator: "/").dropLast().count
        for part in target.split(separator: "/") {
            if part == "." {
                continue
            }
            if part == ".." {
                depth -= 1
                if depth < 0 {
                    return false
                }
            } else {
                depth += 1
            }
        }
        return true
    }

    private static func validateSymlinkChains(_ symlinks: [String: String]) -> Bool {
        for (relativePath, target) in symlinks {
            var stack = relativePath.split(separator: "/").dropLast().map(String.init)
            var remaining = target.split(separator: "/").map(String.init)
            var expansions = 0
            while !remaining.isEmpty {
                let part = remaining.removeFirst()
                if part.isEmpty || part == "." {
                    continue
                }
                if part == ".." {
                    guard !stack.isEmpty else { return false }
                    stack.removeLast()
                    continue
                }
                stack.append(part)
                let joined = stack.joined(separator: "/")
                if let nextTarget = symlinks[joined] {
                    expansions += 1
                    guard expansions <= maxSymlinkExpansions, !nextTarget.hasPrefix("/") else { return false }
                    stack.removeLast()
                    remaining.insert(contentsOf: nextTarget.split(separator: "/").map(String.init), at: 0)
                }
            }
        }
        return true
    }

    private static func treesMatchStructureAndMetadata(_ lhs: TreeSnapshot, _ rhs: TreeSnapshot) -> Bool {
        guard lhs.entries.count == rhs.entries.count else { return false }
        for (a, b) in zip(lhs.entries, rhs.entries) {
            guard a.relativePath == b.relativePath, a.kind == b.kind else { return false }
            switch a.kind {
            case .directory:
                break
            case .regular:
                guard a.size == b.size else { return false }
            case .symlink:
                guard a.symlinkTarget == b.symlinkTarget else { return false }
            }
        }
        return true
    }

    private func verifyRegularFilePair(
        installedEntry: EntryMetadata,
        installedRootFD: Int32,
        containerEntry: EntryMetadata,
        containerRootFD: Int32,
        buffer: inout [UInt8],
    ) -> Bool {
        guard let installedFD = openRegularFile(relativePath: installedEntry.relativePath, inRootFD: installedRootFD, expected: installedEntry) else {
            return false
        }
        defer { close(installedFD) }
        guard let containerFD = openRegularFile(relativePath: containerEntry.relativePath, inRootFD: containerRootFD, expected: containerEntry) else {
            return false
        }
        defer { close(containerFD) }

        guard let installedDigest = Self.streamingSHA256(fd: installedFD, expectedSize: installedEntry.size, buffer: &buffer),
              let containerDigest = Self.streamingSHA256(fd: containerFD, expectedSize: containerEntry.size, buffer: &buffer),
              installedDigest == containerDigest
        else { return false }

        var installedAfter = stat()
        var containerAfter = stat()
        guard fstat(installedFD, &installedAfter) == 0,
              fstat(containerFD, &containerAfter) == 0,
              isTrustedStat(installedAfter, expectedType: S_IFREG),
              isTrustedStat(containerAfter, expectedType: S_IFREG),
              installedEntry.matchesOpenStat(installedAfter),
              containerEntry.matchesOpenStat(containerAfter)
        else { return false }
        return true
    }

    private func openRegularFile(relativePath: String, inRootFD rootFD: Int32, expected: EntryMetadata) -> Int32? {
        let components = relativePath.split(separator: "/").map(String.init)
        guard let fileName = components.last else { return nil }

        var currentDirFD = rootFD
        var ownedDirFD: Int32?
        defer {
            if let ownedDirFD {
                close(ownedDirFD)
            }
        }

        for dirName in components.dropLast() {
            let nextFD = openat(currentDirFD, dirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard nextFD >= 0 else { return nil }
            var dirInfo = stat()
            guard fstat(nextFD, &dirInfo) == 0, isTrustedStat(dirInfo, expectedType: S_IFDIR) else {
                close(nextFD)
                return nil
            }
            if let previousOwned = ownedDirFD {
                close(previousOwned)
            }
            ownedDirFD = nextFD
            currentDirFD = nextFD
        }

        let fileFD = openat(currentDirFD, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else { return nil }
        var fileInfo = stat()
        guard fstat(fileFD, &fileInfo) == 0,
              isTrustedStat(fileInfo, expectedType: S_IFREG),
              expected.matchesOpenStat(fileInfo)
        else {
            close(fileFD)
            return nil
        }
        return fileFD
    }

    private static func streamingSHA256(fd: Int32, expectedSize: off_t, buffer: inout [UInt8]) -> [UInt8]? {
        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)
        var totalRead: Int64 = 0
        let expected = Int64(expectedSize)
        while true {
            let count = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                return nil
            }
            if count == 0 {
                break
            }
            totalRead += Int64(count)
            if totalRead > expected {
                return nil
            }
            buffer.withUnsafeBytes { ptr in
                _ = CC_SHA256_Update(&context, ptr.baseAddress, CC_LONG(count))
            }
        }
        guard totalRead == expected else { return nil }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest
    }
}
