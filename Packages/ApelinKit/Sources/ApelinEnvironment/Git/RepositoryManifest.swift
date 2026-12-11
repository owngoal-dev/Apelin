import ApelinCore
import ApelinGit
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

/// Settles a remote repository's `apelin-project.json` coming into a project folder
/// (issue #32) so a project never adopts an ID already used by another project,
/// session, build, memory, or custom instruction, and never loses its own.
final class RepositoryManifest {
    static let fileName = ProjectStore.projectFileName

    let ownID: String?
    let mayTakeTheirs: Bool
    private let projects: ProjectLocator
    private let root: URL

    private(set) var file: GitProjectFile = .project
    @objc private(set) dynamic var projectID: String?

    init(ownID: String?, mayTakeTheirs: Bool, root: URL, projects: ProjectLocator) {
        self.ownID = ownID
        self.mayTakeTheirs = mayTakeTheirs
        self.root = root
        self.projects = projects
        projectID = ownID
    }

    static func forImport(into root: URL, projects: ProjectLocator) -> RepositoryManifest? {
        guard let data = try? ProjectFiles.read(fileName, in: root), ProjectManifestIdentity.isBareWorkspace(data),
              let id = ProjectManifestIdentity.projectID(in: data)
        else { return nil }
        return RepositoryManifest(ownID: id, mayTakeTheirs: !ProjectReferences(data: projects.layout.data).names(id), root: root, projects: projects)
    }

    var replacement: GitClone.Replacement {
        GitClone.Replacement(path: Self.fileName) { [self] theirs in try settle(theirs) }
    }

    func settle(_ theirs: Data) throws -> Data {
        guard let theirID = ProjectManifestIdentity.projectID(in: theirs) else {
            throw ApelinError(.badRequest, "The repository's \(Self.fileName) does not read as a project's: it is not a JSON object with a projectID. Fix it in the repository, or use a branch without it.")
        }
        if theirID == ownID || mayTakeTheirs && isFree(theirID) {
            file = .repository
            projectID = theirID
            return theirs
        }
        let id = ownID ?? UUID().uuidString.lowercased()
        guard let ours = ProjectManifestIdentity.replacing(theirID, with: id, in: theirs) else {
            throw ApelinError(.badRequest, "The repository's \(Self.fileName) has its projectID in more than one place, so it cannot be given this project's.")
        }
        file = .repositoryWithProjectID
        projectID = id
        return ours
    }

    @objc private dynamic func isFree(_ id: String) -> Bool {
        guard ProjectManifestIdentity.isApelinID(id) else { return false }
        let others = projects.all().filter { $0.root.standardizedFileURL.path != root.standardizedFileURL.path }
        guard !others.contains(where: { $0.projectID == id }) else { return false }
        return !ProjectReferences(data: projects.layout.data).names(id)
    }
}

/// Collects project IDs referenced by sessions, builds, memories, and custom instructions.
/// If any source cannot be read, `uncertain` treats every ID as in use.
struct ProjectReferences {
    private var ids: Set<String> = []
    private var uncertain = false

    private static let maximumSessionBytes = 1 << 20

    init(data: DataFolder) {
        readSessions(data.sessions)
        if let builds = try? FileManager.default.contentsOfDirectory(atPath: data.root.appendingPathComponent("Builds", isDirectory: true).path) {
            ids.formUnion(builds)
        }
        do { try ids.formUnion(MemoryStore(root: data.root).read().records.compactMap(\.projectID)) }
        catch { uncertain = true }
        if let instructions = CustomInstructionsStore(root: data.root).projectIDs() {
            ids.formUnion(instructions)
        } else {
            uncertain = true
        }
    }

    func names(_ id: String) -> Bool {
        uncertain || ids.contains(id)
    }

    private mutating func readSessions(_ sessions: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: sessions.path) else { return }
        for entry in entries where !entry.hasPrefix(".") {
            let file = sessions.appendingPathComponent(entry, isDirectory: true).appendingPathComponent("session.json")
            var metadata = stat()
            guard lstat(file.path, &metadata) == 0 else { continue }
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= Self.maximumSessionBytes,
                  let data = FileManager.default.contents(atPath: file.path),
                  let session = try? JSONCoding.decode(JSONValue.self, from: data)
            else {
                uncertain = true
                continue
            }
            if let id = session["project"]?["id"]?.stringValue {
                ids.insert(id)
            }
        }
    }
}
