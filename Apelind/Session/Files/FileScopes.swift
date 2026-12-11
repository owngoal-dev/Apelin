import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Resolves `fileRead` scopes and opens read-only descriptors verified post-open via `F_GETPATH`.
struct FileScopes: Sendable {
    let installRoot: String
    let dataFolder: DataFolder

    enum Scope: Equatable {
        case directory(String)
        case grant(String)
    }

    func resolve(_ scopeID: String, caller: Caller) throws -> Scope {
        guard !CanonicalPath.containsNUL(scopeID), !scopeID.isEmpty else {
            throw ApelinError(.badRequest, "the scope is empty or contains a NUL byte")
        }
        if let id = Self.suffix(scopeID, "grant:") {
            guard caller == .app else { throw ApelinError(.denied, "only the app can use a protected-edit grant") }
            return .grant(id)
        }
        if let id = Self.suffix(scopeID, "sdk:") {
            return try .directory(component(dataFolder.sdks.path, id))
        }
        if let id = Self.suffix(scopeID, "extension:") {
            return try .directory(component(bootstrapPath("/usr/share/apelin/development", installRoot: installRoot), id))
        }
        if let id = Self.suffix(scopeID, "agent-tools:") {
            return try .directory(component(bootstrapPath("/usr/share/apelin/agent-tools", installRoot: installRoot), id))
        }
        if let name = Self.suffix(scopeID, "project:") {
            guard ProjectName.validate(name) == nil else { throw ApelinError(.badRequest, "not a project name: \(name)") }
            return .directory(dataFolder.projects.appendingPathComponent(name).path)
        }
        guard let directory = projectDirectory(id: scopeID) else { throw ApelinError(.notFound, "no project with ID \(scopeID)") }
        return .directory(directory)
    }

    func projectDirectory(id: String) -> String? {
        AgentProjects.all(projectsPath: dataFolder.projects.path)[id]?.path
    }

    static func open(_ relativePath: String, inside directory: String) throws -> (OwnedDescriptor, String) {
        guard let root = CanonicalPath.resolve(directory) else { throw ApelinError(.notFound, "the scope's folder does not exist") }
        guard !relativePath.isEmpty, relativePath != "." else { throw ApelinError(.badRequest, "name a file inside the scope") }
        guard CanonicalPath.isPlainRelative(relativePath) else { throw ApelinError(.badRequest, "\(relativePath) is not a plain relative path") }
        guard let canonical = CanonicalPath.resolve(root + "/" + relativePath), CanonicalPath.isCanonical(canonical, inside: root) else {
            throw ApelinError(.denied, "\(relativePath) leads outside the scope")
        }
        return try openRegular(canonical, inside: root)
    }

    static func openRegular(_ canonical: String, inside root: String) throws -> (OwnedDescriptor, String) {
        let fd = Darwin.open(canonical, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ApelinError(.notFound, "\(canonical): \(String(cString: strerror(errno)))") }
        let owned = OwnedDescriptor(adopting: fd)
        // Re-check canonical path via F_GETPATH to prevent TOCTOU folder swap escapes.
        guard let opened = descriptorPath(fd), CanonicalPath.isCanonical(opened, inside: root) else {
            throw ApelinError(.denied, "the file moved outside the scope while it was opened")
        }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw ApelinError(.badRequest, "\(canonical) is not a regular file")
        }
        return (owned, opened)
    }

    static func descriptorPath(_ descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return CanonicalPath.resolve(String(cString: buffer))
    }

    static func version(of descriptor: Int32) -> FileVersion {
        var metadata = stat()
        fstat(descriptor, &metadata)
        let digest = metadata.st_size <= ProtectedEditPolicy.maximumBytes ? try? ProtectedEditPolicy.sha256(descriptor: descriptor) : nil
        return ProtectedEditPolicy.version(metadata, sha256: digest)
    }

    private func component(_ base: String, _ id: String) throws -> String {
        guard !id.isEmpty, !id.contains("/"), id != ".", id != "..", !id.hasPrefix(".") else {
            throw ApelinError(.badRequest, "not an ID: \(id)")
        }
        return base + "/" + id
    }

    private static func suffix(_ value: String, _ prefix: String) -> String? {
        value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : nil
    }
}
