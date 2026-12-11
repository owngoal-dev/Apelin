import ApelinCore
import Darwin
import Foundation

/// Removes empty toolchain directory skeletons left behind on roothide (folders containing only subdirs and `.jbroot` symlinks).
enum ToolchainTreePruner {
    static let maximumNamesPerFolder = 2000
    static let maximumEntries = 20000
    static let maximumDepth = 64
    static let rootLink = ".jbroot"

    enum Outcome: Equatable { case pruned, absent, kept(String) }

    static func folder(installRoot: String) -> String {
        bootstrapPath("/usr/lib/apelin/toolchains", installRoot: installRoot)
    }

    static func toolchainID(packageID: String) -> String? {
        guard packageID.hasPrefix(ManagedPackagePolicy.toolchainPrefix) else { return nil }
        let id = String(packageID.dropFirst(ManagedPackagePolicy.toolchainPrefix.count))
        return isFolderName(id) ? id : nil
    }

    static func isFolderName(_ id: String) -> Bool {
        InstallBridge.toolchainID("toolchain-" + id) == id
    }

    static func toolchainIDs(installRoot: String) -> [String] {
        guard let parent = openFolder(installRoot: installRoot) else { return [] }
        defer { close(parent) }
        return (names(in: parent) ?? []).filter(isFolderName).sorted()
    }

    static func prune(installRoot: String, id: String) -> Outcome {
        guard isFolderName(id) else { return .kept("\(id.debugDescription) is not a toolchain's folder name") }
        guard let parent = openFolder(installRoot: installRoot) else {
            var metadata = stat()
            let missing = lstat(folder(installRoot: installRoot), &metadata) != 0 && errno == ENOENT
            return missing ? .absent : .kept("usr/lib/apelin/toolchains is not a folder inside the install root")
        }
        defer { close(parent) }
        var metadata = stat()
        guard fstatat(parent, id, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .absent : .kept("\(id) could not be read")
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { return .kept("\(id) is not a folder") }
        // Verify the entire tree before unlinking anything so a deep file keeps the whole tree intact.
        var entries = 0
        if let reason = walk(parent, id, path: id, depth: 0, entries: &entries, removing: false) {
            return .kept(reason)
        }
        entries = 0
        if let reason = walk(parent, id, path: id, depth: 0, entries: &entries, removing: true) {
            return .kept("it changed while it was being removed: " + reason)
        }
        return .pruned
    }

    private static func walk(_ parent: Int32, _ name: String, path: String, depth: Int, entries: inout Int, removing: Bool) -> String? {
        guard depth < maximumDepth else { return "\(path) is more than \(maximumDepth) folders deep" }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return "\(path) could not be opened" }
        let reason = contents(of: fd, path: path, depth: depth, entries: &entries, removing: removing)
        close(fd)
        if let reason {
            return reason
        }
        guard !removing || unlinkat(parent, name, AT_REMOVEDIR) == 0 else { return "\(path) could not be removed" }
        return nil
    }

    private static func contents(of fd: Int32, path: String, depth: Int, entries: inout Int, removing: Bool) -> String? {
        guard let names = names(in: fd) else {
            return "\(path) could not be read or holds more than \(maximumNamesPerFolder) names"
        }
        for name in names {
            entries += 1
            guard entries <= maximumEntries else { return "it holds more than \(maximumEntries) entries" }
            let child = path + "/" + name
            var metadata = stat()
            guard fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { return "\(child) could not be read" }
            switch metadata.st_mode & S_IFMT {
            case S_IFDIR:
                if let reason = walk(fd, name, path: child, depth: depth + 1, entries: &entries, removing: removing) {
                    return reason
                }
            case S_IFLNK where name == rootLink:
                guard !removing || unlinkat(fd, name, 0) == 0 else { return "\(child) could not be removed" }
            case S_IFLNK: return "\(child) is a link"
            case S_IFREG: return "\(child) is a file"
            default: return "\(child) is a special file"
            }
        }
        return nil
    }

    private static func names(in fd: Int32) -> [String]? {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        guard let dir = fdopendir(copy) else { close(copy); return nil }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else { break }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name == "." || name == ".." {
                continue
            }
            guard names.count < maximumNamesPerFolder else { return nil }
            names.append(name)
        }
        return errno == 0 ? names : nil
    }

    private static func openFolder(installRoot: String) -> Int32? {
        guard let root = CanonicalPath.resolve(installRoot),
              let folder = CanonicalPath.resolve(folder(installRoot: installRoot)),
              CanonicalPath.isCanonical(folder, inside: root)
        else { return nil }
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return fd >= 0 ? fd : nil
    }
}
