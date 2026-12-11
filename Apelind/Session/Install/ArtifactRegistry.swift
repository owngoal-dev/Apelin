import ApelinCore
import ApelinProtocol
import Foundation

/// Records `.deb` artifacts emitted by `apelin-build` (`<state>/artifacts.json`), newest `maximumCount` kept.
actor ArtifactRegistry {
    struct Artifact: Codable, Equatable, Sendable {
        var artifactID: String
        var path: String
        var digest: String
        var packageID: String?
        var version: String?
        var projectID: String?
        var buildID: String?
        var packagingDigest: String?
        var recordedAt: Date
        var packageFiles: [String]?
    }

    static let maximumCount = 256

    private let file: URL
    private var artifacts: [Artifact] = []
    private var unreadable: [JSONValue] = []
    private var loaded = false

    init(file: URL) {
        self.file = file
    }

    @discardableResult
    func record(event payload: JSONValue?, buildID: TaskID) -> Artifact? {
        loadIfNeeded()
        guard let payload,
              let artifactID = payload["artifactID"]?.stringValue, Self.validID(artifactID),
              let path = payload["path"]?.stringValue, path.hasPrefix("/"), !CanonicalPath.containsNUL(path),
              let digest = payload["digest"]?.stringValue.flatMap(InstallDigest.normalized)
        else { return nil }
        let artifact = Artifact(
            artifactID: artifactID,
            path: path,
            digest: digest,
            packageID: payload["packageID"]?.stringValue,
            version: payload["version"]?.stringValue,
            projectID: payload["projectID"]?.stringValue,
            buildID: buildID.rawValue,
            packagingDigest: payload["packagingDigest"]?.stringValue,
            recordedAt: Date(),
            packageFiles: Self.packageFiles(payload["packageFiles"]),
        )
        artifacts.removeAll { $0.artifactID == artifactID }
        artifacts.append(artifact)
        artifacts = Array(artifacts.suffix(Self.maximumCount))
        save()
        return artifact
    }

    func forget(buildID: TaskID) {
        loadIfNeeded()
        let count = artifacts.count
        artifacts.removeAll { $0.buildID == buildID.rawValue }
        if artifacts.count != count {
            save()
        }
    }

    func artifact(_ id: String) -> Artifact? {
        loadIfNeeded(); return artifacts.last { $0.artifactID == id }
    }

    func artifact(path: String) -> Artifact? {
        loadIfNeeded(); return artifacts.last { $0.path == path }
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && !id.hasPrefix("file:") && !CanonicalPath.containsNUL(id) && !id.contains("/")
    }

    static func packageFiles(_ value: JSONValue?) -> [String]? {
        guard case let .array(items)? = value else { return nil }
        let paths = items.compactMap(\.stringValue).filter { $0.hasPrefix("/") && $0.utf8.count <= 4096 && !CanonicalPath.containsNUL($0) }
        return Array(paths.prefix(BuildArtifact.maximumPackageFiles))
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: file) else { return }
        do {
            let list = try JSONCoding.decode(PreservedList<Artifact>.self, from: data)
            // Rebase stored paths after roothide renames its `.jbroot-<id>` on reboot (issue #34).
            artifacts = list.items.map { artifact in
                var current = artifact
                current.path = BootstrapRootPath.rebased(artifact.path, onto: file.path)
                return current
            }
            unreadable = list.unreadable
        } catch {
            // Preserve unreadable file beside rather than overwriting with empty state (issue #33).
            UnreadableFile.setAside(file)
        }
    }

    private func save() {
        try? writePrivateJSON(PreservedList(artifacts, unreadable: unreadable), to: file)
    }
}

enum InstallDigest {
    static func normalized(_ digest: String) -> String? {
        normalizeSHA256Hex(digest)
    }
}
