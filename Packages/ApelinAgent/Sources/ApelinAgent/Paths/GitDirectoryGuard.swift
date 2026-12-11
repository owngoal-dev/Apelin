import enum ApelinCore.CanonicalPath
import Foundation

/// Blocks file-tool writes to any git directory (`.git` components, `gitdir:` pointers, symlinks,
/// `commondir` targets, and bare-repo layouts) so only host git operations mutate repository state.
extension ScopedRoot {
    func refuseGitPath(_ canonical: String, requested: String) throws {
        let parts = Self.split(canonical)
        guard !parts.dropFirst(components.count).contains(where: Self.isGitName) else {
            throw PathPolicyError.gitDirectory(requested)
        }
        for count in components.count ..< parts.count {
            let entry = "/" + (parts.prefix(count) + [".git"]).joined(separator: "/")
            var info = stat()
            guard lstat(entry, &info) == 0 else { continue }
            if GitPointers.named(by: entry, info: info).contains(where: { CanonicalPath.isCanonical(canonical, inside: $0) }) {
                throw PathPolicyError.gitDirectory(requested)
            }
        }
        try refuseBareLayout(canonical, requested: requested)
    }

    /// Refuses writing in or completing git's `is_git_directory` layout (`HEAD` + `objects/`+`refs/` or `commondir`).
    func refuseBareLayout(_ canonical: String, requested: String) throws {
        let parts = Self.split(canonical)
        guard parts.count > components.count else { return }
        for count in components.count ..< parts.count {
            let folder = "/" + parts.prefix(count).joined(separator: "/")
            let has: (String) -> Bool = { name in var info = stat(); return lstat(folder + "/" + name, &info) == 0 }
            let head = has("HEAD"), stores = has("objects") && has("refs"), common = has("commondir")
            let next = parts[count].lowercased()
            let refused: Bool = if count < parts.count - 1 {
                head && (stores || common || next == "objects" || next == "refs")
            } else {
                switch next {
                case "head": stores || common
                case "commondir": head
                default: head && (stores || common)
                }
            }
            guard !refused else { throw PathPolicyError.gitDirectory(requested) }
        }
    }

    func gitPointers(refusing canonical: String, requested: String) throws -> GitPointers {
        let pointers = try GitPointers.find(in: self)
        try pointers.refuse(canonical, requested: requested)
        return pointers
    }

    static func isGitName(_ component: String) -> Bool {
        component.lowercased() == ".git"
    }

    private static let maxLinkHops = 32

    /// Canonicalizes existing components via `realpath`, dangling symlinks via `readlink`, and appends missing tail.
    static func canonicalLeniently(_ target: String, from base: String) -> String? {
        guard !CanonicalPath.containsNUL(target) else { return nil }
        var pending = ArraySlice(split(target.hasPrefix("/") ? target : base + "/" + target))
        var current = "/", hops = 0, missing = false
        while let part = pending.popFirst() {
            if part == "." {
                continue
            }
            if part == ".." {
                current = (current as NSString).deletingLastPathComponent; continue
            }
            let next = current == "/" ? "/" + part : current + "/" + part
            if !missing, let real = CanonicalPath.resolve(next) {
                current = real; continue
            }
            var info = stat()
            if !missing, lstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
                hops += 1
                guard hops <= maxLinkHops, let text = readLink(next) else { return nil }
                if text.hasPrefix("/") {
                    current = "/"
                }
                pending = ArraySlice(split(text)) + pending
                continue
            }
            missing = true
            current = next
        }
        return current
    }

    private static func readLink(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// Canonical directories referenced by `.git` files, symlinks, and `commondir` pointers in a project walk.
struct GitPointers: Sendable {
    let directories: [String]

    func refuse(_ canonical: String, requested: String) throws {
        guard !directories.contains(where: { CanonicalPath.isCanonical(canonical, inside: $0) }) else {
            throw PathPolicyError.gitDirectory(requested)
        }
    }

    /// Walks the project by raw path bytes without following symlinks or descending into `.git`.
    static func find(in root: ScopedRoot) throws -> GitPointers {
        root.onGitWalk?()
        var found: [String] = []
        var folders: [[UInt8]] = [Array(root.path.utf8)]
        while let folder = folders.popLast() {
            let descriptor = withCPath(folder) { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard descriptor >= 0 else {
                guard errno == ENOENT || errno == ENOTDIR || errno == ELOOP else { throw unreadable(folder, root: root) }
                continue
            }
            guard let handle = fdopendir(descriptor) else { close(descriptor); throw unreadable(folder, root: root) }
            defer { closedir(handle) }
            while true {
                errno = 0
                guard let entry = readdir(handle) else {
                    guard errno == 0 else { throw unreadable(folder, root: root) }
                    break
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(Int(entry.pointee.d_namlen))) }
                if name == [0x2E] || name == [0x2E, 0x2E] {
                    continue
                }
                let path = folder + [UInt8(ascii: "/")] + name
                if ScopedRoot.isGitName(String(decoding: name, as: UTF8.self)) {
                    guard let text = String(bytes: path, encoding: .utf8) else { throw unreadable(folder, root: root) }
                    var info = stat()
                    guard lstat(text, &info) == 0 else { continue }
                    found += named(by: text, info: info)
                    continue
                }
                var type = Int32(entry.pointee.d_type)
                if type == DT_UNKNOWN {
                    var info = stat()
                    guard withCPath(path, { lstat($0, &info) }) == 0 else { continue }
                    type = (info.st_mode & S_IFMT) == S_IFDIR ? DT_DIR : DT_REG
                }
                if type == DT_DIR {
                    folders.append(path)
                }
            }
        }
        return GitPointers(directories: found)
    }

    static func named(by entry: String, info: stat) -> [String] {
        let folder = (entry as NSString).deletingLastPathComponent
        var found: [String] = []
        var file = entry
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            if let real = CanonicalPath.resolve(entry), let common = commonDirectory(of: real) {
                found.append(common)
            }
            return found
        case S_IFLNK:
            guard let real = ScopedRoot.canonicalLeniently(entry, from: "/") else { return found }
            found.append(real)
            var target = stat()
            guard stat(real, &target) == 0, (target.st_mode & S_IFMT) == S_IFREG else {
                if let common = commonDirectory(of: real) {
                    found.append(common)
                }
                return found
            }
            file = real
        case S_IFREG:
            break
        default:
            return found
        }
        guard let directory = gitFileTarget(file, from: folder) else { return found }
        found.append(directory)
        if let common = commonDirectory(of: directory) {
            found.append(common)
        }
        return found
    }

    private static func gitFileTarget(_ file: String, from folder: String) -> String? {
        guard let value = firstLine(of: file), value.hasPrefix("gitdir:") else { return nil }
        let target = value.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        return target.isEmpty ? nil : ScopedRoot.canonicalLeniently(target, from: folder)
    }

    private static func commonDirectory(of directory: String) -> String? {
        guard let value = firstLine(of: directory + "/commondir"), !value.isEmpty else { return nil }
        return ScopedRoot.canonicalLeniently(value, from: directory)
    }

    private static func firstLine(of file: String) -> String? {
        let descriptor = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(descriptor, &buffer, buffer.count)
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix(count), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func withCPath<Result>(_ path: [UInt8], _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        (path + [0]).withUnsafeBufferPointer { $0.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) } }
    }

    private static func unreadable(_ folder: [UInt8], root: ScopedRoot) -> PathPolicyError {
        .io("could not look for git directories in \(root.relative(String(decoding: folder, as: UTF8.self))): \(String(cString: strerror(errno)))")
    }
}
