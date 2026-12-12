import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Unpacks an archive of a project or chat workspace into a new folder of it. The folder appears whole or not at all.
struct ProjectArchives: Sendable {
    let layout: EnvironmentLayout
    var extractor = ArchiveExtractor(limits: .init(maximumBytes: 2 << 30, maximumEntries: 100_000))

    struct Prepared: Sendable {
        var root: URL
        var archive: String
        var destination: [String]
    }

    func prepare(_ request: ArchiveExtractRequest) throws -> Prepared {
        let projects = ProjectLocator(layout: layout)
        let workspace = try projects.workspace(request.projectID)
        let archive = try workspace.root.appendingPathComponent(projects.checkRelative(request.path, in: workspace)).path
        var metadata = stat()
        guard stat(archive, &metadata) == 0 else { throw ApelinError(.notFound, "\(request.path) does not exist") }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw ApelinError(.badRequest, "\(request.path) is not a file") }

        let destination = try CanonicalPath.components(projects.checkRelative(request.destination, in: workspace)).map(String.init)
        guard !destination.isEmpty, !Self.isGitDirectory(destination) else {
            throw ApelinError(.badRequest, "\(request.destination) is not a folder an archive can be unpacked into")
        }
        guard lstat(workspace.root.appendingPathComponent(destination.joined(separator: "/")).path, &metadata) != 0 else {
            throw ApelinError(.conflict, "\(request.destination) already exists; name a new folder")
        }
        return Prepared(root: workspace.root, archive: archive, destination: destination)
    }

    func run(_ prepared: Prepared, staging: URL, reporter: TaskReporter) throws -> ArchiveExtractResult {
        let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
        guard mkdir(unpacked.path, 0o755) == 0 else { throw ArchiveExtractor.posix("make a folder to unpack into") }
        var skipped = 0
        let extracted = try extractor.extract(.path(prepared.archive), into: unpacked, reporter: reporter) { entry in
            // A repository's own hooks and settings can run commands, so none comes in with a file someone sent.
            guard Self.isGitDirectory(entry) else { return false }
            skipped += 1
            return true
        }
        guard extracted > 0 else { throw ApelinError(.badRequest, "the archive has no files to unpack") }
        let parent = try extractor.makeDirectories(Array(prepared.destination.dropLast()), under: prepared.root)
        let target = parent.appendingPathComponent(prepared.destination[prepared.destination.count - 1], isDirectory: true)
        guard renamex_np(unpacked.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw ArchiveExtractor.posix("make \(prepared.destination.joined(separator: "/"))")
        }
        return ArchiveExtractResult(extracted: extracted, skipped: skipped)
    }

    private static func isGitDirectory(_ components: [String]) -> Bool {
        components.contains { $0.lowercased() == ".git" }
    }
}
