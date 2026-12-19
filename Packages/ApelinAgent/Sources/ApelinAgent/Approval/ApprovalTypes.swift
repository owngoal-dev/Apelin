import enum ApelinProtocol.ApprovalMode
import struct ApelinProtocol.GitCommitSummary
import enum ApelinProtocol.GitRepositoryVisibility
import Foundation

typealias ApprovalMode = ApelinProtocol.ApprovalMode

struct ApprovalRequest: Sendable, Hashable, Codable {
    var id, toolCallID, tool, arguments, workingDirectory, projectID, fingerprint, reason: String
    var detail: ApprovalDetail
    var allowsSessionScope: Bool
}

/// Wire contract: every case name and payload structure matches Apelind's approval rules and `Tests/SessionHost`.
enum ApprovalDetail: Sendable, Hashable, Codable {
    case none
    case descriptionChanged(kind: DescriptionKind, digest: String, diff: String)
    case command(RunCodeInvocation), rootCommand(RunCodeInvocation)
    case packageRemoval(installationID: String), packagePublish(PackagePublishApproval), packageRelease(PackageReleaseApproval)
    case gitPush(remote: String, branch: String?), forcePush(ForcePushApproval), squash(SquashApproval), gitSettings(summary: String), resetToRemote(ResetToRemoteApproval)
    case toolchainSetup(ToolchainSetupApproval), sdkImport(SDKImportApproval)
    case projectRename(ProjectRenameApproval), projectDelete(ProjectDeleteApproval), otherProject(OtherProjectApproval), externalBuild(ExternalBuildApproval)
    case skillChange(SkillChangeApproval), screenControl(ScreenControlApproval)
    case feedback(IssueCreateApproval), feedbackEdit(FeedbackEditApproval), repositoryCreate(RepositoryCreateApproval), issueCreate(IssueCreateApproval)
    case repositoryFork(RepositoryForkApproval), issueComment(IssueCommentApproval), workflowDispatch(WorkflowDispatchApproval)
}

enum ScreenControlApproval: Sendable, Hashable, Codable {
    case readTree(targetID: String?), interact(targetID: String?, action: UIAction), command(RunCodeInvocation, asRoot: Bool)
}

struct PackagePublishApproval: Sendable, Hashable, Codable {
    struct Package: Sendable, Hashable, Codable { var buildID, packageID, version, architecture, bootstrap, file, digest: String }
    var repository: String
    var sourceURL: String?
    var packages: [Package]
}

struct PackageReleaseApproval: Sendable, Hashable, Codable {
    var projectID, repository, tag, commit: String
    var notes: String?
    var packages: [PackagePublishApproval.Package]
}

struct RepositoryCreateApproval: Sendable, Hashable, Codable {
    var owner: String?
    var name: String
    var visibility: GitRepositoryVisibility
    var description: String?
}

struct IssueCreateApproval: Sendable, Hashable, Codable { var repository, title, body: String }

struct RepositoryForkApproval: Sendable, Hashable, Codable {
    var repository: String
    var organization: String?
    var name: String?
    var defaultBranchOnly: Bool?
}

struct IssueCommentApproval: Sendable, Hashable, Codable {
    var repository: String
    var issueNumber: Int
    var body: String
}

struct WorkflowDispatchApproval: Sendable, Hashable, Codable {
    var repository, workflow, ref: String
    var inputs: [String: String]?
}

struct ProjectDeleteApproval: Sendable, Hashable, Codable { var projectID, folder, displayName: String }
struct ProjectRenameApproval: Sendable, Hashable, Codable { var projectID, folder, currentName, displayName: String }
struct SDKImportApproval: Sendable, Hashable, Codable { var source, url, branch, version: String }

struct FeedbackEditApproval: Sendable, Hashable, Codable {
    var repository: String
    var number: Int
    var url: String
    var title: String?
    var body: String?
    var currentTitle, currentBody: String
}

struct SkillChangeApproval: Sendable, Hashable, Codable {
    var action, name, location: String
    var replacing: Bool
    var text: String?
}

struct ExternalBuildApproval: Sendable, Hashable, Codable {
    var projectID, script, configuration: String
    var bootstrap: String?
}

struct ToolchainSetupApproval: Sendable, Hashable, Codable {
    var productID, version: String
    var components: [String]
    var sizeBytes: Int64?
}

struct OtherProjectApproval: Sendable, Hashable, Codable {
    var action, projectID, projectName: String
    var sessionID: String?
    var text: String?
}

struct ForcePushApproval: Sendable, Hashable, Codable {
    var projectID, remote: String
    var url: String?
    var branch, expectedCommit, localCommit, localSubject: String
    var overwritten: [GitCommitSummary]
    var overwrittenCount: Int
}

struct SquashApproval: Sendable, Hashable, Codable {
    var projectID, branch, base, expectedHead, message: String
    var commits: [GitCommitSummary]
    var count: Int
    var upstream: String?
    var published: Int
}

struct ResetToRemoteApproval: Sendable, Hashable, Codable {
    var projectID, remote, url, branch, remoteCommit: String
    var remoteSubject: String?
    var head: String?
    var currentBranch: String?
    var unrelatedHistories: Bool
    var lostCommitCount: Int
    var lostCommits: [GitCommitSummary]
    var changedFileCount: Int
    var changedFiles: [String]
    var overwrittenFileCount: Int
    var overwrittenFiles: [String]
    var projectFile: String

    var reason: String {
        let list: ([String], Int) -> String = { items, count in
            let shown = items.prefix(5).joined(separator: ", ")
            return count > 5 ? "\(shown) and \(count - 5) more" : shown
        }
        let subject = remoteSubject.map {
            let line = $0.components(separatedBy: .newlines).joined(separator: " ")
            return " “\(line.count > 100 ? String(line.prefix(100)) + "…" : line)”"
        } ?? ""
        let move: String? = switch (currentBranch, head) {
        case let (cur?, _) where cur != branch: "The project switches from the branch \(cur), which stays as it is, to \(branch)."
        case let (nil, head?): "HEAD moves from \(ApprovalPolicy.shortCommit(head)), where it was detached, to the branch \(branch)."
        case let (_, head?): "The branch \(branch) moves there from \(ApprovalPolicy.shortCommit(head))."
        default: nil
        }
        let saved = head == nil && changedFileCount == 0 && overwrittenFileCount == 0 ? "" : " All of it is saved first on a new branch named apelin-backup/ and the time, which is the only way back."
        return ([
            "Makes this project exactly \(remote)/\(branch) (\(url)) at \(ApprovalPolicy.shortCommit(remoteCommit))\(subject).",
            move,
            unrelatedHistories ? "The project's history and the remote's have nothing in common." : nil,
            lostCommitCount > 0 ? "\(lostCommitCount) local commit\(lostCommitCount == 1 ? "" : "s") leave\(lostCommitCount == 1 ? "s" : "") the branch: \(list(lostCommits.prefix(5).map { "“\($0.subject)”" }, lostCommitCount))." : nil,
            changedFileCount > 0 ? "Uncommitted changes to \(changedFileCount) file\(changedFileCount == 1 ? " is" : "s are") replaced: \(list(changedFiles, changedFileCount))." : nil,
            overwrittenFileCount > 0 ? "\(overwrittenFileCount) untracked file\(overwrittenFileCount == 1 ? " the remote also has is" : "s the remote also has are") overwritten: \(list(overwrittenFiles, overwrittenFileCount))." : nil,
            projectFile == "repositoryWithProjectID" ? "apelin-project.json becomes the remote's, with this project's own projectID." : projectFile == "project" ? "apelin-project.json stays this project's, since the remote has none." : nil,
            "Untracked files the remote does not have stay.\(saved) Each reset needs your approval, in every mode.",
        ] as [String?]).compactMap(\.self).joined(separator: " ")
    }
}

enum ApprovalDecision: Sendable, Hashable, Codable {
    enum Scope: String, Sendable, Hashable, Codable { case once, session }
    case approve(Scope), deny(reason: String?)
}

enum DescriptionKind: String, Sendable, Hashable, Codable { case build, packaging }

struct DescriptionState: Sendable, Hashable, Codable {
    enum Baseline: Sendable, Hashable, Codable { case matchesTemplate, approved, changed(diff: String) }
    var digest: String
    var baseline: Baseline
}

/// Read-only view of the host's private description-digest ledger.
protocol ApprovalDigestStore: Sendable {
    func state(of kind: DescriptionKind, for project: ProjectIdentity) async throws -> DescriptionState
    func packagingState(ofArtifact artifactID: String, for project: ProjectIdentity) async throws -> DescriptionState?
}

extension ApprovalDigestStore {
    func packagingState(ofArtifact _: String, for _: ProjectIdentity) async throws -> DescriptionState? {
        nil
    }
}
