import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinGit
import ApelinProtocol
import Darwin
import Foundation

/// Publishing built packages under `Builds/` into the linked repository's `debs/`.
/// Every package is copied and hashed into staging, verified against its digest,
/// and checked for collisions before any file moves into `debs/`.
extension DistributionService {
    private struct PublishResult: Encodable {
        let published, skipped: [String]
        let sourceURL, repository: String
        let commit: String?
    }

    public func preparePublish(_ request: DistributionPublishRequest) throws -> (DistributionRepository, [URL]) {
        let maximum = DistributionPublishRequest.maximumFiles
        guard !request.files.isEmpty, request.files.count <= maximum else {
            throw ApelinError(.badRequest, "Publish between 1 and \(maximum) packages at a time.")
        }
        let files = try builtPackages(request.files, doing: "published")
        if let digests = request.digests {
            guard digests.count == files.count else {
                throw ApelinError(.badRequest, "Name one digest for each package: \(files.count) packages, \(digests.count) digests.")
            }
            guard digests.allSatisfy(DistributionPublishRequest.isDigest) else {
                throw ApelinError(.badRequest, "A package's digest is sha256: and 64 lowercase hex digits, as its build recorded it.")
            }
        }
        guard let linked = linked() else {
            throw ApelinError(.notFound, "No package repository is linked. Create or link one in Settings ▸ Git.")
        }
        if let wanted = request.repository, wanted.lowercased() != linked.fullName.lowercased() {
            throw ApelinError(.conflict, "The linked package repository is now \(linked.fullName), not \(wanted).")
        }
        _ = try api()
        return (linked, files)
    }

    public func publish(_ linked: DistributionRepository, files: [URL], digests: [String]? = nil, staging: URL, reporter: TaskReporter) async throws -> JSONValue {
        let project = try git.projects.locate(linked.projectID)
        let repository = try GitRepository(at: project.root)
        _ = try git.pull(git.preparePull(GitPullRequest(projectID: linked.projectID)), reporter: reporter)
        try reporter.checkCancelled()
        reporter.stage("preparing")
        let packages = try stagePackages(files, digests: digests, in: staging, reporter: reporter)
        let debs = project.root.appendingPathComponent("debs", isDirectory: true)
        try Self.ensureDirectory(debs, label: "debs/", conflict: "debs in \(project.name) is not a folder.")
        // Validate every destination name before moving any file.
        var added: [StagedPackage] = []
        var skipped: [String] = []
        var metadata = stat()
        for package in packages {
            let destination = debs.appendingPathComponent(package.name)
            guard lstat(destination.path, &metadata) == 0 else {
                added.append(package)
                continue
            }
            guard metadata.st_mode & S_IFMT == S_IFREG,
                  FileManager.default.contentsEqual(atPath: destination.path, andPath: package.staged.path)
            else {
                throw ApelinError(.conflict, "debs/\(package.name) is already published with other contents. Raise the version and build again.")
            }
            skipped.append(package.name)
        }
        var titles: [String] = []
        for package in added {
            try FileManager.default.moveItem(at: package.staged, to: debs.appendingPathComponent(package.name))
            if !titles.contains(package.title) {
                titles.append(package.title)
            }
        }
        var commit: String?
        if !added.isEmpty {
            try repository.stage(added.map { "debs/" + $0.name })
            let login = (try? credentials.credential(forHost: GitHubAPI.host))?.username ?? "apelin"
            commit = try repository.commit(message: "Publish " + titles.joined(separator: ", "), author: author(repository, login: login))
        }
        // Push even when all packages were skipped so a prior unpushed commit reaches GitHub.
        try reporter.checkCancelled()
        reporter.stage("pushing")
        _ = try GitService.mapping { try repository.push(credentials: git.credentialLookup) }
        return try JSONValue(encoding: PublishResult(published: added.map(\.name), skipped: skipped, sourceURL: linked.sourceURL, repository: linked.fullName, commit: commit))
    }

    func builtPackages(_ paths: [String], doing what: String) throws -> [URL] {
        let builds = CanonicalPath.resolve(layout.data.root.appendingPathComponent("Builds").path)
        return try paths.map { path in
            guard let builds, !path.utf8.contains(0), let resolved = CanonicalPath.resolve(path),
                  resolved.hasPrefix(builds + "/"), resolved.hasSuffix(".deb")
            else { throw ApelinError(.badRequest, "Only a package Apelin built can be \(what).") }
            var metadata = stat()
            guard lstat(resolved, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw ApelinError(.notFound, "\((resolved as NSString).lastPathComponent) is not there.")
            }
            guard metadata.st_size <= Self.maximumPackageBytes else {
                throw ApelinError(.badRequest, "\((resolved as NSString).lastPathComponent) is over 100 MB, which GitHub refuses.")
            }
            return URL(fileURLWithPath: resolved)
        }
    }

    struct StagedPackage {
        let staged: URL
        let name, title, package, version, digest: String
        let size: Int
    }

    func stagePackages(_ files: [URL], digests: [String]?, in staging: URL, reporter: TaskReporter) throws -> [StagedPackage] {
        let builds = CanonicalPath.resolve(layout.data.root.appendingPathComponent("Builds").path)
        var packages: [StagedPackage] = []
        for (index, file) in files.enumerated() {
            guard let builds else { throw ApelinError(.conflict, "\(file.lastPathComponent) is no longer a package in Apelin's build folder.") }
            let staged = staging.appendingPathComponent("package-\(index).deb")
            let copied = try TransferDigest.copyHashing(file, inside: URL(fileURLWithPath: builds), to: staged) { size in
                guard size <= Int64(Self.maximumPackageBytes) else {
                    throw ApelinError(.badRequest, "\(file.lastPathComponent) is over 100 MB, which GitHub refuses.")
                }
                try reporter.checkCancelled()
            }
            try reporter.checkCancelled()
            let digest = "sha256:" + copied.sha256
            if let expected = digests?[index], digest != expected {
                throw ApelinError(.conflict, "\(file.lastPathComponent) is \(digest), not \(expected), the digest its build recorded: it changed since, so none of the packages went in. Build it again.")
            }
            let control = try DebianControlFile(parsing: DebArchiveReader.control(of: .path(staged.path)))
            guard let package = control["Package"], let version = control["Version"], let architecture = control["Architecture"] else {
                throw ApelinError(.badRequest, "\(file.lastPathComponent) has no Package, Version or Architecture.")
            }
            let name = try Self.packageFileName(package: package, version: version, architecture: architecture)
            guard !packages.contains(where: { $0.name == name }) else {
                throw ApelinError(.badRequest, "Two of these packages are \(name); publish one of them.")
            }
            packages.append(StagedPackage(staged: staged, name: name, title: "\(package) \(version)", package: package, version: version, digest: digest, size: Int(copied.size)))
        }
        return packages
    }
}
