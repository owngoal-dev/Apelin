import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

struct ResolvedProject: Sendable, Equatable {
    static let temporaryIDPrefix = "temporary:"

    var id: String
    var name: String
    var path: String

    var isTemporary: Bool {
        id.hasPrefix(Self.temporaryIDPrefix)
    }
}

/// Resolves projects under mobile's `Projects/` with canonical direct-child checks and `O_NOFOLLOW` manifest reads.
enum AgentProjects {
    private static let maximumManifestBytes = 1 << 20

    static func resolve(home: String, projectID: String?, projectName: String?, temporaryID: String? = nil) throws -> ResolvedProject {
        if let temporaryID {
            guard UUID(uuidString: temporaryID) != nil, projectID == nil, projectName == nil else {
                throw ApelinError(.badRequest, "a temporary chat names only its workspace UUID")
            }
            let folder = DataFolder(home: home).root.appendingPathComponent("Temporary").path
            guard let root = CanonicalPath.resolve(folder), let path = directChild(root: root, name: temporaryID) else {
                throw ApelinError(.notFound, "This chat is no longer available. Start a new chat.")
            }
            return ResolvedProject(id: ResolvedProject.temporaryIDPrefix + temporaryID, name: temporaryID, path: path)
        }
        let projectsPath = DataFolder(home: home).projects.path
        guard let root = CanonicalPath.resolve(projectsPath) else {
            throw ApelinError(.notFound, "There is no Projects folder yet. Create a project first.")
        }
        if let projectName {
            guard ProjectName.validate(projectName) == nil else {
                throw ApelinError(.badRequest, "“\(projectName)” is not a valid project name.")
            }
            let project = try candidate(root: root, name: projectName)
            if let projectID, project.id != projectID {
                throw ApelinError(.conflict, "Projects/\(projectName) has a different project id")
            }
            return project
        }
        guard let projectID, !projectID.isEmpty else {
            throw ApelinError(.badRequest, "name the project with projectID or projectName")
        }
        guard let found = all(projectsPath: root)[projectID] else {
            throw ApelinError(.notFound, "no project has the id \(projectID)")
        }
        return found
    }

    static func all(home: String) -> [String: ResolvedProject] {
        all(projectsPath: DataFolder(home: home).projects.path)
    }

    static func all(projectsPath: String) -> [String: ResolvedProject] {
        guard let root = CanonicalPath.resolve(projectsPath) else { return [:] }
        var projects: [String: ResolvedProject] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        for name in names.sorted() where ProjectName.validate(name) == nil {
            if let project = try? candidate(root: root, name: name), projects[project.id] == nil {
                projects[project.id] = project
            }
        }
        return projects
    }

    private static func directChild(root: String, name: String) -> String? {
        guard let path = CanonicalPath.resolve(root + "/" + name),
              CanonicalPath.isCanonical(path, inside: root),
              CanonicalPath.components(path).count == CanonicalPath.components(root).count + 1
        else { return nil }
        return path
    }

    private static func candidate(root: String, name: String) throws -> ResolvedProject {
        guard let path = directChild(root: root, name: name) else {
            throw ApelinError(.notFound, "The project “\(name)” is no longer available.")
        }
        let manifest = try readManifest(path + "/apelin-project.json")
        guard let id = manifest["projectID"]?.stringValue, !id.isEmpty else {
            throw ApelinError(.badRequest, "The project “\(name)” cannot be opened. Its project details are incomplete.")
        }
        return ResolvedProject(id: id, name: name, path: path)
    }

    static func readManifest(_ path: String) throws -> JSONValue {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw ApelinError(.notFound, "This project cannot be opened. Its project details are missing.")
        }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= maximumManifestBytes else {
            throw ApelinError(.badRequest, "This project cannot be opened. Its project details could not be read.")
        }
        do {
            let data = try readBounded(
                descriptor: fd,
                maxBytes: maximumManifestBytes,
                error: "This project cannot be opened",
                limitError: "This project cannot be opened. Its project details could not be read.",
            )
            return try JSONCoding.decode(JSONValue.self, from: data)
        } catch {
            throw ApelinError(.badRequest, "This project cannot be opened. Its project details could not be read.")
        }
    }
}
