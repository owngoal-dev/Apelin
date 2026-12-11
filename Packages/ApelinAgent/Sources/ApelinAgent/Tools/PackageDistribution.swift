import enum ApelinProject.ConfigurationName
import struct ApelinProtocol.DistributionPublishRequest
import struct ApelinProtocol.DistributionReleaseRequest
import enum ApelinProtocol.FeedbackRules
import enum ApelinProtocol.GitHubName
import Foundation
import KWWKAI

/// Shared release-build validation for `apelin_package_publish` and `apelin_package_release` (issues #21, #77, #79).
enum PackageDistribution {
    static func buildIDs(_ arguments: JSONValue, key: String, max: Int, verb: String, past: String) throws -> [String] {
        guard let ids = arguments.argStrings(key)?.map({ $0.trimmingCharacters(in: .whitespaces) }),
              !ids.isEmpty, !ids.contains(where: \.isEmpty)
        else {
            throw ToolArgumentError("Nothing was \(past): name the build_id of each release build to \(verb), as apelin_project_build answered it.")
        }
        guard ids.count <= max else {
            throw ToolArgumentError("Nothing was \(past): \(verb) at most \(max) packages at a time.")
        }
        var seen: Set<String> = []
        for id in ids {
            guard seen.insert(id).inserted else { throw ToolArgumentError("Nothing was \(past): \(id) is named twice.") }
        }
        return ids
    }

    static func validateBuilds(
        ids: [String],
        records: [PackageBuildRecord?],
        requiredProjectID: String?,
        verb: String,
        past: String,
    ) throws -> [PackagePublishApproval.Package] {
        guard records.count == ids.count else {
            throw ToolDeniedError(message: "Nothing was \(past): the builds' package records could not be read.")
        }
        var problems: [String] = []
        var packages: [PackagePublishApproval.Package] = []
        for (id, record) in zip(ids, records) {
            guard let record else {
                problems.append("No build \(id) made a package: give the build_id apelin_project_build answered, which is also its package artifact's id.")
                continue
            }
            let package = "\(record.packageID) \(record.version) for \(record.architecture)"
            if let requiredProjectID, record.projectID != requiredProjectID {
                problems.append("\(id) is a build of another project; a release tags this project's commit, so release only this project's builds.")
                continue
            }
            // Issue #21: exact ConfigurationName spelling ("Release").
            guard record.configuration == ConfigurationName.release.rawValue else {
                problems.append("\(id) is a \(record.configuration) build of \(package); \(verb) a release build, made by apelin_project_build with configuration release and the bootstrap, once for roothide and once for rootless.")
                continue
            }
            guard record.present else {
                problems.append("The package of \(id), \(package), is no longer in Apelin's build folder: build it again.")
                continue
            }
            if let twin = packages.first(where: { $0.packageID == record.packageID && $0.version == record.version && $0.architecture == record.architecture }) {
                problems.append("\(twin.buildID) and \(id) are both \(package): \(verb) one of them.")
                continue
            }
            packages.append(PackagePublishApproval.Package(
                buildID: record.buildID, packageID: record.packageID, version: record.version,
                architecture: record.architecture, bootstrap: record.bootstrap, file: record.file, digest: record.digest,
            ))
        }
        guard problems.isEmpty else { throw ToolArgumentError("Nothing was \(past). " + problems.joined(separator: " ")) }
        return packages
    }
}

enum PackagePublish {
    static let buildIDsKey = "build_ids"
    static let noRepository = "Nothing was published: no package repository is linked. Ask the user to create or link one in Settings ▸ Git ▸ Publishing, then publish again."
    static let signInNeeded = "Nothing was published: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then publish again."

    static func buildIDs(_ arguments: JSONValue) throws -> [String] {
        try PackageDistribution.buildIDs(arguments, key: buildIDsKey, max: DistributionPublishRequest.maximumFiles, verb: "publish", past: "published")
    }

    static func approval(for ids: [String], publication: PackagePublication) throws -> PackagePublishApproval {
        let packages = try PackageDistribution.validateBuilds(ids: ids, records: publication.builds, requiredProjectID: nil, verb: "publish", past: "published")
        guard let repository = publication.repository else { throw ToolDeniedError(message: noRepository) }
        guard publication.signedIn != false else { throw ToolDeniedError(message: signInNeeded) }
        return PackagePublishApproval(repository: repository.fullName, sourceURL: repository.sourceURL, packages: packages)
    }
}

enum PackageRelease {
    static let buildIDsKey = "build_ids"
    static let repositoryKey = "repository"
    static let notesKey = "notes"
    static let signInNeeded = "Nothing was released: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then release again."

    static func buildIDs(_ arguments: JSONValue) throws -> [String] {
        try PackageDistribution.buildIDs(arguments, key: buildIDsKey, max: DistributionReleaseRequest.maximumFiles, verb: "release", past: "released")
    }

    static func approval(for ids: [String], arguments: JSONValue, facts: PackageReleaseFacts, project: ProjectIdentity) throws -> PackageReleaseApproval {
        let packages = try PackageDistribution.validateBuilds(ids: ids, records: facts.builds, requiredProjectID: project.id, verb: "release", past: "released")
        let tag = try tag(of: packages)
        let repository = try repository(arguments, facts: facts)
        let notes = try notes(arguments)
        guard let commit = facts.commit else {
            throw ToolDeniedError(message: "Nothing was released: the project has no commit yet. Commit it with git_commit, push it to \(repository) with git_push, then release again.")
        }
        guard facts.signedIn != false else { throw ToolDeniedError(message: signInNeeded) }
        return PackageReleaseApproval(projectID: project.id, repository: repository, tag: tag, commit: commit, notes: notes, packages: packages)
    }

    private static func tag(of packages: [PackagePublishApproval.Package]) throws -> String {
        let ids = Set(packages.map(\.packageID))
        let versions = Set(packages.map(\.version)).sorted()
        guard ids.count == 1, versions.count == 1, let version = versions.first else {
            let named = packages.map { "\($0.buildID) (\($0.packageID) \($0.version))" }.joined(separator: ", ")
            throw ToolArgumentError("Nothing was released: a release holds one package at one version, such as its roothide and its rootless build; these are \(named).")
        }
        guard let tag = DistributionReleaseRequest.tag(forVersion: version) else {
            throw ToolArgumentError("Nothing was released: version \(version) cannot name a release, whose tag takes only letters, digits, periods, hyphens and underscores. Ask the user for a version such as 1.0.2, set it in apelin-project.json and build again.")
        }
        for package in packages {
            let name = "\(package.packageID)_\(version)_\(package.architecture).deb"
            guard DistributionReleaseRequest.isAssetName(name) else {
                throw ToolArgumentError("Nothing was released: GitHub renames a release file named \(name), so its package ID cannot be released as it is.")
            }
        }
        return tag
    }

    private static func repository(_ arguments: JSONValue, facts: PackageReleaseFacts) throws -> String {
        guard let named = arguments.argNonEmptyString(repositoryKey)?.trimmingCharacters(in: .whitespaces) else {
            guard let origin = facts.githubRemotes.first else {
                throw ToolArgumentError("Nothing was released: the project has no remote on github.com. Ask the user which GitHub repository (owner/name) the release goes to; its commit must be pushed there first.")
            }
            return origin
        }
        guard GitHubName.isFullName(named) else {
            throw ToolArgumentError("Nothing was released: name the GitHub repository as owner/name, exactly as the user named it, such as octocat/hello-world.")
        }
        return facts.githubRemotes.first { $0.lowercased() == named.lowercased() } ?? named
    }

    private static func notes(_ arguments: JSONValue) throws -> String? {
        guard let notes = arguments.argNonEmptyString(notesKey), !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard notes.utf8.count <= DistributionReleaseRequest.maximumNotesBytes else {
            throw ToolArgumentError("Nothing was released: the notes are at most \(DistributionReleaseRequest.maximumNotesBytes / 1024) KB.")
        }
        if let kind = FeedbackRules.privateData(in: notes) {
            let refusal = FeedbackRules.Refusal(
                "Nothing was released: the notes hold \(kind), which a public release must not carry; leave it out",
                matches: FeedbackRules.privateDataMatches(in: notes),
            )
            throw ToolArgumentError(refusal.explanation + ".")
        }
        return notes
    }
}
