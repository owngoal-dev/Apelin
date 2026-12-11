import enum ApelinCore.CanonicalPath
import struct ApelinCore.DataFolder
import struct ApelinProject.ExtensionCatalog
import enum ApelinProtocol.AgentToolName
import Foundation

enum PathPolicyError: Error, Equatable, LocalizedError {
    case invalidProjectName(String), embeddedNUL, emptyPath, rootUnavailable(String)
    case outsideRoot(String), symlinkRefused(String), notFound(String), notAFile(String)
    case notADirectory(String), alreadyExists(String), gitDirectory(String), io(String)

    var errorDescription: String? {
        switch self {
        case let .invalidProjectName(name): "'\(name)' is not a valid project name"
        case .embeddedNUL: "path contains a NUL byte"
        case .emptyPath: "path is empty"
        case let .rootUnavailable(path): "root \(path) is not available"
        case let .outsideRoot(path): "\(path) is outside the project"
        case let .symlinkRefused(path): "\(path) is a symbolic link; it is not written through"
        case let .notFound(path): "\(path) does not exist"
        case let .notAFile(path): "\(path) is not a regular file"
        case let .notADirectory(path): "\(path) is not a directory"
        case let .alreadyExists(path): "\(path) already exists"
        case let .gitDirectory(path): "\(path) is in a git directory; the file tools do not write there, the git operations do"
        case let .io(message): message
        }
    }
}

/// Directory that file operations may not leave (`realpath(3)` + component prefix check).
/// Writes never follow a final symlink, re-check parent before commit, and refuse git directories.
struct ScopedRoot: Sendable, Hashable {
    let path: String
    let components: [String]
    /// Test hook invoked once per `.git` walk (`GitDirectoryGuard.swift`); excluded from identity.
    var onGitWalk: (@Sendable () -> Void)?

    init(_ url: URL) throws {
        let raw = url.path
        guard !CanonicalPath.containsNUL(raw) else { throw PathPolicyError.embeddedNUL }
        guard let real = CanonicalPath.resolve(raw) else { throw PathPolicyError.rootUnavailable(raw) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PathPolicyError.notADirectory(raw)
        }
        path = real
        components = Self.split(real)
    }

    func resolveExisting(_ relative: String) throws -> String {
        let joined = try join(relative)
        guard let real = CanonicalPath.resolve(joined) else { throw PathPolicyError.notFound(relative) }
        guard contains(real) else { throw PathPolicyError.outsideRoot(relative) }
        return real
    }

    /// Resolves a write target, rejecting symlinks, directories, escaping paths, and git directories.
    /// Pass `findingGitPointers: false` for gate checks so `commit` owns the single project walk.
    func resolveForWrite(_ relative: String, findingGitPointers: Bool = true) throws -> WriteTarget {
        let parts = try Self.split(join(relative))
        guard !parts.isEmpty else { throw PathPolicyError.emptyPath }

        // Longest existing prefix via lstat (so a dangling symlink still counts as existing).
        var existingCount = 0
        for count in stride(from: parts.count, through: 0, by: -1) {
            var info = stat()
            if lstat("/" + parts.prefix(count).joined(separator: "/"), &info) == 0 {
                existingCount = count; break
            }
        }
        let existingPrefix = "/" + parts.prefix(existingCount).joined(separator: "/")
        let remainder = Array(parts.dropFirst(existingCount))
        guard !remainder.contains(where: { $0 == "." || $0 == ".." }) else { throw PathPolicyError.outsideRoot(relative) }

        let parent: String
        let missing: [String]
        let fileName: String
        let final: String
        let exists: Bool
        if remainder.isEmpty {
            var info = stat()
            guard lstat(existingPrefix, &info) == 0 else { throw PathPolicyError.notFound(relative) }
            let kind = info.st_mode & S_IFMT
            guard kind != S_IFLNK else { throw PathPolicyError.symlinkRefused(relative) }
            guard kind == S_IFREG else { throw PathPolicyError.notAFile(relative) }
            let parentPath = (existingPrefix as NSString).deletingLastPathComponent
            guard let realParent = CanonicalPath.resolve(parentPath), contains(realParent) else { throw PathPolicyError.outsideRoot(relative) }
            fileName = (existingPrefix as NSString).lastPathComponent
            final = (realParent as NSString).appendingPathComponent(fileName)
            guard contains(final) else { throw PathPolicyError.outsideRoot(relative) }
            parent = realParent; missing = []; exists = true
        } else {
            guard let realExisting = CanonicalPath.resolve(existingPrefix), contains(realExisting) else { throw PathPolicyError.outsideRoot(relative) }
            var info = stat()
            guard stat(realExisting, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw PathPolicyError.notADirectory(existingPrefix) }
            parent = realExisting; missing = Array(remainder.dropLast()); fileName = remainder.last!
            final = ([realExisting] + remainder).joined(separator: "/"); exists = false
        }
        try refuseGitPath(final, requested: relative)
        let pointers = findingGitPointers ? try gitPointers(refusing: final, requested: relative) : nil
        return WriteTarget(root: self, parent: parent, missingDirectories: missing, fileName: fileName, exists: exists, gitPointers: pointers)
    }

    static func == (lhs: ScopedRoot, rhs: ScopedRoot) -> Bool {
        lhs.path == rhs.path
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(path)
    }

    func contains(_ canonical: String) -> Bool {
        CanonicalPath.isCanonical(canonical, inside: path)
    }

    static func split(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    func relative(_ canonical: String) -> String {
        guard contains(canonical) else { return canonical }
        let rest = Self.split(canonical).dropFirst(components.count)
        return rest.isEmpty ? "." : rest.joined(separator: "/")
    }

    private func join(_ relative: String) throws -> String {
        guard !CanonicalPath.containsNUL(relative) else { throw PathPolicyError.embeddedNUL }
        let trimmed = relative.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return path }
        guard !trimmed.hasPrefix("~") else { throw PathPolicyError.outsideRoot(relative) }
        return trimmed.hasPrefix("/") ? trimmed : (path as NSString).appendingPathComponent(trimmed)
    }
}

/// Checked write destination; `commit` re-verifies parent/git paths, creates missing dirs without
/// following symlinks, and atomically writes via a sibling temp file (`link` if exclusive, `rename` otherwise).
struct WriteTarget: Sendable {
    let root: ScopedRoot
    let parent: String
    let missingDirectories: [String]
    let fileName: String
    let exists: Bool
    let gitPointers: GitPointers?

    var finalPath: String {
        (missingDirectories + [fileName]).reduce(parent) { ($0 as NSString).appendingPathComponent($1) }
    }

    func commit(_ data: Data, exclusive: Bool) throws {
        guard let realParent = CanonicalPath.resolve(parent), realParent == parent, root.contains(realParent) else {
            throw PathPolicyError.outsideRoot(parent)
        }
        let requested = root.relative(finalPath)
        try root.refuseGitPath(finalPath, requested: requested)
        if let gitPointers {
            try gitPointers.refuse(finalPath, requested: requested)
        } else {
            _ = try root.gitPointers(refusing: finalPath, requested: requested)
        }

        var directory = parent
        for component in missingDirectories {
            directory = (directory as NSString).appendingPathComponent(component)
            if mkdir(directory, 0o755) != 0, errno != EEXIST {
                throw PathPolicyError.io("could not create \(root.relative(directory)): \(String(cString: strerror(errno)))")
            }
            var info = stat()
            guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw PathPolicyError.symlinkRefused(root.relative(directory))
            }
        }
        let target = (directory as NSString).appendingPathComponent(fileName)

        var mode: mode_t = 0o644
        var existing = stat()
        if lstat(target, &existing) == 0 {
            guard !exclusive else { throw PathPolicyError.alreadyExists(root.relative(target)) }
            let kind = existing.st_mode & S_IFMT
            guard kind != S_IFLNK else { throw PathPolicyError.symlinkRefused(root.relative(target)) }
            guard kind == S_IFREG else { throw PathPolicyError.notAFile(root.relative(target)) }
            mode = existing.st_mode & 0o7777
        }

        let temporary = (directory as NSString).appendingPathComponent(".\(fileName).apelin-\(UUID().uuidString)")
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw PathPolicyError.io("could not write \(root.relative(target)): \(String(cString: strerror(errno)))")
        }
        var ok = true
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { ok = false; return }
                offset += written
            }
        }
        if ok {
            fchmod(fd, mode)
        }
        close(fd)
        guard ok else { unlink(temporary); throw PathPolicyError.io("could not write \(root.relative(target))") }

        if exclusive {
            // link(2) fails with EEXIST if target appeared, keeping creation atomic and exclusive.
            let linked = link(temporary, target), linkErrno = errno
            unlink(temporary)
            if linked != 0 {
                guard linkErrno != EEXIST else { throw PathPolicyError.alreadyExists(root.relative(target)) }
                throw PathPolicyError.io("could not create \(root.relative(target)): \(String(cString: strerror(linkErrno)))")
            }
        } else if rename(temporary, target) != 0 {
            let reason = String(cString: strerror(errno))
            unlink(temporary)
            throw PathPolicyError.io("could not replace \(root.relative(target)): \(reason)")
        }
    }
}

/// Absolute-path-only read roots outside the project (development extensions and registered SDKs).
struct ReadOnlyRoots: Sendable {
    static let tools: Set<AgentToolName> = [.fileRead, .fileList, .fileGrep, .fileFind]
    static let none = ReadOnlyRoots(developmentExtensions: nil, sdks: nil)

    let developmentExtensions: String?
    let sdks: String?

    private init(developmentExtensions: String?, sdks: String?) {
        self.developmentExtensions = developmentExtensions; self.sdks = sdks
    }

    init(installRoot: String?, dataRoot: ApelinDataRoot) {
        developmentExtensions = installRoot.map { ExtensionCatalog.directory(installRoot: $0).path }
        sdks = DataFolder(root: dataRoot.url).sdks.path
    }

    func root(containing path: String) -> (root: ScopedRoot, shownAs: String)? {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/"), let real = CanonicalPath.resolve(trimmed) else { return nil }
        for folder in [developmentExtensions, sdks].compactMap(\.self) {
            if let root = try? ScopedRoot(URL(fileURLWithPath: folder, isDirectory: true)), root.contains(real) {
                return (root, folder)
            }
        }
        return nil
    }

    var described: String? {
        let named = [
            developmentExtensions.map { "Apelin's development extensions (\($0))" },
            sdks.map { "the registered SDKs (\($0))" },
        ].compactMap(\.self)
        return named.isEmpty ? nil : named.joined(separator: " or ")
    }

    var refusalNote: String? {
        described.map { "the file tools also read, never write, an absolute path inside \($0)" }
    }
}
