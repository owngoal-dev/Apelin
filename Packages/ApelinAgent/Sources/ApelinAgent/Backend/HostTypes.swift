import ApelinProtocol
import Foundation
import KWWKAI

// MARK: - Approval evidence & shared failures

enum ApprovalEvidence: Sendable, Hashable, Codable {
    case relaxed, preset(String), templateMatch(digest: String), digestApproved(digest: String), user(requestID: String, fingerprint: String), notRequired
    static let sessionRequestID = "session"
}

struct HostRefusedPresetError: Error, LocalizedError, Sendable { var message: String; var errorDescription: String? {
    message
} }
struct ToolFailure: Error, LocalizedError, Sendable, Equatable { var message: String; var errorDescription: String? {
    message
} }

// MARK: - shell_run

/// Wire shape matched by Apelind's AgentRunCode / Tests/SessionHost/RootRunChecks.swift.
enum RunCodeInvocation: Sendable, Hashable, Codable {
    case argv([String]), shell(String), script(interpreter: String, source: String)

    var screenProgram: String? {
        switch self {
        case let .argv(argv): ScreenConsent.program(inArgv: argv)
        case let .shell(text): ScreenConsent.program(in: text)
        case let .script(interpreter, source): ScreenConsent.program(inArgv: [interpreter, source])
        }
    }
}

struct RunCodeResponse: Sendable, Hashable, Codable {
    var exitCode: Int32
    var stdout, stderr: String
    var truncated = false, durationMilliseconds = 0
    var timedOut: Bool?

    init(exitCode: Int32, stdout: String, stderr: String, truncated: Bool = false, durationMilliseconds: Int = 0, timedOut: Bool = false) {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
        self.truncated = truncated; self.durationMilliseconds = durationMilliseconds; self.timedOut = timedOut ? true : nil
    }
}

// MARK: - Build, install, packages, respring

struct BuildDiagnostic: Sendable, Hashable, Codable {
    var severity: DiagnosticSeverity
    var file: String?
    var line, column: Int?
    var field: String?
    var message: String
}

struct ToolBuildArtifact: Sendable, Hashable, Codable {
    enum Kind: String, Sendable, Hashable, Codable { case package, dylib, executable, bundle, dSYM }
    var id: String; var kind: Kind; var name, digest: String
}

struct BuildResponse: Sendable, Hashable, Codable {
    var buildID: String; var succeeded: Bool
    var diagnostics: [BuildDiagnostic] = []; var artifacts: [ToolBuildArtifact] = []
    var logExcerpt = ""; var identifierHint: String?
}

struct DistributionCheckResponse: Sendable, Hashable, Codable { var ready: Bool; var issues: [BuildDiagnostic] = []; var note: String? }

struct InstallResponse: Sendable, Hashable, Codable {
    var transactionID: String; var installationID: String?; var packageID, version: String
    var succeeded: Bool; var message = ""; var conflicts: [InstallConflict]?; var relaunchHint: String?
}

struct RemovePackageResponse: Sendable, Hashable, Codable { var transactionID: String; var succeeded: Bool; var message = "" }
struct InstallationListToolResponse: Sendable, Hashable, Codable { var installations: [ListedInstallation]; var truncated = false }

struct ListedInstallation: Sendable, Hashable, Codable {
    var installationID, packageID, version: String
    var projectID, project, buildID: String?
    var installedAt: Date; var removable: Bool; var reason: String?
}

struct RespringResponse: Sendable, Hashable, Codable { var succeeded: Bool; var reconnectHint: String? }

// MARK: - Diagnostics, logs, crashes, screen

struct ConfirmLoadedResponse: Sendable, Hashable, Codable {
    static let markerBasis = "Judged by the marker line alone: the target's image list is never read, on any iOS version."
    var loaded: Bool; var basis = Self.markerBasis; var markerLogged: Bool
    var filterMatches: Bool?; var targetProcess: String?
    var logEvidence: [String] = []; var notes = ""
}

struct ToolLogEntry: Sendable, Hashable, Codable { var date: Date; var process: String; var subsystem: String?; var level, message: String }
struct ReadLogsResponse: Sendable, Hashable, Codable { var entries: [ToolLogEntry]; var truncated = false }
struct ListCrashesResponse: Sendable, Equatable, Codable { var reports: [CrashReportSummary] }
struct ReadCrashResponse: Sendable, Hashable, Codable { var reportID, text: String; var truncated = false }
struct SymbolicateCrashResponse: Sendable, Equatable, Codable { var reportID: String; var matchedImageUUID: String?; var crashedThread: [SymbolicatedFrame]; var suspects: [String] = [] }
struct CaptureScreenResponse: Sendable, Hashable, Codable { var attachmentID, mimeType: String; var width, height: Int; var imageData: Data? }
struct UIElementNode: Sendable, Hashable, Codable { var id, role: String; var label, value: String?; var frame: [Double] = []; var children: [UIElementNode] = [] }
struct ReadUITreeResponse: Sendable, Hashable, Codable { var root: UIElementNode }

enum UIAction: Sendable, Hashable, Codable {
    case tap(x: Double, y: Double), tapElement(id: String), typeText(String)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMilliseconds: Int), pressButton(String)
    static let defaultSwipeMilliseconds = 300
}

struct UIActionResponse: Sendable, Hashable, Codable { var performed: Bool; var message = ""; var typedTextMatches: Bool?; var fieldValues: [String]? }
struct RegisteredSDK: Sendable, Hashable { var sdkID, rootPath, platform, version: String }

// MARK: - Projects

enum TemplateValue: Sendable, Hashable, Codable {
    case string(String), boolean(Bool), integer(Int), list([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let v = try? container.decode(Bool.self) {
            self = .boolean(v)
        } else if let v = try? container.decode(Int.self) {
            self = .integer(v)
        } else if let v = try? container.decode([String].self) {
            self = .list(v)
        } else {
            self = try .string(container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(v): try container.encode(v)
        case let .boolean(v): try container.encode(v)
        case let .integer(v): try container.encode(v)
        case let .list(v): try container.encode(v)
        }
    }
}

struct ProjectTemplate: Sendable, Hashable, Codable {
    struct Parameter: Sendable, Hashable, Codable { var name, kind: String; var summary: String?; var defaultValue: TemplateValue? }
    var id, name, kind: String; var summary: String?; var parameters: [Parameter] = []
}

struct ProjectTemplateListResponse: Sendable, Hashable, Codable { var templates: [ProjectTemplate] }

struct ProjectCreateToolResponse: Sendable, Hashable, Codable {
    var projectID, name, link: String; var identifierHint: String?; var next: String

    init(projectID: String, name: String, identifierHint: String? = nil) {
        self.projectID = projectID; self.name = name; link = ApelinLink.project(projectID); self.identifierHint = identifierHint
        next = "Open its first conversation with apelin_conversation_create and project \"\(projectID)\"; without project, a conversation never opens in the new project."
    }
}

struct ProjectListToolResponse: Sendable, Hashable, Codable { var projects: [ListedProject]; var truncated: Bool }

struct ListedProject: Sendable, Hashable, Codable {
    var folder, projectID, displayName, buildSystem: String; var isThisProject: Bool; var link: String

    init(folder: String, projectID: String, displayName: String, buildSystem: String, isThisProject: Bool) {
        self.folder = folder; self.projectID = projectID; self.displayName = displayName
        self.buildSystem = buildSystem; self.isThisProject = isThisProject; link = ApelinLink.project(projectID)
    }
}

struct ProjectDeleteToolResponse: Sendable, Hashable, Codable {
    var projectID, folder: String
    var deleted = "The project's folder with every file in it, and its conversations, which were closed first; Apelin no longer lists them."
}

struct ProjectRenameToolResponse: Sendable, Hashable, Codable {
    var projectID, folder, displayName: String; var changed: Bool; var link: String; var identifierHint: String?

    init(projectID: String, folder: String, displayName: String, changed: Bool) {
        self.projectID = projectID; self.folder = folder; self.displayName = displayName
        self.changed = changed; link = ApelinLink.project(projectID)
    }
}

// MARK: - Git & feedback

struct GitDiffToolResponse: Sendable, Hashable, Codable { var diff: String; var truncated = false }
struct GitPathsToolResponse: Sendable, Hashable, Codable { var paths: [String] }
struct GitRefUpdate: Sendable, Hashable, Codable { var ref: String; var from: String?; var to: String }

struct GitTaskToolResponse: Sendable, Hashable, Codable {
    var remote, branch, commit, from, to: String?; var upToDate: Bool?; var updated: [GitRefUpdate]?
    var comparison: GitBranchComparison?; var forced: Bool?; var note, projectFile: String?
}

struct RepositoryCreateToolResponse: Sendable, Hashable, Codable { var fullName, cloneURL, url, next: String }
struct RepositoryForkToolResponse: Sendable, Hashable, Codable { var fullName, url, cloneURL: String; var defaultBranch: String?; var isPrivate: Bool; var note: String }
struct GitHubIssueResponse: Sendable, Hashable, Codable { var repository: String; var issue: Int; var url: String }
struct GitHubIssueCommentResponse: Sendable, Hashable, Codable { var id: Int; var url, repository: String; var issueNumber: Int }
struct WorkflowListToolResponse: Sendable, Hashable, Codable { var repository: String; var workflows: [GitWorkflowSummary] }
struct WorkflowRunToolResponse: Sendable, Hashable, Codable { var repository, workflow, ref: String; var dispatched: Bool; var actionsURL, next: String }
struct WorkflowRunListToolResponse: Sendable, Hashable, Codable { var repository: String; var runs: [GitWorkflowRunSummary] }
struct GitSquashToolResponse: Sendable, Hashable, Encodable { var squashed: GitSquashResponse; var note: String }
struct GitResetPreviewToolResponse: Sendable, Hashable, Codable { var approval: ResetToRemoteApproval; var upToDate: Bool }
struct GitResetToolResponse: Sendable, Hashable, Codable { var remote, branch, commit: String; var previousHead, backupBranch, projectFile: String? }

struct FeedbackReadToolResponse: Sendable, Hashable, Codable {
    var repository: String; var issue: Int; var url, title, state, author: String
    var openedByUser: Bool; var body: String; var footer: String?; var revision: String

    init(repository: String, issue: Int, url: String, title: String, state: String, author: String, openedByUser: Bool, body: String, footer: String?) {
        self.repository = repository; self.issue = issue; self.url = url; self.title = title; self.state = state
        self.author = author; self.openedByUser = openedByUser; self.body = body; self.footer = footer
        revision = FeedbackEdit.revision(title: title, body: body)
    }
}

struct FeedbackEditToolResponse: Sendable, Hashable, Codable {
    var repository: String; var issue: Int; var url: String; var changed: [String]; var revision: String

    init(repository: String, issue: Int, url: String, changed: [String], title: String, body: String) {
        self.repository = repository; self.issue = issue; self.url = url; self.changed = changed
        revision = FeedbackEdit.revision(title: title, body: body)
    }
}

// MARK: - Models & Conversations

struct ConversationModelInfo: Sendable, Hashable, Codable {
    var provider: String?
    var model: String?
    var reasoningEffort: String?
    var serviceTier: String?
}

struct AvailableModel: Sendable, Hashable, Codable {
    var provider: String
    var account: String?
    var model: String
    var reasoningEfforts: [String]?
    var serviceTiers: [String]?
    var isCurrent: Bool
}

struct ModelListToolResponse: Sendable, Hashable, Codable {
    var current: ConversationModelInfo?
    var models: [AvailableModel]
    var note: String?
}

struct ConversationCreateToolResponse: Sendable, Hashable, Codable {
    var sessionID, taskID, link, project, projectID, projectLink: String
    var provider, model, reasoningEffort, serviceTier: String?
    var isThisProject: Bool; var note: String?

    init(
        sessionID: String, taskID: String, project: ProjectIdentity, isThisProject: Bool,
        provider: String? = nil, model: String? = nil, reasoningEffort: String? = nil, serviceTier: String? = nil,
    ) {
        self.sessionID = sessionID; self.taskID = taskID; link = ApelinLink.conversation(sessionID)
        self.project = project.name.rawValue; projectID = project.id; projectLink = ApelinLink.project(project.id)
        self.provider = provider; self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
        self.isThisProject = isThisProject
        note = isThisProject ? "It opened in this conversation's own project, \(project.name.rawValue). For another project, such as a workspace apelin_project_create just made, pass project (its folder name or projectID)." : nil
    }
}

struct ConversationActionToolResponse: Sendable, Hashable, Codable {
    var sessionID, done: String
    var provider, model, reasoningEffort, serviceTier: String?

    init(
        sessionID: String, done: String,
        provider: String? = nil, model: String? = nil, reasoningEffort: String? = nil, serviceTier: String? = nil,
    ) {
        self.sessionID = sessionID; self.done = done
        self.provider = provider; self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
    }
}

struct ConversationSummary: Sendable, Hashable, Codable {
    var sessionID, link: String; var title, project: String?; var state: String; var openedBy: String?
    var provider, model, reasoningEffort, serviceTier: String?
    var updatedAt: Date; var isThisConversation: Bool

    init(
        sessionID: String, title: String? = nil, project: String? = nil, state: String, openedBy: String? = nil,
        provider: String? = nil, model: String? = nil, reasoningEffort: String? = nil, serviceTier: String? = nil,
        updatedAt: Date, isThisConversation: Bool = false,
    ) {
        self.sessionID = sessionID; link = ApelinLink.conversation(sessionID); self.title = title; self.project = project
        self.state = state; self.openedBy = openedBy
        self.provider = provider; self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
        self.updatedAt = updatedAt; self.isThisConversation = isThisConversation
    }
}

struct ConversationListToolResponse: Sendable, Hashable, Codable { var conversations: [ConversationSummary]; var note: String? }
enum ConversationState: String, Sendable, Hashable, Codable { case running, waitingForApproval, idle, ended }
struct ConversationMessage: Sendable, Hashable, Codable { var seq: UInt64; var role, text: String }
struct ConversationApproval: Sendable, Hashable, Codable { var approvalID, tool, reason: String }

struct ConversationReadToolResponse: Sendable, Hashable, Codable {
    var sessionID, link: String; var title: String?; var state: ConversationState
    var provider, model, reasoningEffort, serviceTier: String?
    var messages: [ConversationMessage]; var pendingApprovals: [ConversationApproval]
    var lastSeq: UInt64; var truncated, timedOut: Bool

    init(
        sessionID: String, title: String? = nil, state: ConversationState,
        provider: String? = nil, model: String? = nil, reasoningEffort: String? = nil, serviceTier: String? = nil,
        messages: [ConversationMessage] = [], pendingApprovals: [ConversationApproval] = [],
        lastSeq: UInt64, truncated: Bool = false, timedOut: Bool = false,
    ) {
        self.sessionID = sessionID; link = ApelinLink.conversation(sessionID); self.title = title; self.state = state
        self.provider = provider; self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
        self.messages = messages; self.pendingApprovals = pendingApprovals; self.lastSeq = lastSeq; self.truncated = truncated; self.timedOut = timedOut
    }
}

// MARK: - Toolchains, SDKs & environment

struct ProjectEnvironmentSummary: Sendable, Hashable, Codable { var toolchainID, sdkID: String? }

struct InstalledToolchain: Sendable, Hashable, Codable {
    var id, version: String; var components: [String]; var newestSDK, selfTests: String?
    var isDefault = false; var problem, outdated: String?; var boundByThisProject = false

    static let earlierRetargetNote = "Set up by an earlier version of Apelin: " + earlierRetargetFacts
    static let earlierRetargetFacts = "it builds as before, but it lacks otool-classic and ranlib, so otool and llvm-otool fail whatever the flags, and so does ar with the s modifier (ar rcs); libtool -static -o <name>.a <objects> makes the same indexed archive. Setting its release up again with apelin_toolchain_setup (or a newer one when apelin_toolchain_list no longer offers it, as for 27.0) adds a toolchain that has them, under another ID, beside it; then bind the project to it with apelin_project_set_environment."
}

struct AvailableToolchain: Sendable, Hashable, Codable {
    var productID, version: String; var sizeBytes: Int64; var newestSDK, recommendedSDK, minimumIOS: String?
    var cpuFeatures: [String] = []; var swift, swiftUnavailable, unavailable: String?; var installedAs: [String] = []
}

struct ToolchainListToolResponse: Sendable, Hashable, Codable {
    var installed: [InstalledToolchain]; var available: [AvailableToolchain] = []
    var catalogProblem: String?; var runningTasks = 0; var project: ProjectEnvironmentSummary?
}

struct InstalledSDK: Sendable, Hashable, Codable {
    var id, version: String; var targets: [String] = []; var swiftCompilerVersion: String?
    var readBy: [String] = []; var boundByThisProject = false
}

struct AvailableSDK: Sendable, Hashable, Codable { var version, branch, source, sourceURL: String; var readBy: [String] = [] }
struct SDKListToolResponse: Sendable, Hashable, Codable { var installed: [InstalledSDK]; var available: [AvailableSDK] = []; var sourceProblems: [String] = []; var project: ProjectEnvironmentSummary? }
struct ToolchainTaskToolResponse: Sendable, Hashable, Codable { var succeeded: Bool; var toolchain: InstalledToolchain?; var stages: [String] = [], failedTests: [String] = [], warnings: [String] = []; var message: String? }
struct SDKImportToolResponse: Sendable, Hashable, Codable { var succeeded: Bool; var sdk: InstalledSDK?; var stages: [String] = [], warnings: [String] = []; var message: String? }
struct EnvironmentDiagnostic: Sendable, Hashable, Codable { var code, severity, message: String }
struct EnvironmentCheckToolResponse: Sendable, Equatable, Codable { var toolchain, sdk: ProjectComponentBinding; var diagnostics: [EnvironmentDiagnostic] = [] }
struct ProjectEnvironmentSetToolResponse: Sendable, Equatable, Codable { var toolchain, sdk: ProjectComponentBinding; var changed: [String]; var warnings: [String] = [] }

// MARK: - Package publishing & releasing

struct PackagePublication: Sendable, Hashable, Codable {
    struct Repository: Sendable, Hashable, Codable { var fullName: String; var sourceURL: String? }
    var repository: Repository?; var signedIn: Bool?; var builds: [PackageBuildRecord?]
}

struct PackageBuildRecord: Sendable, Hashable, Codable {
    var buildID, projectID, configuration, bootstrap, packageID, version, architecture, file, digest: String
    var present: Bool
}

struct PackagePublishToolResponse: Sendable, Hashable, Codable {
    var repository: String; var sourceURL: String?; var published, alreadyPublished: [String]
    var commit: String?; var next: String
}

struct PackageReleaseFacts: Sendable, Hashable, Codable { var commit, branch: String?; var githubRemotes: [String]; var signedIn: Bool?; var builds: [PackageBuildRecord?] }

struct PackageReleaseToolResponse: Sendable, Hashable, Codable {
    var repository, tag, commit, url: String; var uploaded, alreadyThere: [String]
    var checksums: String; var created: Bool; var warnings: [String]; var next: String
}

// MARK: - Agent tool extensions

struct ToolExtensionCallResponse: Sendable { var text: String; var files: [ToolExtensionFile] = []; var failure: ToolExtensionFailure? }
struct ToolExtensionFile: Sendable { var name, mimeType: String?; var descriptor: OwnedDescriptor }
struct ToolExtensionFailure: Sendable, Hashable { var code, message: String }
