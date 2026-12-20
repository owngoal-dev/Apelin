import ApelinCore
import ApelinProtocol
import Foundation

/// Locates projects in `~/Documents/wiki.qaq.apelin/Projects/<name>/`, resolved
/// exactly one canonical component below `Projects/`.
public struct ProjectLocator: Sendable {
    public let layout: EnvironmentLayout

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    public struct Project: Sendable, Equatable {
        public var name: String
        public var root: URL
        public var projectID: String?
        public var kind: String?
        public var toolchainID: String?
        public var sdkID: String?
    }

    func canonicalProjects() -> String? {
        CanonicalPath.resolve(layout.data.projects.path)
    }

    public func all() -> [Project] {
        guard let projects = canonicalProjects(), let names = try? FileManager.default.contentsOfDirectory(atPath: projects) else { return [] }
        return names.sorted().compactMap { ProjectName.validate($0) == nil ? project(named: $0, under: projects) : nil }
    }

    /// Finds a project by `projectID`, falling back to its folder name.
    public func locate(_ projectID: String) throws -> Project {
        guard !CanonicalPath.containsNUL(projectID), !projectID.isEmpty else { throw ApelinError(.badRequest, "no project ID") }
        guard let projects = canonicalProjects() else {
            throw ApelinError(.notFound, "no project \(projectID.debugDescription)")
        }
        var fallback: Project?
        let validName = ProjectName.validate(projectID) == nil
        if validName, let direct = project(named: projectID, under: projects), direct.root.lastPathComponent == projectID {
            if direct.projectID == projectID {
                return direct
            }
            fallback = direct
        }
        if let names = try? FileManager.default.contentsOfDirectory(atPath: projects) {
            for name in names.sorted() {
                guard ProjectName.validate(name) == nil else { continue }
                if let fallback, name == fallback.name {
                    continue
                }
                guard let candidate = project(named: name, under: projects) else { continue }
                if candidate.projectID == projectID {
                    return candidate
                }
                if fallback == nil, validName, candidate.name == projectID {
                    fallback = candidate
                }
            }
        }
        if let fallback {
            return fallback
        }
        throw ApelinError(.notFound, "no project \(projectID.debugDescription)")
    }

    /// Finds a project, or the workspace of a chat that belongs to none (`temporary:<uuid>`).
    public func workspace(_ id: String) throws -> Project {
        let prefix = "temporary:"
        guard id.hasPrefix(prefix) else { return try locate(id) }
        let name = String(id.dropFirst(prefix.count))
        guard UUID(uuidString: name) != nil,
              let folder = CanonicalPath.resolve(layout.data.root.appendingPathComponent("Temporary").path),
              let workspace = project(named: name, under: folder)
        else { throw ApelinError(.notFound, "this chat's workspace no longer exists") }
        return workspace
    }

    /// Returns the folder URL for a new project; refuses invalid or existing names.
    public func newProjectRoot(named name: String) throws -> URL {
        if let problem = ProjectName.validate(name) {
            throw ApelinError(.badRequest, problem.reason)
        }
        try layout.make(layout.data.projects)
        guard let projects = canonicalProjects() else { throw ApelinError(.unavailable, "no Projects folder") }
        let root = URL(fileURLWithPath: projects, isDirectory: true).appendingPathComponent(name, isDirectory: true)
        var metadata = stat()
        guard lstat(root.path, &metadata) != 0 else { throw ApelinError(.conflict, "a project named \(name) exists") }
        return root
    }

    /// Returns `name` if unused, else `name 2`, `name 3`, … up to 50.
    public func freeProjectName(_ name: String) throws -> String {
        for attempt in 1 ... 50 {
            let candidate = attempt == 1 ? name : "\(name) \(attempt)"
            if (try? newProjectRoot(named: candidate)) != nil {
                return candidate
            }
        }
        throw ApelinError(.conflict, "There is no free project name for \(name).")
    }

    /// Validates a plain relative path inside `project`, verifying it (or its nearest
    /// existing ancestor, for deleted files) resolves within the project root.
    public func checkRelative(_ path: String, in project: Project) throws -> String {
        guard CanonicalPath.isPlainRelative(path) else { throw ApelinError(.badRequest, "\(path.debugDescription) is not a path inside the project") }
        guard let root = CanonicalPath.resolve(project.root.path) else { throw ApelinError(.notFound, "the project folder no longer exists") }
        var candidate = project.root.appendingPathComponent(path)
        while true {
            var metadata = stat()
            if lstat(candidate.path, &metadata) == 0 {
                // Check symlink targets too: git records the link, but outward links are refused.
                guard let resolved = CanonicalPath.resolve(candidate.path), CanonicalPath.isCanonical(resolved, inside: root) else {
                    throw ApelinError(.denied, "\(path) leads outside the project")
                }
                return path
            }
            let parent = candidate.deletingLastPathComponent()
            // Compared as written: standardizing drops `/private`, which ended this walk before the link check.
            guard parent.path != candidate.path, CanonicalPath.isCanonical(parent.path, inside: project.root.path) else { return path }
            candidate = parent
        }
    }

    public func projects(usingSDK id: String) -> [String] {
        all().filter { $0.sdkID == id }.map(\.name)
    }

    public func projects(usingToolchain id: String) -> [String] {
        all().filter { $0.toolchainID == id }.map(\.name)
    }

    private func project(named name: String, under projects: String) -> Project? {
        let root = URL(fileURLWithPath: projects, isDirectory: true).appendingPathComponent(name, isDirectory: true)
        guard let resolved = CanonicalPath.resolve(root.path), CanonicalPath.isCanonical(resolved, inside: projects),
              CanonicalPath.components(resolved).count == CanonicalPath.components(projects).count + 1
        else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        var project = Project(name: name, root: URL(fileURLWithPath: resolved, isDirectory: true))
        let description = URL(fileURLWithPath: resolved).appendingPathComponent("apelin-project.json")
        if let data = FileManager.default.contents(atPath: description.path), let json = try? JSONCoding.decode(JSONValue.self, from: data) {
            project.projectID = json["projectID"]?.stringValue
            project.kind = json["kind"]?.stringValue
            project.toolchainID = json.value(at: "environment.toolchain.id")?.stringValue
            project.sdkID = json.value(at: "environment.sdk.id")?.stringValue
        }
        return project
    }
}
