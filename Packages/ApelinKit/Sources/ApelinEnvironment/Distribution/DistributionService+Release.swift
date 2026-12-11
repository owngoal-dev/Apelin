import ApelinCore
import ApelinDebian
import ApelinGit
import ApelinProtocol
import CryptoKit
import Foundation

/// Publishes a project's release builds as a GitHub Release (`distributionRelease`,
/// issue #77). Follows GitHub's immutable-release order (draft → upload assets →
/// publish) and judges every file before the first upload so a refusal uploads nothing.
extension DistributionService {
    public struct PreparedRelease: Sendable {
        let request: DistributionReleaseRequest
        let files: [URL]
        let notes: String?
    }

    static let debianPackageType = "application/vnd.debian.binary-package"

    public func prepareRelease(_ request: DistributionReleaseRequest) throws -> PreparedRelease {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let notes = request.notes.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if let notes, let kind = IssueReport(layout: layout).privateData(in: notes) {
            throw ApelinError(.badRequest, "The release notes hold \(kind), which a public release must not carry: leave it out and release again.")
        }
        let files = try builtPackages(request.files, doing: "released")
        let (project, _) = try git.open(request.projectID)
        guard let projectID = project.projectID,
              let builds = CanonicalPath.resolve(layout.data.root.appendingPathComponent("Builds").path)
        else { throw ApelinError(.badRequest, "\(project.name) has no build to release.") }
        for file in files where !file.path.hasPrefix(builds + "/" + projectID + "/") {
            throw ApelinError(.badRequest, "\(file.lastPathComponent) is not a build of \(project.name), so it is not released with its commit.")
        }
        _ = try api()
        return PreparedRelease(request: request, files: files, notes: notes)
    }

    public func release(_ prepared: PreparedRelease, staging: URL, reporter: TaskReporter) async throws -> JSONValue {
        let request = prepared.request
        let fullName = request.repository
        let api = try api()

        reporter.stage("fetching")
        let (project, repository) = try git.open(request.projectID)
        let head = repository.head()
        guard let commit = head.commit else {
            throw ApelinError(.conflict, "\(project.name) has no commit yet. Commit it and push it to \(fullName), then release again.", reason: .notPushed)
        }
        if let expected = request.commit, expected != commit {
            throw ApelinError(.conflict, "\(project.name) is at \(Self.short(commit)) now, not at \(Self.short(expected)), the commit the release was to tag. Nothing was released.", reason: .headChanged)
        }
        // Check repository access first so permission errors come back in GitHub's terms rather than a fetch failure.
        _ = try await api.pushableRepository(fullName)
        let holding = try GitService.mapping {
            try repository.branches(at: remoteURL(fullName), holding: commit, first: head.branch, credentials: git.credentialLookup, progress: GitService.fetchProgress(reporter))
        }
        guard !holding.isEmpty else {
            throw ApelinError(.conflict, "\(Self.short(commit)), the commit \(project.name) is at, is on no branch of \(fullName). Push it there first, then release again.", reason: .notPushed)
        }
        try reporter.checkCancelled()

        reporter.stage("checking")
        let packages = try stagePackages(prepared.files, digests: request.digests, in: staging, reporter: reporter)
        let tag = try Self.tag(of: packages, wanted: request.tag)
        let plan = try await plan(packages, tag: tag, commit: commit, project: project.name, fullName: fullName, api: api)
        try reporter.checkCancelled()

        reporter.stage("uploading")
        var release = if let existing = plan.release {
            existing
        } else {
            try await api.createDraftRelease(fullName, tag: tag, commit: commit, notes: prepared.notes)
        }
        for asset in plan.unfinished {
            try await api.deleteAsset(fullName, asset)
        }
        var uploaded: [String] = []
        for package in plan.uploads {
            try reporter.checkCancelled()
            let asset = try await uploadAndCheck(fullName, release: release, name: package.name, contentType: Self.debianPackageType, file: package.staged, digest: package.digest, size: package.size, api: api)
            uploaded.append(asset.name)
        }
        if plan.checksums != "unchanged" {
            try reporter.checkCancelled()
            if let old = plan.oldChecksums {
                try await api.deleteAsset(fullName, old)
            }
            let file = staging.appendingPathComponent(DistributionReleaseRequest.checksumsName)
            try plan.checksumsText.write(to: file, options: .withoutOverwriting)
            _ = try await uploadAndCheck(fullName, release: release, name: DistributionReleaseRequest.checksumsName, contentType: "text/plain", file: file, digest: Self.digest(plan.checksumsText), size: plan.checksumsText.count, api: api)
        }
        try reporter.checkCancelled()

        reporter.stage("releasing")
        var warnings: [String] = []
        var fields: [String: Any] = [:]
        let hasNotes = !(release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if plan.release != nil, let notes = prepared.notes {
            if hasNotes {
                warnings.append("The release \(tag) had notes of its own already, which were kept.")
            } else {
                fields["body"] = notes
            }
        }
        if release.draft {
            // Re-check tag before publishing because GitHub publishes onto an existing tag regardless of target_commitish.
            if let tagged = try await api.tagCommit(fullName, tag: tag), tagged != commit {
                throw Self.movedTag(tag, tagged: tagged, commit: commit, project: project.name, fullName: fullName, then: "The release stays a draft, with its files.")
            }
            fields["draft"] = false
            fields["prerelease"] = false
            fields["tag_name"] = tag
            fields["target_commitish"] = commit
            fields["make_latest"] = try await latestMark(fullName, version: packages[0].version, api: api)
        } else if release.prerelease {
            warnings.append("The release \(tag) was published before as a pre-release and stays one, so a source that takes each repository's newest stable release skips it. Mark it as a full release on GitHub if it should be taken.")
        }
        if !fields.isEmpty {
            release = try await api.updateRelease(fullName, id: release.id, fields, doing: release.draft ? "publish the release \(tag)" : "write the notes of the release \(tag)")
        }
        for warning in warnings {
            reporter.warning(warning)
        }
        return try JSONValue(encoding: DistributionReleaseResult(
            repository: fullName, tag: tag, commit: commit, url: release.htmlUrl,
            uploaded: uploaded, skipped: plan.skipped, checksums: plan.checksums,
            created: plan.release == nil, warnings: warnings,
        ))
    }

    // MARK: Planning & helpers

    struct ReleasePlan {
        var release: GitHubAPI.Release?
        var uploads: [StagedPackage] = []
        var skipped: [String] = []
        var unfinished: [GitHubAPI.Asset] = []
        var checksumsText = Data()
        var checksums = "added"
        var oldChecksums: GitHubAPI.Asset?
    }

    static func tag(of packages: [StagedPackage], wanted: String?) throws -> String {
        let ids = Set(packages.map(\.package))
        let versions = Set(packages.map(\.version))
        guard ids.count == 1, versions.count == 1, let version = versions.first else {
            throw ApelinError(.badRequest, "A release holds one package at one version, such as its roothide and rootless builds; these are \(packages.map(\.title).joined(separator: ", ")).")
        }
        guard let tag = DistributionReleaseRequest.tag(forVersion: version) else {
            throw ApelinError(.badRequest, "Version \(version) cannot name a release: a tag takes only letters, digits, periods, hyphens and underscores here. Set a version such as 1.0.2 and build again.")
        }
        if let wanted, wanted != tag {
            throw ApelinError(.conflict, "These packages are version \(version), so their tag is \(tag), not \(wanted). Nothing was released.")
        }
        for package in packages where !DistributionReleaseRequest.isAssetName(package.name) {
            throw ApelinError(.badRequest, "GitHub renames a release file named \(package.name): its package ID takes only letters, digits, periods and hyphens here.")
        }
        return tag
    }

    private func plan(_ packages: [StagedPackage], tag: String, commit: String, project: String, fullName: String, api: GitHubAPI) async throws -> ReleasePlan {
        if let tagged = try await api.tagCommit(fullName, tag: tag), tagged != commit {
            throw Self.movedTag(tag, tagged: tagged, commit: commit, project: project, fullName: fullName, then: "Nothing was uploaded.")
        }
        var plan = try await ReleasePlan(release: api.release(fullName, tag: tag))
        let assets = if let release = plan.release {
            try await api.assets(fullName, release: release.id)
        } else {
            [GitHubAPI.Asset]()
        }
        var held: [String: String] = [:]
        for asset in assets where asset.state == "uploaded" && asset.name.hasSuffix(".deb") && !packages.contains(where: { $0.name == asset.name }) {
            held[asset.name] = try await api.digest(of: asset, in: fullName)
        }
        for package in packages {
            held[package.name] = package.digest
            guard let asset = assets.first(where: { $0.name == package.name }) else {
                plan.uploads.append(package)
                continue
            }
            guard asset.state == "uploaded" else {
                plan.unfinished.append(asset)
                plan.uploads.append(package)
                continue
            }
            guard try await matches(asset, size: package.size, digest: package.digest, in: fullName, api: api) else {
                throw ApelinError(.conflict, "The release \(tag) of \(fullName) holds \(package.name) already, with other contents. A release's files are never replaced: raise the version and build again. Nothing was uploaded.")
            }
            plan.skipped.append(package.name)
        }
        plan.checksumsText = Data(held.sorted { $0.key < $1.key }.map { "\($0.value.dropFirst("sha256:".count))  \($0.key)\n" }.joined().utf8)
        if let old = assets.first(where: { $0.name == DistributionReleaseRequest.checksumsName }) {
            plan.oldChecksums = old
            let unchanged = try await matches(old, size: plan.checksumsText.count, digest: Self.digest(plan.checksumsText), in: fullName, api: api)
            plan.checksums = unchanged ? "unchanged" : "replaced"
        }
        if let release = plan.release, !release.draft, release.immutable == true, !plan.uploads.isEmpty || plan.checksums != "unchanged" {
            let names = plan.uploads.map(\.name) + (plan.checksums == "unchanged" ? [] : [DistributionReleaseRequest.checksumsName])
            throw ApelinError(.conflict, "The release \(tag) of \(fullName) is published and immutable, so GitHub takes no file added to it or changed (\(names.joined(separator: ", "))). Release a new version instead. Nothing was uploaded.")
        }
        return plan
    }

    private func uploadAndCheck(_ fullName: String, release: GitHubAPI.Release, name: String, contentType: String, file: URL, digest: String, size: Int, api: GitHubAPI) async throws -> GitHubAPI.Asset {
        let asset = try await api.uploadAsset(fullName, release: release, name: name, contentType: contentType, file: file)
        try Self.checkUploaded(asset, name: name, digest: digest, size: size)
        return asset
    }

    private func matches(_ asset: GitHubAPI.Asset, size: Int, digest: String, in fullName: String, api: GitHubAPI) async throws -> Bool {
        // Differing state or size needs no download to detect.
        guard asset.state == "uploaded", asset.size == size else { return false }
        return try await api.digest(of: asset, in: fullName) == digest
    }

    private func latestMark(_ fullName: String, version: String, api: GitHubAPI) async throws -> String {
        guard let latest = try await api.latestRelease(fullName), latest.tagName.hasPrefix("v") else { return "true" }
        let theirs = String(latest.tagName.dropFirst())
        guard DebianVersion.isValid(theirs), DebianVersion.isValid(version) else { return "true" }
        return DebianVersion.compare(version, theirs) < 0 ? "false" : "true"
    }

    static func checkUploaded(_ asset: GitHubAPI.Asset, name: String, digest: String, size: Int) throws {
        guard asset.name == name else {
            throw ApelinError(.unavailable, "GitHub named the uploaded \(name) \(asset.name).")
        }
        let answered = asset.digest?.lowercased()
        guard asset.size == size, answered == nil || answered == digest else {
            throw ApelinError(.unavailable, "GitHub holds \(name) with other contents than were uploaded. Release again to upload it once more.")
        }
    }

    static func movedTag(_ tag: String, tagged: String, commit: String, project: String, fullName: String, then: String) -> ApelinError {
        ApelinError(.conflict, "The tag \(tag) on \(fullName) names \(short(tagged)), not \(short(commit)), the commit \(project) is at. A tag is never moved: release a new version from this commit, or this version from \(short(tagged)). \(then)")
    }

    static func short(_ commit: String) -> String {
        String(commit.prefix(7))
    }

    static func digest(_ data: Data) -> String {
        "sha256:" + TransferDigest.hex(SHA256.hash(data: data))
    }
}
