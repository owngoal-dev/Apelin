import Foundation

public enum GitProjectFile: String, Codable, Sendable, Equatable {
    case repository, repositoryWithProjectID, project
}

public struct GitStatusEntry: Codable, Sendable, Equatable {
    public var path: String
    public var index: String
    public var worktree: String
    public init(path: String, index: String, worktree: String) {
        self.path = path; self.index = index; self.worktree = worktree
    }
}

public struct GitStatusRequest: OperationRequest {
    public typealias Response = GitStatusResponse
    public static let operation = AppOperation.gitStatus
    public var projectID: String
    public init(projectID: String) {
        self.projectID = projectID
    }
}

public struct GitStatusResponse: Codable, Sendable, Equatable {
    public var branch: String?
    public var head: String?
    public var entries: [GitStatusEntry]
    public init(branch: String? = nil, head: String? = nil, entries: [GitStatusEntry] = []) {
        self.branch = branch; self.head = head; self.entries = entries
    }
}

public struct GitBranchListRequest: OperationRequest {
    public typealias Response = GitBranchListResponse
    public static let operation = AppOperation.gitBranchList
    public var projectID: String
    public init(projectID: String) {
        self.projectID = projectID
    }
}

public struct GitBranchListResponse: Codable, Sendable, Equatable {
    public struct Remote: Codable, Sendable, Equatable {
        public var name: String
        public var branches: [String]
        public init(name: String, branches: [String]) {
            self.name = name; self.branches = branches
        }
    }

    /// As in `GitStatusResponse`: nil when HEAD is detached, and the name even before its first commit.
    public var branch: String?
    public var head: String?
    public var branches: [String]
    /// What the last fetch of each remote brought.
    public var remotes: [Remote]

    public init(branch: String? = nil, head: String? = nil, branches: [String] = [], remotes: [Remote] = []) {
        self.branch = branch; self.head = head; self.branches = branches; self.remotes = remotes
    }
}

/// Checks out a branch without overwriting anything uncommitted: the local `branch`; with `remote`, the
/// local branch that follows the remote's, made when missing; with `create`, a new branch at HEAD.
public struct GitBranchSwitchRequest: OperationRequest {
    public typealias Response = GitBranchSwitchResponse
    public static let operation = AppOperation.gitBranchSwitch
    public var projectID: String
    public var branch: String
    public var remote: String?
    public var create: Bool?

    public init(projectID: String, branch: String, remote: String? = nil, create: Bool? = nil) {
        self.projectID = projectID; self.branch = branch; self.remote = remote; self.create = create
    }
}

public struct GitBranchSwitchResponse: Codable, Sendable, Equatable {
    public var branch: String
    public var head: String?
    public init(branch: String, head: String? = nil) {
        self.branch = branch; self.head = head
    }
}

public struct GitDiffRequest: OperationRequest {
    public typealias Response = GitDiffResponse
    public static let operation = AppOperation.gitDiff
    public var projectID: String
    public var path: String?
    public var staged: Bool

    public init(projectID: String, path: String? = nil, staged: Bool = false) {
        self.projectID = projectID; self.path = path; self.staged = staged
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try c.decode(String.self, forKey: .projectID)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        staged = try c.decodeIfPresent(Bool.self, forKey: .staged) ?? false
    }
}

public struct GitDiffResponse: Codable, Sendable, Equatable {
    public var diff: String
    public init(diff: String) {
        self.diff = diff
    }
}

public struct GitStageRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.gitStage
    public var projectID: String
    public var paths: [String]
    public init(projectID: String, paths: [String]) {
        self.projectID = projectID; self.paths = paths
    }
}

public struct GitUnstageRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.gitUnstage
    public var projectID: String
    public var paths: [String]
    public init(projectID: String, paths: [String]) {
        self.projectID = projectID; self.paths = paths
    }
}

public struct GitCommitRequest: OperationRequest {
    public typealias Response = GitCommitResponse
    public static let operation = AppOperation.gitCommit
    public var projectID: String
    public var message: String
    public var authorName: String?
    public var authorEmail: String?
    public var all: Bool?

    public init(projectID: String, message: String, authorName: String? = nil, authorEmail: String? = nil, all: Bool? = nil) {
        self.projectID = projectID; self.message = message; self.authorName = authorName; self.authorEmail = authorEmail; self.all = all
    }
}

public struct GitCommitResponse: Codable, Sendable, Equatable {
    public var commitID: String
    public init(commitID: String) {
        self.commitID = commitID
    }
}

public struct GitInitRequest: OperationRequest {
    public typealias Response = GitInitResponse
    public static let operation = AppOperation.gitInit
    public var projectID: String
    public init(projectID: String) {
        self.projectID = projectID
    }
}

public struct GitInitResponse: Codable, Sendable, Equatable {
    public var branch: String
    public init(branch: String) {
        self.branch = branch
    }
}

public struct GitCloneRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitClone
    public var url: String
    public var branch: String
    public var projectName: String
    public init(url: String, branch: String, projectName: String) {
        self.url = url; self.branch = branch; self.projectName = projectName
    }
}

public struct GitCloneIntoRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitCloneInto
    public var projectID: String
    public var url: String
    public var branch: String?
    public init(projectID: String, url: String, branch: String? = nil) {
        self.projectID = projectID; self.url = url; self.branch = branch
    }
}

public struct GitFetchRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitFetch
    public var projectID: String
    public var remote: String?
    public var branch: String?
    public init(projectID: String, remote: String? = nil, branch: String? = nil) {
        self.projectID = projectID; self.remote = remote; self.branch = branch
    }
}

public struct GitPullRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitPull
    public var projectID: String
    public var remote: String?
    public init(projectID: String, remote: String? = nil) {
        self.projectID = projectID; self.remote = remote
    }
}

public struct GitPushRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitPush
    public var projectID: String
    public var remote: String?
    public var branch: String?
    public var url: String?
    public var forceWithLease: GitPushLease?

    public init(projectID: String, remote: String? = nil, branch: String? = nil, url: String? = nil, forceWithLease: GitPushLease? = nil) {
        self.projectID = projectID; self.remote = remote; self.branch = branch; self.url = url; self.forceWithLease = forceWithLease
    }
}

public extension ApelinError.Reason {
    static let notARepository = Self(rawValue: "notARepository")
    static let noSuchRemote = Self(rawValue: "noSuchRemote")
    static let remoteURLDiffers = Self(rawValue: "remoteURLDiffers")
    static let remoteChanged = Self(rawValue: "remoteChanged")
    static let localChanged = Self(rawValue: "localChanged")
    static let headChanged = Self(rawValue: "headChanged")
    static let uncommittedChanges = Self(rawValue: "uncommittedChanges")
}

public struct GitCredentialSummary: Codable, Sendable, Equatable, Hashable {
    public var host: String
    public var username: String
    public init(host: String, username: String) {
        self.host = host; self.username = username
    }
}

public struct GitSettingsRequest: OperationRequest {
    public typealias Response = GitSettingsResponse
    public static let operation = AppOperation.gitSettings
    public init() {}
}

public struct GitSettingsResponse: Codable, Sendable, Equatable {
    public var authorName: String?
    public var authorEmail: String?
    public var credentials: [GitCredentialSummary]

    public init(authorName: String? = nil, authorEmail: String? = nil, credentials: [GitCredentialSummary] = []) {
        self.authorName = authorName; self.authorEmail = authorEmail; self.credentials = credentials
    }
}

public struct GitAuthorSetRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.gitAuthorSet
    public var authorName: String?
    public var authorEmail: String?
    public init(authorName: String?, authorEmail: String?) {
        self.authorName = authorName; self.authorEmail = authorEmail
    }
}

public struct GitCredentialSetRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.gitCredentialSet
    public var host: String
    public var username: String
    public var token: String
    public init(host: String, username: String, token: String) {
        self.host = host; self.username = username; self.token = token
    }
}

public struct GitCredentialRemoveRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.gitCredentialRemove
    public var host: String
    public init(host: String) {
        self.host = host
    }
}

public enum GitRepositoryVisibility: String, Codable, Sendable, CaseIterable { case `public`, `private` }

public struct GitRepositoryCreateRequest: OperationRequest {
    public typealias Response = GitRepositoryCreateResponse
    public static let operation = AppOperation.gitRepositoryCreate
    public static let maximumDescriptionLength = 350
    public var name: String
    public var visibility: GitRepositoryVisibility
    public var owner: String?
    public var description: String?

    public init(name: String, visibility: GitRepositoryVisibility, owner: String? = nil, description: String? = nil) {
        self.name = name; self.visibility = visibility; self.owner = owner; self.description = description
    }

    public var problem: String? {
        guard GitHubName.isRepository(name) else {
            return "Use letters, digits, hyphens, underscores and periods for the repository's name, at most 100."
        }
        if let owner, !GitHubName.isLogin(owner) {
            return "Name the owner by its GitHub login: letters, digits and single hyphens, at most 39."
        }
        if let description, description.contains(where: \.isNewline) || description.count > Self.maximumDescriptionLength {
            return "The description is one line of at most \(Self.maximumDescriptionLength) characters."
        }
        return nil
    }
}

public struct GitRepositoryCreateResponse: Codable, Sendable, Equatable {
    public var fullName: String
    public var cloneURL: String
    public var url: String
    public init(fullName: String, cloneURL: String, url: String) {
        self.fullName = fullName; self.cloneURL = cloneURL; self.url = url
    }
}

public struct GitRepositoryForkRequest: OperationRequest, Equatable {
    public typealias Response = GitRepositoryForkResponse
    public static let operation = AppOperation.gitRepositoryFork
    public var repository: String
    public var organization: String?
    public var name: String?
    public var defaultBranchOnly: Bool?

    public init(repository: String, organization: String? = nil, name: String? = nil, defaultBranchOnly: Bool? = nil) {
        self.repository = repository; self.organization = organization; self.name = name; self.defaultBranchOnly = defaultBranchOnly
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "Name the repository as owner/name, its owner's login and its name as GitHub spells them, such as octocat/hello-world."
        }
        if let organization, !GitHubName.isLogin(organization) {
            return "Name the organization by its GitHub login: letters, digits and single hyphens, at most 39."
        }
        if let name, !GitHubName.isRepository(name) {
            return "Use letters, digits, hyphens, underscores and periods for the fork's name, at most 100."
        }
        return nil
    }
}

public struct GitRepositoryForkResponse: Codable, Sendable, Equatable {
    public var fullName: String
    public var url: String
    public var cloneURL: String
    public var defaultBranch: String?
    public var isPrivate: Bool

    public init(fullName: String, url: String, cloneURL: String, defaultBranch: String? = nil, isPrivate: Bool) {
        self.fullName = fullName; self.url = url; self.cloneURL = cloneURL
        self.defaultBranch = defaultBranch; self.isPrivate = isPrivate
    }
}

public struct GitIssueCreateRequest: OperationRequest {
    public typealias Response = GitIssueCreateResponse
    public static let operation = AppOperation.gitIssueCreate
    public var repository: String
    public var title: String
    public var body: String
    public init(repository: String, title: String, body: String) {
        self.repository = repository; self.title = title; self.body = body
    }

    public var problem: String? {
        GitHubName.isFullName(repository) ? nil
            : "Name the repository as owner/name, its owner's login and its name as GitHub spells them, such as octocat/hello-world."
    }
}

public struct GitIssueCreateResponse: Codable, Sendable, Equatable {
    public var number: Int
    public var url: String
    public var repository: String
    public init(number: Int, url: String, repository: String) {
        self.number = number; self.url = url; self.repository = repository
    }
}

public struct GitIssueCommentRequest: OperationRequest, Equatable {
    public typealias Response = GitIssueCommentResponse
    public static let operation = AppOperation.gitIssueComment
    public var repository: String
    public var issueNumber: Int
    public var body: String

    public init(repository: String, issueNumber: Int, body: String) {
        self.repository = repository; self.issueNumber = issueNumber; self.body = body
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "Name the repository as owner/name, its owner's login and its name as GitHub spells them, such as octocat/hello-world."
        }
        guard issueNumber >= 1 else {
            return "An issue's number is 1 or more."
        }
        return nil
    }
}

public struct GitIssueCommentResponse: Codable, Sendable, Equatable {
    public var id: Int
    public var url: String
    public var repository: String
    public var issueNumber: Int

    public init(id: Int, url: String, repository: String, issueNumber: Int) {
        self.id = id; self.url = url; self.repository = repository; self.issueNumber = issueNumber
    }
}

public struct GitWorkflowSummary: Codable, Sendable, Equatable, Hashable {
    public var id: Int
    public var name: String
    public var path: String
    public var state: String
    public var url: String

    public init(id: Int, name: String, path: String, state: String, url: String) {
        self.id = id; self.name = name; self.path = path; self.state = state; self.url = url
    }
}

public struct GitWorkflowListRequest: OperationRequest, Equatable {
    public typealias Response = GitWorkflowListResponse
    public static let operation = AppOperation.gitWorkflowList
    public var repository: String

    public init(repository: String) {
        self.repository = repository
    }

    public var problem: String? {
        GitHubName.isFullName(repository) ? nil
            : "Name the repository as owner/name, its owner's login and its name as GitHub spells them, such as octocat/hello-world."
    }
}

public struct GitWorkflowListResponse: Codable, Sendable, Equatable {
    public var repository: String
    public var workflows: [GitWorkflowSummary]

    public init(repository: String, workflows: [GitWorkflowSummary]) {
        self.repository = repository; self.workflows = workflows
    }
}

public struct GitWorkflowRunRequest: OperationRequest, Equatable {
    public typealias Response = GitWorkflowRunResponse
    public static let operation = AppOperation.gitWorkflowRun
    public var repository: String
    public var workflow: String
    public var ref: String
    public var inputs: [String: String]?

    public init(repository: String, workflow: String, ref: String, inputs: [String: String]? = nil) {
        self.repository = repository; self.workflow = workflow; self.ref = ref; self.inputs = inputs
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "Name the repository as owner/name, its owner's login and its name as GitHub spells them, such as octocat/hello-world."
        }
        guard GitHubName.isWorkflow(workflow) else {
            return "Name the workflow by its file name (such as ci.yml) or numeric workflow id, without slashes or path traversal."
        }
        guard GitHubName.isRef(ref) else {
            return "Name a valid git branch or tag for ref, such as main."
        }
        if let inputs {
            for (key, value) in inputs {
                guard !key.isEmpty, !key.unicodeScalars.contains("\0"), !value.unicodeScalars.contains("\0") else {
                    return "Workflow inputs must have non-empty keys without NUL characters."
                }
            }
        }
        return nil
    }
}

public struct GitWorkflowRunResponse: Codable, Sendable, Equatable {
    public var repository: String
    public var workflow: String
    public var ref: String
    public var dispatched: Bool
    public var actionsURL: String

    public init(repository: String, workflow: String, ref: String, dispatched: Bool, actionsURL: String) {
        self.repository = repository; self.workflow = workflow; self.ref = ref
        self.dispatched = dispatched; self.actionsURL = actionsURL
    }
}

public struct GitWorkflowRunSummary: Codable, Sendable, Equatable, Hashable {
    public var id: Int
    public var name: String
    public var displayTitle: String?
    public var status: String
    public var conclusion: String?
    public var event: String
    public var branch: String?
    public var sha: String
    public var url: String
    public var createdAt: String?
    public var updatedAt: String?

    public init(
        id: Int, name: String, displayTitle: String? = nil, status: String, conclusion: String? = nil,
        event: String, branch: String? = nil, sha: String, url: String, createdAt: String? = nil, updatedAt: String? = nil,
    ) {
        self.id = id; self.name = name; self.displayTitle = displayTitle; self.status = status
        self.conclusion = conclusion; self.event = event; self.branch = branch; self.sha = sha
        self.url = url; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct GitWorkflowRunListRequest: OperationRequest, Equatable {
    public typealias Response = GitWorkflowRunListResponse
    public static let operation = AppOperation.gitWorkflowRunList
    public static let defaultLimit = 10
    public static let maximumLimit = 30
    public var repository: String
    public var workflow: String?
    public var branch: String?
    public var limit: Int?

    public init(repository: String, workflow: String? = nil, branch: String? = nil, limit: Int? = nil) {
        self.repository = repository; self.workflow = workflow; self.branch = branch; self.limit = limit
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "Name the repository as owner/name, its owner's login and its name as GitHub spells them, such as octocat/hello-world."
        }
        if let workflow, !GitHubName.isWorkflow(workflow) {
            return "Name the workflow by its file name (such as ci.yml) or numeric workflow id, without slashes or path traversal."
        }
        if let branch, !GitHubName.isRef(branch) {
            return "Name a valid git branch, such as main."
        }
        return nil
    }
}

public struct GitWorkflowRunListResponse: Codable, Sendable, Equatable {
    public var repository: String
    public var runs: [GitWorkflowRunSummary]

    public init(repository: String, runs: [GitWorkflowRunSummary]) {
        self.repository = repository; self.runs = runs
    }
}

public enum GitHubName {
    public static func isFullName(_ fullName: String) -> Bool {
        let parts = fullName.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && isLogin(parts[0]) && isRepository(parts[1])
    }

    public static func isLogin(_ name: String) -> Bool {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        return (1 ... 39).contains(name.count) && name.allSatisfy(allowed.contains)
            && !name.hasPrefix("-") && !name.hasSuffix("-") && !name.contains("--")
    }

    public static func isRepository(_ name: String) -> Bool {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        return (1 ... 100).contains(name.count) && name.allSatisfy(allowed.contains)
            && name != "." && name != ".." && !name.lowercased().hasSuffix(".git")
    }

    public static func isWorkflow(_ workflow: String) -> Bool {
        guard (1 ... 255).contains(workflow.count),
              workflow != ".", workflow != "..", !workflow.contains(".."),
              !workflow.contains("/"), !workflow.contains("\\"),
              !workflow.contains("?"), !workflow.contains("#"), !workflow.contains("%"),
              !workflow.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else { return false }
        return !workflow.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public static func isRef(_ ref: String) -> Bool {
        guard (1 ... 255).contains(ref.count),
              !ref.hasPrefix("/"), !ref.hasSuffix("/"), !ref.hasPrefix("-"),
              !ref.contains(".."), !ref.contains("//"),
              !ref.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return true
    }

    public static func fullName(remoteURL url: String) -> String? {
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com", components.port == nil,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil
        else { return nil }
        var path = components.path
        if path.hasSuffix("/") {
            path.removeLast()
        }
        if path.lowercased().hasSuffix(".git") {
            path.removeLast(4)
        }
        guard path.hasPrefix("/") else { return nil }
        let fullName = String(path.dropFirst())
        return isFullName(fullName) ? fullName : nil
    }
}

public struct GitPushLease: Codable, Sendable, Hashable {
    public var expectedCommit: String
    public var localCommit: String?
    public init(expectedCommit: String, localCommit: String? = nil) {
        self.expectedCommit = expectedCommit; self.localCommit = localCommit
    }

    public var problem: String? {
        Self.isCommitID(expectedCommit) && (localCommit.map(Self.isCommitID) ?? true) ? nil
            : "A lease names full commit IDs: 40 lowercase hexadecimal digits (64 in a SHA-256 repository)."
    }

    public static func isCommitID(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64)
            && text.utf8.allSatisfy { (0x30 ... 0x39).contains($0) || (0x61 ... 0x66).contains($0) }
    }
}

public struct GitCommitSummary: Codable, Sendable, Hashable {
    public var commit: String
    public var subject: String
    public init(commit: String, subject: String) {
        self.commit = commit; self.subject = subject
    }
}

public struct GitBranchComparison: Codable, Sendable, Hashable {
    public var branch: String
    public var local: String
    public var localSubject: String
    public var remote: String?
    public var pushURL: String?
    public var remoteOnly: [GitCommitSummary]
    public var remoteOnlyCount: Int

    public init(
        branch: String, local: String, localSubject: String, remote: String?,
        pushURL: String? = nil, remoteOnly: [GitCommitSummary] = [], remoteOnlyCount: Int = 0,
    ) {
        self.branch = branch; self.local = local; self.localSubject = localSubject; self.remote = remote
        self.pushURL = pushURL; self.remoteOnly = remoteOnly; self.remoteOnlyCount = remoteOnlyCount
    }
}

public struct GitSquashRequest: OperationRequest {
    public typealias Response = GitSquashResponse
    public static let operation = AppOperation.gitSquash
    public var projectID: String
    public var base: String?
    public var count: Int?
    public var message: String?
    public var expectedHead: String?
    public var preview: Bool?

    public init(projectID: String, base: String? = nil, count: Int? = nil, message: String? = nil, expectedHead: String? = nil, preview: Bool? = nil) {
        self.projectID = projectID; self.base = base; self.count = count; self.message = message; self.expectedHead = expectedHead; self.preview = preview
    }
}

public struct GitSquashResponse: Codable, Sendable, Hashable {
    public var branch: String
    public var previousHead: String
    public var base: String
    public var commits: [GitCommitSummary]
    public var count: Int
    public var upstream: String?
    public var published: Int
    public var commit: String?

    public init(
        branch: String, previousHead: String, base: String, commits: [GitCommitSummary],
        count: Int, upstream: String? = nil, published: Int = 0, commit: String? = nil,
    ) {
        self.branch = branch; self.previousHead = previousHead; self.base = base; self.commits = commits
        self.count = count; self.upstream = upstream; self.published = published; self.commit = commit
    }
}

public struct GitRemoteSummary: Codable, Sendable, Equatable {
    public var name: String
    public var url: String?
    public var pushURL: String?
    public var hidesCredential: Bool?

    public init(name: String, url: String?, pushURL: String? = nil, hidesCredential: Bool? = nil) {
        self.name = name; self.url = url; self.pushURL = pushURL; self.hidesCredential = hidesCredential
    }
}

public struct GitRemoteListRequest: OperationRequest {
    public typealias Response = GitRemoteListResponse
    public static let operation = AppOperation.gitRemoteList
    public var projectID: String
    public init(projectID: String) {
        self.projectID = projectID
    }
}

public struct GitRemoteListResponse: Codable, Sendable, Equatable {
    public var remotes: [GitRemoteSummary]
    public init(remotes: [GitRemoteSummary]) {
        self.remotes = remotes
    }
}

public struct GitRemoteSetRequest: OperationRequest {
    public typealias Response = GitRemoteSetResponse
    public static let operation = AppOperation.gitRemoteSet
    public var projectID: String
    public var name: String
    public var url: String
    public init(projectID: String, name: String, url: String) {
        self.projectID = projectID; self.name = name; self.url = url
    }
}

public struct GitRemoteSetResponse: Codable, Sendable, Equatable {
    public var remote: GitRemoteSummary
    public var previousURL: String?
    public init(remote: GitRemoteSummary, previousURL: String? = nil) {
        self.remote = remote; self.previousURL = previousURL
    }
}

public struct GitRemoteRemoveRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.gitRemoteRemove
    public var projectID: String
    public var name: String
    public init(projectID: String, name: String) {
        self.projectID = projectID; self.name = name
    }
}

public enum GitRemoteName {
    public static let maximumLength = 64

    public static func problem(_ name: String) -> String? {
        if looksLikeAddress(name) {
            return "“\(name)” is an address, not a remote's name. A remote is a name such as origin: add one at that address first, then name it."
        }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard (1 ... maximumLength).contains(name.count), name.allSatisfy(allowed.contains),
              let first = name.first, first.isASCII, first.isLetter || first.isNumber,
              !name.contains(".."), !name.hasSuffix("."), !name.hasSuffix(".lock")
        else {
            return "A remote's name is letters, digits, periods, underscores and hyphens, at most \(maximumLength), starting with a letter or digit, such as origin or upstream."
        }
        return nil
    }

    public static func looksLikeAddress(_ name: String) -> Bool {
        name.contains("://") || name.contains("@") || name.contains(":")
            || name.hasPrefix("/") || name.hasPrefix("./") || name.hasPrefix("../") || name.hasPrefix("~")
    }

    public static func existingProblem(_ name: String) -> String? {
        if looksLikeAddress(name) {
            return problem(name)
        }
        return name.isEmpty || name.hasPrefix("-") || name.contains("\0") ? "“\(name)” is not a remote's name." : nil
    }
}

public enum GitRemoteURL {
    public static let maximumLength = 2048

    public static func problem(_ url: String) -> String? {
        guard url.count <= maximumLength,
              !url.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty
        else { return "Give the repository's HTTPS address, such as https://github.com/owner/name.git." }
        guard components.user == nil, components.password == nil, components.query == nil, components.fragment == nil else {
            return "Give the address without a user, token, query or fragment: Apelin offers the saved credential for its host itself."
        }
        return nil
    }

    public static func shown(_ url: String) -> (url: String?, hidden: Bool) {
        guard var components = URLComponents(string: url), components.scheme != nil else {
            return url.contains("@") || url.contains("?") ? (nil, true) : (url, false)
        }
        let hidden = components.user != nil || components.password != nil || components.query != nil || components.fragment != nil
        components.user = nil; components.password = nil; components.query = nil; components.fragment = nil
        return (components.string, hidden)
    }
}

public struct GitCommitLine: Codable, Sendable, Equatable {
    public var commit: String
    public var subject: String
    public init(commit: String, subject: String) {
        self.commit = commit; self.subject = subject
    }
}

public struct GitResetPreviewRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitResetPreview
    public var projectID: String
    public var remote: String
    public var branch: String?
    public init(projectID: String, remote: String, branch: String? = nil) {
        self.projectID = projectID; self.remote = remote; self.branch = branch
    }
}

public struct GitResetPreview: Codable, Sendable, Equatable {
    public static let listed = 50
    public var remote: String
    public var url: String
    public var branch: String
    public var remoteCommit: String
    public var remoteSubject: String?
    public var head: String?
    public var currentBranch: String?
    public var unrelatedHistories: Bool
    public var lostCommitCount: Int
    public var lostCommits: [GitCommitLine]
    public var changedFileCount: Int
    public var changedFiles: [GitStatusEntry]
    public var overwrittenFileCount: Int
    public var overwrittenFiles: [String]
    public var projectFile: GitProjectFile
    public var upToDate: Bool

    public init(
        remote: String, url: String, branch: String, remoteCommit: String, remoteSubject: String? = nil,
        head: String? = nil, currentBranch: String? = nil, unrelatedHistories: Bool = false,
        lostCommitCount: Int = 0, lostCommits: [GitCommitLine] = [], changedFileCount: Int = 0,
        changedFiles: [GitStatusEntry] = [], overwrittenFileCount: Int = 0, overwrittenFiles: [String] = [],
        projectFile: GitProjectFile = .project, upToDate: Bool = false,
    ) {
        self.remote = remote; self.url = url; self.branch = branch; self.remoteCommit = remoteCommit
        self.remoteSubject = remoteSubject; self.head = head; self.currentBranch = currentBranch
        self.unrelatedHistories = unrelatedHistories; self.lostCommitCount = lostCommitCount; self.lostCommits = lostCommits
        self.changedFileCount = changedFileCount; self.changedFiles = changedFiles
        self.overwrittenFileCount = overwrittenFileCount; self.overwrittenFiles = overwrittenFiles
        self.projectFile = projectFile; self.upToDate = upToDate
    }
}

public struct GitResetToRemoteRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.gitResetToRemote
    public var projectID: String
    public var remote: String
    public var branch: String
    public var expectedRemoteCommit: String
    public var expectedHead: String?
    public var expectedURL: String?

    public init(projectID: String, remote: String, branch: String, expectedRemoteCommit: String, expectedHead: String?, expectedURL: String? = nil) {
        self.projectID = projectID; self.remote = remote; self.branch = branch
        self.expectedRemoteCommit = expectedRemoteCommit; self.expectedHead = expectedHead; self.expectedURL = expectedURL
    }
}

public extension ApelinService {
    func gitStatus(projectID: String) async throws -> GitStatusResponse {
        try await send(GitStatusRequest(projectID: projectID))
    }

    func gitBranches(projectID: String) async throws -> GitBranchListResponse {
        try await send(GitBranchListRequest(projectID: projectID))
    }

    func gitSwitchBranch(_ request: GitBranchSwitchRequest) async throws -> GitBranchSwitchResponse {
        try await send(request)
    }

    func gitDiff(projectID: String, path: String? = nil, staged: Bool = false) async throws -> GitDiffResponse {
        try await send(GitDiffRequest(projectID: projectID, path: path, staged: staged))
    }

    func gitStage(projectID: String, paths: [String]) async throws {
        _ = try await send(GitStageRequest(projectID: projectID, paths: paths))
    }

    func gitUnstage(projectID: String, paths: [String]) async throws {
        _ = try await send(GitUnstageRequest(projectID: projectID, paths: paths))
    }

    func gitCommit(_ request: GitCommitRequest) async throws -> GitCommitResponse {
        try await send(request)
    }

    func gitInit(projectID: String) async throws -> GitInitResponse {
        try await send(GitInitRequest(projectID: projectID))
    }

    func gitClone(url: String, branch: String, projectName: String) async throws -> TaskHandle {
        try await send(GitCloneRequest(url: url, branch: branch, projectName: projectName))
    }

    func gitCloneInto(_ request: GitCloneIntoRequest) async throws -> TaskHandle {
        try await send(request)
    }

    func gitFetch(projectID: String, remote: String? = nil, branch: String? = nil) async throws -> TaskHandle {
        try await send(GitFetchRequest(projectID: projectID, remote: remote, branch: branch))
    }

    func gitPull(projectID: String, remote: String? = nil) async throws -> TaskHandle {
        try await send(GitPullRequest(projectID: projectID, remote: remote))
    }

    func gitPush(_ request: GitPushRequest) async throws -> TaskHandle {
        try await send(request)
    }

    func gitSettings() async throws -> GitSettingsResponse {
        try await send(GitSettingsRequest())
    }

    func gitAuthorSet(name: String?, email: String?) async throws {
        _ = try await send(GitAuthorSetRequest(authorName: name, authorEmail: email))
    }

    func gitCredentialSet(_ request: GitCredentialSetRequest) async throws {
        _ = try await send(request)
    }

    func gitCredentialRemove(host: String) async throws {
        _ = try await send(GitCredentialRemoveRequest(host: host))
    }

    func gitRepositoryCreate(_ request: GitRepositoryCreateRequest) async throws -> GitRepositoryCreateResponse {
        try await send(request)
    }

    func gitRepositoryFork(_ request: GitRepositoryForkRequest) async throws -> GitRepositoryForkResponse {
        try await send(request)
    }

    func gitIssueCreate(repository: String, title: String, body: String) async throws -> GitIssueCreateResponse {
        try await send(GitIssueCreateRequest(repository: repository, title: title, body: body))
    }

    func gitIssueComment(_ request: GitIssueCommentRequest) async throws -> GitIssueCommentResponse {
        try await send(request)
    }

    func gitWorkflowList(repository: String) async throws -> GitWorkflowListResponse {
        try await send(GitWorkflowListRequest(repository: repository))
    }

    func gitWorkflowRun(_ request: GitWorkflowRunRequest) async throws -> GitWorkflowRunResponse {
        try await send(request)
    }

    func gitWorkflowRunList(_ request: GitWorkflowRunListRequest) async throws -> GitWorkflowRunListResponse {
        try await send(request)
    }

    func gitSquash(_ request: GitSquashRequest) async throws -> GitSquashResponse {
        try await send(request)
    }

    func gitRemoteList(projectID: String) async throws -> GitRemoteListResponse {
        try await send(GitRemoteListRequest(projectID: projectID))
    }

    func gitRemoteSet(projectID: String, name: String, url: String) async throws -> GitRemoteSetResponse {
        try await send(GitRemoteSetRequest(projectID: projectID, name: name, url: url))
    }

    func gitRemoteRemove(projectID: String, name: String) async throws {
        _ = try await send(GitRemoteRemoveRequest(projectID: projectID, name: name))
    }

    func gitResetPreview(_ request: GitResetPreviewRequest) async throws -> TaskHandle {
        try await send(request)
    }

    func gitResetToRemote(_ request: GitResetToRemoteRequest) async throws -> TaskHandle {
        try await send(request)
    }
}
