import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Safe no-follow reader and atomic compare-and-swap writer for `apelin-project.json`.
final class ProjectManifestFile {
    static let lock = NSLock()
    let original: Data
    private let directory: Int32
    private let handle: FileHandle
    private let identity: stat

    init(root: String) throws {
        let directory = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ApelinError(.notFound, "The project folder is no longer available.") }
        var kept = false
        defer {
            if !kept {
                close(directory)
            }
        }
        let fd = openat(directory, ProjectStore.projectFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw errno == ELOOP
                ? ApelinError(.badRequest, "The project manifest is not a regular supported file.")
                : ApelinError(.notFound, "The project has no manifest.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var identity = stat()
        guard fstat(fd, &identity) == 0, identity.st_mode & S_IFMT == S_IFREG, identity.st_size <= 8 * 1024 * 1024 else {
            throw ApelinError(.badRequest, "The project manifest is not a regular supported file.")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        original = try handle.readToEnd() ?? Data()
        self.directory = directory; self.handle = handle; self.identity = identity; kept = true
    }

    deinit { close(directory) }

    func replace(with data: Data, ownerRequired: Bool) throws -> Bool {
        let mode = identity.st_mode & 0o777
        let (directory, handle, identity, original) = (self.directory, self.handle, self.identity, original)
        return try SafeFile.writeAtomic(
            data, named: ProjectStore.projectFileName, in: directory, prefix: ".apelin-metadata-", mode: mode,
            prepare: { output in
                var created = stat()
                guard fstat(output, &created) == 0 else { throw SafeFile.posixError() }
                if created.st_uid != identity.st_uid || created.st_gid != identity.st_gid,
                   fchown(output, identity.st_uid, identity.st_gid) != 0, ownerRequired
                {
                    throw ApelinError(.denied, "The project manifest's owner could not be kept.")
                }
                guard fchmod(output, mode) == 0 else { throw SafeFile.posixError() }
            },
            beforeRename: {
                var latest = stat()
                try handle.seek(toOffset: 0)
                return try fstatat(directory, ProjectStore.projectFileName, &latest, AT_SYMLINK_NOFOLLOW) == 0
                    && latest.st_dev == identity.st_dev && latest.st_ino == identity.st_ino
                    && handle.readToEnd() == original
            },
        )
    }
}

public enum ProjectManifestFormat {
    public static let maximumBytes = 1024 * 1024
    public static func data(_ document: JSONDocument) -> Data {
        Data((JSONWriter.indented(document) + "\n").utf8)
    }

    public static func formatted(_ data: Data) -> Data? {
        guard let document = try? StrictJSON.parse(data) else { return nil }
        let text = Self.data(document)
        guard let again = try? StrictJSON.parse(text), JSONWriter.compact(again) == JSONWriter.compact(document) else { return nil }
        return text
    }

    public static func formatFile(in root: URL) throws -> Bool {
        guard let path = CanonicalPath.resolve(root.path),
              let parent = CanonicalPath.resolve(root.deletingLastPathComponent().path),
              path == (parent as NSString).appendingPathComponent(root.lastPathComponent)
        else { throw ApelinError(.notFound, "The project folder is no longer available.") }
        ProjectManifestFile.lock.lock()
        defer { ProjectManifestFile.lock.unlock() }
        let file = try ProjectManifestFile(root: path)
        guard file.original.count <= maximumBytes, let text = formatted(file.original), text != file.original else { return false }
        guard try file.replace(with: text, ownerRequired: true) else {
            throw ApelinError(.conflict, "apelin-project.json changed while it was being formatted.")
        }
        return true
    }
}

public enum ProjectManifestIdentity {
    static let workspaceIdentityMembers: Set<String> = ["schemaVersion", "projectID", "kind", "buildSystem", "displayName", "autoName"]

    public static func projectID(in data: Data) -> String? {
        guard case let .object(members)? = try? StrictJSON.parse(data), let id = members["projectID"]?.stringValue, !id.isEmpty else { return nil }
        return id
    }

    public static func replacing(_ old: String, with new: String, in data: Data) -> Data? {
        let text = String(decoding: data, as: UTF8.self), quoted = CanonicalJSON.quote(old)
        guard text.components(separatedBy: quoted).count == 2 else { return nil }
        let rewritten = Data(text.replacingOccurrences(of: quoted, with: CanonicalJSON.quote(new)).utf8)
        return projectID(in: rewritten) == new ? rewritten : nil
    }

    public static func isApelinID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil && id == id.lowercased()
    }

    public static func isBareWorkspace(_ data: Data) -> Bool {
        guard case let .object(members)? = try? StrictJSON.parse(data), members["kind"]?.stringValue == "workspace" else { return false }
        return Set(members.keys).isSubset(of: workspaceIdentityMembers)
    }
}

public enum ProjectMetadata {
    public static func initial(_ data: Data, name: String, automaticallyName: Bool) throws -> Data {
        guard automaticallyName else { return ProjectManifestFormat.formatted(data) ?? data }
        guard case var .object(document) = try StrictJSON.parse(data) else {
            throw ApelinError(.badRequest, "The project manifest is not an object.")
        }
        if document["displayName"] != nil || document["autoName"] != nil {
            document["displayName"] = .string(name); document["autoName"] = .bool(true)
        } else {
            document = JSONObject([("displayName", .string(name)), ("autoName", .bool(true))] + document.entries)
        }
        return ProjectManifestFormat.data(.object(document))
    }

    public static func rename(_ request: ProjectRenameRequest, in folder: DataFolder) throws -> ProjectRenameResponse {
        guard ProjectDisplayName.isValid(request.displayName) else {
            throw ApelinError(.badRequest, "Use a project name of 1–\(ProjectDisplayName.maximumLength) characters on one line, without leading or trailing spaces.")
        }
        ProjectManifestFile.lock.lock()
        defer { ProjectManifestFile.lock.unlock() }
        let located = try? ProjectStore(dataFolder: folder).root(of: request.projectID)
        guard let candidate = located?.root ?? folder.project(named: request.projectID),
              let projects = CanonicalPath.resolve(folder.projects.path),
              let root = CanonicalPath.resolve(candidate.path),
              CanonicalPath.isCanonical(root, inside: projects),
              CanonicalPath.components(root).count == CanonicalPath.components(projects).count + 1
        else { throw ApelinError(.notFound, "The project folder is no longer available.") }
        let file = try ProjectManifestFile(root: root)
        guard case var .object(document) = try StrictJSON.parse(file.original), let projectID = document["projectID"]?.stringValue else {
            throw ApelinError(.badRequest, "The project manifest has no identity.")
        }
        let current = document["displayName"]?.stringValue ?? candidate.lastPathComponent
        if request.onlyIfAutomatic, document["autoName"]?.boolValue != true || current != candidate.lastPathComponent {
            return ProjectRenameResponse(projectID: projectID, displayName: current, changed: false)
        }
        document["displayName"] = .string(request.displayName); document["autoName"] = .bool(false)
        guard try file.replace(with: ProjectManifestFormat.data(.object(document)), ownerRequired: false) else {
            throw ApelinError(.conflict, "The project changed while it was being renamed. Try again.")
        }
        return ProjectRenameResponse(projectID: projectID, displayName: request.displayName, changed: true)
    }
}
