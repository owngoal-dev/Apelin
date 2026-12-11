import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// App-only manual protected edit: grants one version-bound atomic replacement with pre-edit backup.
actor ProtectedEditor {
    struct Grant { var target: ProtectedEditPolicy.Target; var expires: Date }

    static let grantLifetime: TimeInterval = 15 * 60

    private let installRoot: String
    private let backups: BackupStore
    private var grants: [String: Grant] = [:]

    init(installRoot: String, backups: BackupStore) {
        self.installRoot = installRoot
        self.backups = backups
    }

    func open(_ request: ProtectedEditOpenRequest) throws -> (ProtectedEditOpenResponse, OwnedDescriptor) {
        let (target, owned) = try ProtectedEditPolicy.evaluateAndOpen(request.path, installRoot: installRoot)
        sweep()
        let id = UUID().uuidString.lowercased()
        grants[id] = Grant(target: target, expires: Date().addingTimeInterval(Self.grantLifetime))
        return (ProtectedEditOpenResponse(
            grantID: id, expiresIn: Int(Self.grantLifetime), descriptor: DescriptorSlot(index: 0),
            path: target.path, version: target.version, needsConfirmation: target.needsConfirmation,
            backups: backups.list(for: target.path),
        ), owned)
    }

    func grantedPath(_ id: String) throws -> String {
        sweep()
        guard let grant = grants[id] else { throw ApelinError(.notFound, "no grant \(id), or it expired") }
        return grant.target.path
    }

    func commit(_ request: ProtectedEditCommitRequest, descriptors: [OwnedDescriptor]) throws -> ProtectedEditCommitResponse {
        sweep()
        guard let grant = grants.removeValue(forKey: request.grantID) else {
            throw ApelinError(.notFound, "no grant \(request.grantID), or it expired or was used; open the file again")
        }
        let target = grant.target
        guard request.expectedVersion.inode == target.version.inode,
              request.expectedVersion.device == target.version.device,
              request.expectedVersion.size == target.version.size,
              request.expectedVersion.sha256 == nil || request.expectedVersion.sha256 == target.version.sha256
        else { throw ApelinError(.conflict, "the version you edited is not the one this grant was made for") }
        if target.needsConfirmation, !request.confirmed {
            throw ApelinError(.denied, "\(target.path) is a LaunchDaemons plist: confirm the change (confirmed: true); it is saved only, never loaded")
        }
        let contents = try Self.contents(of: request, descriptors: descriptors)
        let current = try ProtectedEditPolicy.evaluate(target.path, installRoot: installRoot)
        guard current.version.inode == target.version.inode, current.version.sha256 == target.version.sha256 else {
            throw ApelinError(.conflict, "\(target.path) changed after it was opened; open it again")
        }
        let backupID = try backups.save(path: target.path)
        let version = try AtomicReplace.replace(target.path, with: contents, expecting: current.version)
        return ProtectedEditCommitResponse(version: version, backupID: backupID)
    }

    private func sweep() {
        let now = Date(); grants = grants.filter { $0.value.expires > now }
    }

    private static func contents(of request: ProtectedEditCommitRequest, descriptors: [OwnedDescriptor]) throws -> Data {
        if let base64 = request.contentsBase64 {
            guard request.contents == nil else { throw ApelinError(.badRequest, "send the contents once: a descriptor or base64") }
            guard let data = Data(base64Encoded: base64) else { throw ApelinError(.badRequest, "contentsBase64 is not base64") }
            guard data.count <= ProtectedEditPolicy.maximumBytes else { throw ApelinError(.badRequest, "the new contents are too large") }
            return data
        }
        guard let slot = request.contents, descriptors.indices.contains(slot.index) else {
            throw ApelinError(.badRequest, "the new contents are missing")
        }
        let fd = descriptors[slot.index].rawValue
        var metadata = stat()
        return try readBounded(
            descriptor: fd, maxBytes: ProtectedEditPolicy.maximumBytes,
            positional: fstat(fd, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG,
            error: "reading the new contents", limitError: "the new contents are too large",
        )
    }
}

enum ProtectedEditPolicy {
    static let maximumBytes = 8 << 20
    static let refusedTrees = [
        "var/lib/dpkg", "var/lib/apt", "var/cache/apt", "var/lib/irisin", "var/lib/apelin",
        "Library/dpkg", "etc/apt/trusted.gpg.d",
    ]

    struct Target: Equatable { var path: String; var version: FileVersion; var needsConfirmation: Bool }

    static func evaluate(_ path: String, installRoot: String) throws -> Target {
        try evaluateAndOpen(path, installRoot: installRoot).0
    }

    static func evaluateAndOpen(_ path: String, installRoot: String) throws -> (Target, OwnedDescriptor) {
        guard !CanonicalPath.containsNUL(path) else { throw ApelinError(.badRequest, "the path contains a NUL byte") }
        guard path.hasPrefix("/") else { throw ApelinError(.badRequest, "a protected edit takes an absolute path") }
        var linkCheck = stat()
        guard lstat(path, &linkCheck) == 0 else { throw ApelinError(.notFound, "\(path): \(String(cString: strerror(errno)))") }
        guard linkCheck.st_mode & S_IFMT != S_IFLNK else { throw ApelinError(.denied, "\(path) is a symbolic link; open the file it points to") }
        guard let canonical = CanonicalPath.resolve(path), let root = CanonicalPath.resolve(installRoot) else {
            throw ApelinError(.notFound, "\(path) does not resolve")
        }
        guard CanonicalPath.isCanonical(canonical, inside: root), canonical != root else {
            throw ApelinError(.denied, "a protected edit stays inside the bootstrap's install root (\(root))")
        }
        let relative = CanonicalPath.components(String(canonical.dropFirst(root.count == 1 ? 0 : root.count)))
        if refusedTrees.contains(where: { tree in
            let parts = CanonicalPath.components(tree)
            return relative.count >= parts.count && zip(relative, parts).allSatisfy(==)
        }) {
            throw ApelinError(.denied, "\(canonical) is a package manager's or Apelin's own record")
        }

        let fd = open(canonical, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ApelinError(.denied, "\(canonical): \(String(cString: strerror(errno)))") }
        let owned = OwnedDescriptor(adopting: fd)
        return try (evaluate(descriptor: fd, canonical: canonical, relative: relative.map(String.init)), owned)
    }

    static func evaluate(descriptor: Int32, canonical: String, relative: [String]) throws -> Target {
        var m = stat()
        guard fstat(descriptor, &m) == 0 else { throw ApelinError(.internal, String(cString: strerror(errno))) }
        guard m.st_mode & S_IFMT == S_IFREG else { throw ApelinError(.denied, "\(canonical) is not a regular file") }
        guard m.st_nlink <= 1 else { throw ApelinError(.denied, "\(canonical) has \(m.st_nlink) hard links; replacing it would split them") }
        guard m.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) == 0 else { throw ApelinError(.denied, "\(canonical) is executable and cannot be edited here.") }
        guard m.st_size <= maximumBytes else { throw ApelinError(.denied, "\(canonical) is too large to edit here.") }
        var magic = [UInt8](repeating: 0, count: 4)
        if pread(descriptor, &magic, 4, 0) == 4, isMachO(magic) {
            throw ApelinError(.denied, "\(canonical) is a Mach-O binary")
        }
        let needsConfirmation = relative.count >= 3 && relative[relative.count - 3] == "Library"
            && relative[relative.count - 2] == "LaunchDaemons" && canonical.hasSuffix(".plist")
        return try Target(path: canonical, version: version(m, sha256: sha256(descriptor: descriptor)), needsConfirmation: needsConfirmation)
    }

    static func isMachO(_ magic: [UInt8]) -> Bool {
        guard magic.count == 4 else { return false }
        let word = (UInt32(magic[0]) << 24) | (UInt32(magic[1]) << 16) | (UInt32(magic[2]) << 8) | UInt32(magic[3])
        return [0xFEED_FACE, 0xCEFA_EDFE, 0xFEED_FACF, 0xCFFA_EDFE, 0xCAFE_BABE, 0xBEBA_FECA, 0xCAFE_BABF, 0xBFBA_FECA].contains(word)
    }

    static func version(_ m: stat, sha256: String?) -> FileVersion {
        FileVersion(
            device: UInt64(bitPattern: Int64(m.st_dev)), inode: UInt64(m.st_ino), size: Int64(m.st_size),
            modified: Double(m.st_mtimespec.tv_sec) + Double(m.st_mtimespec.tv_nsec) / 1_000_000_000, sha256: sha256,
        )
    }

    static func sha256(descriptor: Int32) throws -> String {
        try "sha256:" + sha256Hex(descriptor: descriptor)
    }

    static func sha256(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).hex
    }
}

/// Replaces an existing regular file atomically (`O_CREAT|O_EXCL|O_NOFOLLOW` temp, preserving metadata, fsync, `renameat`).
enum AtomicReplace {
    static func replace(_ path: String, with data: Data, expecting expected: FileVersion) throws -> FileVersion {
        let dirPath = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let dir = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw failure("opening \(dirPath)") }
        defer { close(dir) }

        let existing = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard existing >= 0 else { throw failure("opening \(path)") }
        defer { close(existing) }
        var original = stat()
        guard fstat(existing, &original) == 0 else { throw failure("reading \(path)") }
        try requireUnchangedRegular(original, expected, path)

        let tmpName = ".apelin-edit-\(UUID().uuidString)"
        let tmp = openat(dir, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tmp >= 0 else { throw failure("creating a temporary beside \(path)") }
        var published = false
        defer {
            close(tmp); if !published {
                unlinkat(dir, tmpName, 0)
            }
        }

        try data.withUnsafeBytes { try writeAll(to: tmp, bytes: $0, step: "writing the new contents") }
        // Preserve ACLs/xattrs, then owner before mode (chown clears setuid/setgid), then birthtime.
        guard fcopyfile(existing, tmp, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else { throw failure("copying attributes") }
        if geteuid() == 0 || original.st_uid == geteuid() {
            guard fchown(tmp, original.st_uid, original.st_gid) == 0 else { throw failure("keeping the owner") }
        }
        guard fchmod(tmp, original.st_mode & 0o7777) == 0 else { throw failure("keeping the mode") }
        var req = attrlist()
        req.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        req.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var created = original.st_birthtimespec
        _ = fsetattrlist(tmp, &req, &created, MemoryLayout<timespec>.size, 0)
        while fsync(tmp) != 0 {
            guard errno == EINTR else { throw failure("flushing the new contents") }
        }

        var current = stat()
        guard fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure("checking \(path)") }
        try requireUnchangedRegular(current, expected, path)

        guard renameat(dir, tmpName, dir, name) == 0 else { throw failure("replacing \(path)") }
        published = true
        if original.st_flags != 0 {
            _ = fchflags(tmp, original.st_flags)
        }
        var after = stat()
        guard fstat(tmp, &after) == 0 else { throw failure("reading the new \(path)") }
        return ProtectedEditPolicy.version(after, sha256: ProtectedEditPolicy.sha256(data))
    }

    private static func requireUnchangedRegular(_ m: stat, _ expected: FileVersion, _ path: String) throws {
        guard m.st_mode & S_IFMT == S_IFREG else { throw ApelinError(.conflict, "\(path) is no longer a regular file") }
        let now = ProtectedEditPolicy.version(m, sha256: nil)
        guard now.device == expected.device, now.inode == expected.inode, now.size == expected.size,
              abs(now.modified - expected.modified) < 0.000_001
        else { throw ApelinError(.conflict, "\(path) changed after it was opened; open it again") }
    }

    private static func failure(_ step: String) -> ApelinError {
        ApelinError(.internal, "\(step): \(String(cString: strerror(errno)))")
    }
}

/// Pre-edit backups in `~/Documents/wiki.qaq.apelin/backups/`, traversed `O_NOFOLLOW` and created `O_EXCL`.
struct BackupStore: Sendable {
    let home: String
    let owner: uid_t = 501
    let group: gid_t = 501
    let keep = 10
    static let levels = ["Documents", DataFolder.bundleIdentifier, "backups"]
    static let stampFormat = "yyyyMMdd-HHmmss-SSS"

    private static let formatterLock = PthreadLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = stampFormat
        return f
    }()

    init(home: String) {
        self.home = CanonicalPath.resolve(home) ?? home
    }

    var folder: String {
        ([home] + Self.levels).joined(separator: "/")
    }

    /// Ignores roothide's `.jbroot-<id>` prefix so backups survive reboots (issue #34).
    static func key(for path: String) -> String {
        if let below = BootstrapRootPath.belowRoot(path) {
            return key(components: ["jbroot"] + CanonicalPath.components(below).map(String.init))
        }
        return legacyKey(for: path)
    }

    static func legacyKey(for path: String) -> String {
        key(components: CanonicalPath.components(path).map(String.init))
    }

    private static func key(components: [String]) -> String {
        let safe = components.joined(separator: "_").unicodeScalars.map { s -> Character in
            let v = s.value
            return ((48 ... 57).contains(v) || (65 ... 90).contains(v) || (97 ... 122).contains(v) || v == 45 || v == 46 || v == 95) ? Character(s) : "_"
        }
        let digest = SHA256.hash(data: Data(("/" + components.joined(separator: "/")).utf8)).hex.prefix(8)
        return String(String(safe).suffix(151)) + "-" + digest
    }

    func list(for path: String) -> [String] {
        let keys: Set<Substring> = [Substring(Self.key(for: path)), Substring(Self.legacyKey(for: path))]
        let stamp = Self.stampFormat.count + 1
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { $0.count > stamp && keys.contains($0.dropFirst(stamp)) }.sorted(by: >)
    }

    func save(path: String) throws -> String {
        let dir = try openFolder()
        defer { close(dir) }
        let name = Self.formatterLock.withLock { Self.formatter.string(from: Date()) } + "-" + Self.key(for: path)
        let source = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { throw ApelinError(.internal, "backing up \(path): \(String(cString: strerror(errno)))") }
        defer { close(source) }
        let dst = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dst >= 0 else { throw ApelinError(.internal, "backing up \(path): \(String(cString: strerror(errno)))") }
        defer { close(dst) }
        guard fcopyfile(source, dst, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, fsync(dst) == 0 else {
            unlinkat(dir, name, 0)
            throw ApelinError(.internal, "backing up \(path): \(String(cString: strerror(errno)))")
        }
        if geteuid() == 0 {
            _ = fchown(dst, owner, group)
        }
        _ = fchmod(dst, 0o600)
        for stale in list(for: path).dropFirst(keep) {
            unlinkat(dir, stale, 0)
        }
        return name
    }

    /// Walks mobile-owned levels with `O_NOFOLLOW` so a swapped `Documents` symlink cannot redirect root writes.
    private func openFolder() throws -> Int32 {
        var parent = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw ApelinError(.unavailable, "mobile's home \(home) is missing") }
        for level in Self.levels.dropLast() {
            let next = openat(parent, level, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(parent)
            guard next >= 0 else { throw ApelinError(.unavailable, "the data folder is missing or not a folder (\(level))") }
            parent = next
        }
        defer { close(parent) }
        let name = Self.levels.last!
        if mkdirat(parent, name, 0o755) == 0 {
            if geteuid() == 0 {
                let made = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if made >= 0 {
                    _ = fchown(made, owner, group); close(made)
                }
            }
        } else if errno != EEXIST {
            throw ApelinError(.internal, "making \(folder): \(String(cString: strerror(errno)))")
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ApelinError(.denied, "\(folder) is not a folder") }
        return fd
    }
}
