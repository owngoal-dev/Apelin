import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

extension HostClient {
    // MARK: Git

    func gitStatus() async throws -> GitStatusResponse {
        try await git("git status") { try await service.gitStatus(projectID: project.id) }
    }

    func gitInit() async throws -> GitInitResponse {
        try await git("git init") { try await service.gitInit(projectID: project.id) }
    }

    func gitRemoteList() async throws -> GitRemoteListResponse {
        try await git("git remote list") { try await service.gitRemoteList(projectID: project.id) }
    }

    func gitRemoteSet(name: String, url: String) async throws -> GitRemoteSetResponse {
        try await git("git remote set") { try await service.gitRemoteSet(projectID: project.id, name: name, url: url) }
    }

    func gitSettings() async throws -> GitSettingsResponse {
        try await git("git settings") { try await service.gitSettings() }
    }

    func gitFetch(remote: String? = nil, branch: String? = nil) async throws -> GitTaskToolResponse {
        try await gitTask("git fetch") { try await service.gitFetch(projectID: project.id, remote: remote, branch: branch) }
    }

    func gitPull(remote: String? = nil) async throws -> GitTaskToolResponse {
        try await gitTask("git pull") { try await service.gitPull(projectID: project.id, remote: remote) }
    }

    func gitCommit(message: String, all: Bool = false) async throws -> GitCommitResponse {
        try await git("git commit") { try await service.gitCommit(GitCommitRequest(projectID: project.id, message: message, all: all ? true : nil)) }
    }

    func gitDiff(path: String? = nil, staged: Bool = false) async throws -> GitDiffToolResponse {
        let (diff, truncated) = try await Self.bounded(git("git diff") { try await service.gitDiff(projectID: project.id, path: path, staged: staged) }.diff, bytes: Self.maximumDiffBytes)
        return GitDiffToolResponse(diff: diff, truncated: truncated)
    }

    func gitStage(paths: [String]) async throws -> GitPathsToolResponse {
        try await git("git stage") { try await service.gitStage(projectID: project.id, paths: paths) }
        return GitPathsToolResponse(paths: paths)
    }

    func gitUnstage(paths: [String]) async throws -> GitPathsToolResponse {
        try await git("git unstage") { try await service.gitUnstage(projectID: project.id, paths: paths) }
        return GitPathsToolResponse(paths: paths)
    }

    func gitPush(remote: String? = nil, branch: String? = nil, url: String? = nil, lease: GitPushLease? = nil) async throws -> GitTaskToolResponse {
        try await gitTask("git push", host: url.flatMap { URLComponents(string: $0)?.host }, forced: lease != nil) {
            try await service.gitPush(GitPushRequest(projectID: project.id, remote: remote, branch: branch, url: url, forceWithLease: lease))
        }
    }

    func gitSquash(base: String? = nil, count: Int? = nil, message: String? = nil, expectedHead: String? = nil, preview: Bool) async throws -> GitSquashResponse {
        try await git("git squash") { try await service.gitSquash(GitSquashRequest(projectID: project.id, base: base, count: count, message: message, expectedHead: expectedHead, preview: preview ? true : nil)) }
    }

    func gitClone(url: String, branch: String? = nil) async throws -> GitTaskToolResponse {
        try await gitTask("git clone", host: URLComponents(string: url)?.host) { try await service.gitCloneInto(GitCloneIntoRequest(projectID: project.id, url: url, branch: branch)) }
    }

    func gitRemoteRemove(name: String) async throws -> GitRemoteListResponse {
        try await git("git remote remove") { try await service.gitRemoteRemove(projectID: project.id, name: name) }
        return try await gitRemoteList()
    }

    func gitResetPreview(remote: String, branch: String?) async throws -> GitResetPreviewToolResponse {
        let remotes = await (try? service.gitRemoteList(projectID: project.id).remotes) ?? []
        let host = remotes.first { $0.name == remote }?.url.flatMap { URLComponents(string: $0)?.host }
        let json = try await gitTaskResult("git reset preview", host: host) { try await service.gitResetPreview(GitResetPreviewRequest(projectID: project.id, remote: remote, branch: branch)) }
        guard let preview = try? json?.decode(GitResetPreview.self) else { throw ToolFailure(message: "What a reset to \(remote) would discard could not be read.") }
        return GitResetPreviewToolResponse(approval: Self.resetApproval(preview, projectID: project.id), upToDate: preview.upToDate)
    }

    func gitResetToRemote(_ card: ResetToRemoteApproval) async throws -> GitResetToolResponse {
        let json = try await gitTaskResult("git reset to remote", host: URLComponents(string: card.url)?.host) {
            try await service.gitResetToRemote(GitResetToRemoteRequest(projectID: project.id, remote: card.remote, branch: card.branch, expectedRemoteCommit: card.remoteCommit, expectedHead: card.head, expectedURL: card.url))
        }
        return GitResetToolResponse(
            remote: card.remote, branch: json?["branch"]?.stringValue ?? card.branch, commit: json?["commit"]?.stringValue ?? card.remoteCommit,
            previousHead: json?["previousHead"]?.stringValue, backupBranch: json?["backupBranch"]?.stringValue,
            projectFile: json?["projectFile"]?.stringValue.flatMap(GitProjectFile.init(rawValue:)).flatMap(Self.projectFileNote),
        )
    }

    static func resetApproval(_ p: GitResetPreview, projectID: String) -> ResetToRemoteApproval {
        let shown = 10
        return ResetToRemoteApproval(
            projectID: projectID, remote: p.remote, url: p.url, branch: p.branch, remoteCommit: p.remoteCommit, remoteSubject: p.remoteSubject,
            head: p.head, currentBranch: p.currentBranch, unrelatedHistories: p.unrelatedHistories, lostCommitCount: p.lostCommitCount,
            lostCommits: p.lostCommits.prefix(shown).map { GitCommitSummary(commit: $0.commit, subject: $0.subject) },
            changedFileCount: p.changedFileCount, changedFiles: p.changedFiles.prefix(shown).map(\.path),
            overwrittenFileCount: p.overwrittenFileCount, overwrittenFiles: Array(p.overwrittenFiles.prefix(shown)), projectFile: p.projectFile.rawValue,
        )
    }

    func gitSetAuthor(name: String?, email: String?) async throws -> GitSettingsResponse {
        try await gitSettingsAfter("git set author") { try await service.gitAuthorSet(name: name, email: email) }
    }

    func gitSaveCredential(host: String, username: String, token: String) async throws -> GitSettingsResponse {
        try await gitSettingsAfter("git save credential") { try await service.gitCredentialSet(GitCredentialSetRequest(host: host, username: username, token: token)) }
    }

    func gitRemoveCredential(host: String) async throws -> GitSettingsResponse {
        try await gitSettingsAfter("git remove credential") { try await service.gitCredentialRemove(host: host) }
    }

    private func gitSettingsAfter(_ operation: String, _ body: () async throws -> Void) async throws -> GitSettingsResponse {
        try await git(operation, body)
        return try await gitSettings()
    }

    // MARK: GitHub repositories, issues & feedback

    static let repositorySignInNeeded = "Nothing was created: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then try again."
    static let forkSignInNeeded = "Nothing was forked: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then try again."
    static let issueSignInNeededToPost = "Nothing was posted: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then try again."
    static let workflowDispatchSignInNeeded = "Nothing was dispatched: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then try again."
    static let gitHubSignInNeeded = "Nothing was posted: GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then send again."
    static let issueSignInNeeded = "GitHub authorization is needed. Ask the user to Sign In with GitHub in Settings ▸ Git, then try again."

    func createRepository(_ approval: RepositoryCreateApproval) async throws -> RepositoryCreateToolResponse {
        let r = try await gitHub(Self.repositorySignInNeeded) {
            try await service.gitRepositoryCreate(GitRepositoryCreateRequest(name: approval.name, visibility: approval.visibility, owner: approval.owner, description: approval.description))
        }
        return RepositoryCreateToolResponse(
            fullName: r.fullName, cloneURL: r.cloneURL, url: r.url,
            next: "It is empty. To publish the project there, git_push with url \(r.cloneURL): it adds the remote as origin (or as the remote you name, when the user wants another), and asks the user in Strict mode as every push does.",
        )
    }

    func forkRepository(_ approval: RepositoryForkApproval) async throws -> RepositoryForkToolResponse {
        let r = try await gitHub(Self.forkSignInNeeded) {
            try await service.gitRepositoryFork(GitRepositoryForkRequest(
                repository: approval.repository,
                organization: approval.organization,
                name: approval.name,
                defaultBranchOnly: approval.defaultBranchOnly,
            ))
        }
        return RepositoryForkToolResponse(
            fullName: r.fullName, url: r.url, cloneURL: r.cloneURL, defaultBranch: r.defaultBranch, isPrivate: r.isPrivate,
            note: "GitHub creates forks asynchronously, so cloning immediately may need a brief retry. Give the user the fork's link.",
        )
    }

    func createIssue(repository: String, title: String, body: String) async throws -> GitHubIssueResponse {
        let r = try await mapError({ error in
            if error.reason == .authenticationRequired {
                return ToolFailure(message: Self.issueSignInNeededToPost)
            }
            let words = error.message.hasSuffix(".") ? error.message : error.message + "."
            return ToolFailure(message: "Nothing was posted on \(repository): \(words) Tell the user what blocks it; never post it to another repository, or through a browser or the screen, instead.")
        }) { try await service.gitIssueCreate(repository: repository, title: title, body: body) }
        return GitHubIssueResponse(repository: r.repository, issue: r.number, url: r.url)
    }

    func commentIssue(_ approval: IssueCommentApproval) async throws -> GitHubIssueCommentResponse {
        let r = try await mapError({ error in
            if error.reason == .authenticationRequired {
                return ToolFailure(message: Self.issueSignInNeededToPost)
            }
            let words = error.message.hasSuffix(".") ? error.message : error.message + "."
            return ToolFailure(message: "Nothing was posted on \(approval.repository) #\(approval.issueNumber): \(words) Tell the user what blocks it; never post it elsewhere, or through a browser or the screen, instead.")
        }) { try await service.gitIssueComment(GitIssueCommentRequest(repository: approval.repository, issueNumber: approval.issueNumber, body: approval.body)) }
        return GitHubIssueCommentResponse(id: r.id, url: r.url, repository: r.repository, issueNumber: r.issueNumber)
    }

    func listWorkflows(repository: String) async throws -> WorkflowListToolResponse {
        let r = try await gitHub(Self.issueSignInNeeded) {
            try await service.gitWorkflowList(repository: repository)
        }
        return WorkflowListToolResponse(repository: r.repository, workflows: r.workflows)
    }

    func runWorkflow(_ approval: WorkflowDispatchApproval) async throws -> WorkflowRunToolResponse {
        let r = try await gitHub(Self.workflowDispatchSignInNeeded) {
            try await service.gitWorkflowRun(GitWorkflowRunRequest(
                repository: approval.repository,
                workflow: approval.workflow,
                ref: approval.ref,
                inputs: approval.inputs,
            ))
        }
        return WorkflowRunToolResponse(
            repository: r.repository, workflow: r.workflow, ref: r.ref, dispatched: r.dispatched, actionsURL: r.actionsURL,
            next: "The workflow run starts asynchronously on GitHub Actions; inspect progress with apelin_git_list_workflow_runs or open \(r.actionsURL).",
        )
    }

    func listWorkflowRuns(repository: String, workflow: String?, branch: String?, limit: Int?) async throws -> WorkflowRunListToolResponse {
        let r = try await gitHub(Self.issueSignInNeeded) {
            try await service.gitWorkflowRunList(GitWorkflowRunListRequest(
                repository: repository,
                workflow: workflow,
                branch: branch,
                limit: limit,
            ))
        }
        return WorkflowRunListToolResponse(repository: r.repository, runs: r.runs)
    }

    func sendFeedback(title: String, body: String) async throws -> GitHubIssueResponse {
        let r = try await gitHub(Self.gitHubSignInNeeded) { try await service.feedbackSend(title: title, body: body) }
        return GitHubIssueResponse(repository: FeedbackRules.repository, issue: r.number, url: r.url)
    }

    func readFeedback(number: Int) async throws -> FeedbackReadToolResponse {
        let i = try await gitHub(Self.issueSignInNeeded) { try await service.feedbackRead(number: number) }
        return FeedbackReadToolResponse(repository: FeedbackRules.repository, issue: i.number, url: i.url, title: i.title, state: i.state, author: i.author, openedByUser: i.isAuthor, body: i.body, footer: i.footer)
    }

    func editFeedback(_ edit: FeedbackEditApproval) async throws -> FeedbackEditToolResponse {
        let r = try await gitHub("Nothing was changed: " + Self.issueSignInNeeded) {
            try await service.feedbackEdit(FeedbackEditRequest(number: edit.number, title: edit.title, body: edit.body, expectedTitle: edit.currentTitle, expectedBody: edit.currentBody))
        }
        let changed = [edit.title.map { _ in "title" }, edit.body.map { _ in "body" }].compactMap(\.self)
        return FeedbackEditToolResponse(repository: FeedbackRules.repository, issue: r.number, url: r.url, changed: changed, title: r.title, body: r.body)
    }

    // MARK: Models & Conversations

    func availableModels(providerFilter: String? = nil) async throws -> ModelListToolResponse {
        let parsedFilter: AgentProvider?
        if let providerFilter {
            let trimmed = providerFilter.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = AgentProvider(rawValue: trimmed) else {
                throw ToolArgumentError("Unknown provider '\(trimmed)'. Omit provider to list every enabled model.")
            }
            parsedFilter = parsed
        } else {
            parsedFilter = nil
        }
        let accounts = try await mapError({ ToolFailure(message: "apelin_model_list failed: \($0.message)") }) {
            try await service.agentAccountList().accounts
        }
        let preferences = try? ModelCatalogPreferences.loadState(in: dataFolder)
        let current = await modelChoice.current
        let entries = ModelCatalog.available(accounts: accounts, preferences: preferences).filter {
            parsedFilter == nil || $0.provider == parsedFilter
        }
        let models = entries.map { entry in
            AvailableModel(
                provider: entry.provider.rawValue,
                account: entry.account,
                model: entry.model,
                reasoningEfforts: entry.supportedEfforts.isEmpty ? nil : entry.supportedEfforts.map(\.rawValue),
                serviceTiers: entry.supportedTiers.isEmpty ? nil : entry.supportedTiers.map(\.rawValue),
                isCurrent: entry.provider == current.provider && entry.model == current.model,
            )
        }
        let currentInfo: ConversationModelInfo? = (current.provider != nil || current.model != nil)
            ? ConversationModelInfo(
                provider: current.provider?.rawValue,
                model: current.model,
                reasoningEffort: current.reasoningEffort?.rawValue,
                serviceTier: current.serviceTier?.rawValue,
            )
            : nil
        let note: String? = models.isEmpty
            ? "No enabled models were found\(parsedFilter.map { " for \($0.rawValue)" } ?? ""). Ask the user to sign in and enable models in Settings ▸ Models."
            : nil
        return ModelListToolResponse(current: currentInfo, models: models, note: note)
    }

    func conversationCreate(
        prompt: String, title: String? = nil, target: ProjectIdentity? = nil,
        modelSelection: ModelSelectionRequest = ModelSelectionRequest(),
    ) async throws -> ConversationCreateToolResponse {
        let currentChoice = await modelChoice.current
        let choice: SessionModelChoice.Choice
        if modelSelection.isEmpty {
            choice = currentChoice
        } else {
            let accounts = try await mapError({ ToolFailure(message: "apelin_conversation_create could not read available models: \($0.message)") }) {
                try await service.agentAccountList().accounts
            }
            let preferences = try? ModelCatalogPreferences.loadState(in: dataFolder)
            choice = try ModelCatalog.resolveForCreate(modelSelection, current: currentChoice, accounts: accounts, preferences: preferences)
        }
        let resolved = target ?? project
        let opened = try await conversation("apelin_conversation_create") {
            try await service.agentOpen(AgentOpenRequest(
                projectID: resolved.id, projectName: resolved.name.rawValue, provider: choice.provider, model: choice.model,
                approvalMode: .confirm, reasoningEffort: choice.reasoningEffort, serviceTier: choice.serviceTier, modelLimits: choice.modelLimits, prompt: prompt, title: title,
            ))
        }
        return ConversationCreateToolResponse(
            sessionID: opened.sessionID, taskID: opened.task.taskID.rawValue, project: resolved, isThisProject: target == nil,
            provider: choice.provider?.rawValue, model: choice.model,
            reasoningEffort: choice.reasoningEffort?.rawValue, serviceTier: choice.serviceTier?.rawValue,
        )
    }

    func conversationSend(
        sessionID: String, text: String,
        modelSelection: ModelSelectionRequest = ModelSelectionRequest(),
    ) async throws -> ConversationActionToolResponse {
        let choice: SessionModelChoice.Choice?
        if modelSelection.isEmpty {
            choice = nil
        } else {
            let accounts = try await mapError({ ToolFailure(message: "apelin_conversation_send could not read available models: \($0.message)") }) {
                try await service.agentAccountList().accounts
            }
            let preferences = try? ModelCatalogPreferences.loadState(in: dataFolder)
            choice = try ModelCatalog.resolveForSend(modelSelection, accounts: accounts, preferences: preferences)
        }
        try await conversation("apelin_conversation_send") {
            _ = try await service.send(AgentPromptRequest(
                sessionID: sessionID, text: text,
                provider: choice?.provider, model: choice?.model,
                reasoningEffort: choice?.reasoningEffort, serviceTier: choice?.serviceTier,
                modelLimits: choice?.modelLimits,
            ))
        }
        return ConversationActionToolResponse(
            sessionID: sessionID, done: "sent",
            provider: choice?.provider?.rawValue, model: choice?.model,
            reasoningEffort: choice?.reasoningEffort?.rawValue, serviceTier: choice?.serviceTier?.rawValue,
        )
    }

    func conversationList(target: ProjectIdentity? = nil) async throws -> ConversationListToolResponse {
        let listed = try await conversation("apelin_conversation_list") { try await service.agentList(projectID: target?.id) }
        let conversations = listed.sessions.map { s in
            ConversationSummary(
                sessionID: s.sessionID, title: s.title, project: s.projectID == project.id ? nil : s.projectName,
                state: s.state.isTerminal ? "ended" : s.state == .waitingForApproval ? "waitingForApproval" : "open",
                openedBy: s.parentSessionID,
                provider: s.provider?.rawValue, model: s.model,
                reasoningEffort: s.reasoningEffort?.rawValue, serviceTier: s.serviceTier?.rawValue,
                updatedAt: s.updatedAt, isThisConversation: s.sessionID == sessionID,
            )
        }
        let note = listed.unreachedProjects.map { count in
            "The conversations of \(count == 1 ? "1 more project" : "\(count) more projects") are not listed: name one with project to list its conversations; the user is asked each time in Strict mode. apelin_project_list names every project."
        }
        return ConversationListToolResponse(conversations: conversations, note: note)
    }

    func conversationRead(sessionID: String, afterSeq: UInt64? = nil, waitSeconds: Int = 0, target: ProjectIdentity? = nil) async throws -> ConversationReadToolResponse {
        let sessions = try await conversation("apelin_conversation_read") { try await service.agentList(projectID: target?.id).sessions }
        guard let summary = sessions.first(where: { $0.sessionID == sessionID }) else {
            let scope = target.map { "the project \($0.name.rawValue)" } ?? "this project"
            throw ToolFailure(message: "apelin_conversation_read failed: \(scope) has no conversation \(sessionID). apelin_conversation_list names them; pass project for another project's.")
        }
        func attach(after seq: EventSeq, wait: Int) async throws -> TaskEventBatch {
            try await conversation("apelin_conversation_read") { try await service.agentAttach(AgentAttachRequest(taskID: summary.task.taskID, afterSeq: seq, waitMilliseconds: wait)) }
        }
        var reader = ConversationReader(
            afterSeq: afterSeq ?? 0, byteLimit: Self.maximumConversationBytes,
            provider: summary.provider?.rawValue, model: summary.model,
            reasoningEffort: summary.reasoningEffort?.rawValue, serviceTier: summary.serviceTier?.rawValue,
        ), cursor = EventSeq.start
        while true {
            let batch = try await attach(after: cursor, wait: 0)
            reader.take(batch)
            guard batch.lastSeq > cursor, !batch.events.isEmpty, !batch.finished else { break }
            cursor = batch.lastSeq
        }
        let deadline = Date().addingTimeInterval(Double(min(Self.maximumConversationWaitSeconds, max(0, waitSeconds))))
        var timedOut = false
        while !reader.isSettled {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { timedOut = waitSeconds > 0; break }
            try await reader.take(attach(after: reader.lastSeq, wait: min(Self.conversationPollMilliseconds, max(1, Int(remaining * 1000)))))
        }
        return reader.response(sessionID: summary.sessionID, title: summary.title, timedOut: timedOut)
    }

    func conversationStop(sessionID: String, close: Bool = false) async throws -> ConversationActionToolResponse {
        try await conversation("apelin_conversation_stop") { try await service.agentAbort(sessionID: sessionID) }
        guard close else { return ConversationActionToolResponse(sessionID: sessionID, done: "stopped") }
        try await conversation("apelin_conversation_stop") { try await service.agentClose(sessionID: sessionID) }
        return ConversationActionToolResponse(sessionID: sessionID, done: "closed")
    }

    // MARK: Files

    func extractArchive(path: String, destination: String) async throws -> ArchiveExtractResult {
        let failed = "Nothing was unpacked: "
        let handle = try await mapError({ ToolFailure(message: failed + $0.message) }) {
            try await service.archiveExtract(ArchiveExtractRequest(projectID: project.id, path: path, destination: destination))
        }
        let (end, json, _) = try await readTaskResult(handle)
        guard end.state == .succeeded, let result = try json?.decode(ArchiveExtractResult.self) else {
            throw ToolFailure(message: failed + (end.message ?? "the work was \(end.state.rawValue)."))
        }
        return result
    }

    // MARK: Toolchains, SDKs & environment

    func toolchains() async throws -> ToolchainListToolResponse {
        let status = try await environment("apelin_toolchain_list") { try await service.toolchainStatus() }, bound = Self.binding(projectURL: projectURL)
        var available: [AvailableToolchain] = [], problem: String?
        do { available = try await service.toolchainCatalog().products.map { Self.available($0, installed: status.toolchains) } }
        catch let error as ApelinError { problem = error.message.isEmpty ? error.code.rawValue : error.message }
        return ToolchainListToolResponse(
            installed: status.toolchains.map { Self.installed($0, defaultID: status.defaultID, boundID: bound?.toolchainID) },
            available: available, catalogProblem: problem, runningTasks: status.activeTasks.count, project: bound,
        )
    }

    func sdks() async throws -> SDKListToolResponse {
        let list = try await environment("apelin_sdk_list") { try await service.sdkList(includeSources: true, readSources: true) }
        let toolchains = await (try? service.toolchainStatus().toolchains) ?? []
        let bound = Self.binding(projectURL: projectURL), registered = Set(list.sdks.map(\.version))
        func readers(_ version: String) -> [String] {
            toolchains.filter { SDKVersionLimit.allows(sdkVersion: version, newestSDK: $0.newestSDK) }.map(\.id)
        }
        var available: [AvailableSDK] = [], problems: [String] = []
        for source in list.sources ?? [] where source.enabled {
            if let problem = source.problem {
                problems.append("\(source.name): \(problem)")
            }
            for branch in source.branches ?? [] {
                guard let version = Self.version(ofBranch: branch, prefix: source.branchPrefix), !registered.contains(version) else { continue }
                available.append(AvailableSDK(version: version, branch: branch, source: source.name, sourceURL: source.url, readBy: readers(version)))
            }
        }
        available.sort { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
        return SDKListToolResponse(installed: list.sdks.map { Self.installed($0, readBy: readers($0.version), boundID: bound?.sdkID) }, available: available, sourceProblems: problems, project: bound)
    }

    func toolchainSetup(productID: String, components: [String]) async throws -> ToolchainTaskToolResponse {
        let handle = try await environment("apelin_toolchain_setup") {
            try await service.toolchainSetup(ToolchainSetupRequest(source: .appleCatalog(productID: productID), components: components.compactMap(ToolchainComponentKind.init(rawValue:))))
        }
        return try await toolchainTask(handle, operation: "apelin_toolchain_setup")
    }

    func toolchainSelfTest(toolchainID: String) async throws -> ToolchainTaskToolResponse {
        try await toolchainTask(environment("apelin_toolchain_self_test") { try await service.toolchainSelfTest(id: toolchainID) }, operation: "apelin_toolchain_self_test")
    }

    func sdkImport(url: String, branch: String) async throws -> SDKImportToolResponse {
        let handle = try await environment("apelin_sdk_import") { try await service.sdkImport(.repository(url: url, branch: branch)) }
        let (end, record, stages, warnings) = try await readEnvironmentTask(handle, resultKey: "sdk", as: SDKRecord.self)
        return SDKImportToolResponse(succeeded: end.state == .succeeded, sdk: record.map { Self.installed($0, readBy: [], boundID: nil) }, stages: stages, warnings: warnings, message: Self.environmentEndMessage(end, operation: "apelin_sdk_import"))
    }

    func checkEnvironment(toolchainID: String?, sdkID: String?) async throws -> EnvironmentCheckToolResponse {
        let check = try await environment("apelin_project_set_environment") { try await service.projectCheck(projectID: project.id, environment: ProjectEnvironmentChoice(toolchainID: toolchainID, sdkID: sdkID)) }
        guard let binding = check.environment else { throw ToolFailure(message: Self.unreadEnvironmentFailure(check.diagnostics)) }
        return EnvironmentCheckToolResponse(
            toolchain: binding.toolchain, sdk: binding.sdk,
            diagnostics: check.diagnostics.filter { $0.code.hasPrefix("environment.") }.map { EnvironmentDiagnostic(code: $0.code, severity: $0.severity.rawValue, message: $0.message) },
        )
    }

    // MARK: Package publish & release

    func packagePublication(buildIDs: [String]) async throws -> PackagePublication {
        await PackagePublication(repository: linkedRepository(), signedIn: isSignedInToGitHub(), builds: buildIDs.map(packageRecord))
    }

    func publishPackages(_ publication: PackagePublishApproval) async throws -> PackagePublishToolResponse {
        let handle = try await mapError({ Self.distributionFailure(message: $0.message, reason: $0.reason?.rawValue, signInNeeded: PackagePublish.signInNeeded, prefix: "Nothing was published: ") }) {
            try await service.distributionPublish(files: publication.packages.map(\.file), digests: publication.packages.map(\.digest), repository: publication.repository)
        }
        let (end, result, reason) = try await readTaskResult(handle)
        switch end.state {
        case .succeeded: return Self.published(result, publication: publication)
        case .cancelled, .interrupted:
            throw ToolFailure(message: "Publishing stopped before it finished. Publish the same builds again: a package already there with the same bytes is left as it is.")
        default: throw Self.distributionFailure(message: GitFailure.split(end.message).1, reason: reason, signInNeeded: PackagePublish.signInNeeded, prefix: "Nothing was published: ")
        }
    }

    func packageReleaseFacts(buildIDs: [String]) async throws -> PackageReleaseFacts {
        let status = try? await service.gitStatus(projectID: project.id)
        let remotes = await (try? service.gitRemoteList(projectID: project.id))?.remotes ?? []
        var github: [String] = []
        for remote in remotes.sorted(by: { $0.name == "origin" && $1.name != "origin" }) {
            guard let url = remote.url, let fullName = GitHubName.fullName(remoteURL: url), !github.contains(where: { $0.lowercased() == fullName.lowercased() }) else { continue }
            github.append(fullName)
        }
        return await PackageReleaseFacts(commit: status?.head, branch: status?.branch, githubRemotes: github, signedIn: isSignedInToGitHub(), builds: buildIDs.map(packageRecord))
    }

    func releasePackages(_ release: PackageReleaseApproval) async throws -> PackageReleaseToolResponse {
        let handle = try await mapError({ Self.distributionFailure(message: $0.message, reason: $0.reason?.rawValue, signInNeeded: PackageRelease.signInNeeded, prefix: "Nothing was released: ") }) {
            try await service.distributionRelease(DistributionReleaseRequest(
                projectID: release.projectID, repository: release.repository, files: release.packages.map(\.file),
                digests: release.packages.map(\.digest), tag: release.tag, commit: release.commit, notes: release.notes,
            ))
        }
        let (end, result, reason) = try await readTaskResult(handle)
        switch end.state {
        case .succeeded:
            guard let done = try? result?.decode(DistributionReleaseResult.self) else {
                throw ToolFailure(message: "The release finished, but what it did could not be read. Check \(release.repository)'s releases on GitHub.")
            }
            return Self.released(done)
        case .cancelled, .interrupted:
            throw ToolFailure(message: "Releasing stopped before it finished. Release the same builds again: a file the release holds already with the same bytes is left as it is, and a draft left behind is filled in and published.")
        default: throw Self.distributionFailure(message: GitFailure.split(end.message).1, reason: reason, signInNeeded: PackageRelease.signInNeeded, prefix: "The release did not finish: ")
        }
    }

    // MARK: Shared domain helpers

    private func mapError<T>(_ transform: (ApelinError) -> Error, _ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch let error as ApelinError { throw transform(error) }
    }

    private func git<T>(_ operation: String, host: String? = nil, forced: Bool = false, _ body: () async throws -> T) async throws -> T {
        try await mapError({ GitFailure.describe(operation, code: $0.code, message: $0.message, reason: $0.reason?.rawValue, host: host, forced: forced) }, body)
    }

    private func gitHub<T>(_ authMessage: String, _ body: () async throws -> T) async throws -> T {
        try await mapError({ $0.reason == .authenticationRequired ? (ToolFailure(message: authMessage) as any Error) : $0 }, body)
    }

    private func environment<T>(_ operation: String, _ body: () async throws -> T) async throws -> T {
        try await mapError({ ToolFailure(message: "\(operation) failed: \($0.message.isEmpty ? $0.code.rawValue : $0.message)") }, body)
    }

    private func conversation<T>(_ operation: String, _ body: () async throws -> T) async throws -> T {
        try await mapError({ error in
            var text = "\(operation) failed: \(error.message.isEmpty ? error.code.rawValue : error.message)"
            if !text.hasSuffix(".") {
                text += "."
            }
            switch (operation, error.code) {
            case ("apelin_conversation_create", .conflict): text += " Wait for one to finish, or end one you opened with apelin_conversation_stop and close: true."
            case ("apelin_conversation_send", .notFound): text += " That conversation is not running any more; the user can reopen it from the sidebar."
            case (_, .denied) where error.message.hasPrefix("approval required"): text += " If it is in another project, name that project with project; the user is asked each time."
            default: break
            }
            return ToolFailure(message: text)
        }, body)
    }

    private func isSignedInToGitHub() async -> Bool? {
        await (try? service.gitSettings()).map { $0.credentials.contains { $0.host == "github.com" } }
    }

    private func gitTask(_ operation: String, host: String? = nil, forced: Bool = false, _ start: () async throws -> TaskHandle) async throws -> GitTaskToolResponse {
        try await Self.gitResult(gitTaskResult(operation, host: host, forced: forced, start))
    }

    private func gitTaskResult(_ operation: String, host: String? = nil, forced: Bool = false, _ start: () async throws -> TaskHandle) async throws -> ApelinCore.JSONValue? {
        let handle = try await git(operation, host: host, forced: forced, start)
        let (end, result, reason) = try await readTaskResult(handle)
        switch end.state {
        case .succeeded: return result
        case .cancelled: throw ToolFailure(message: "\(operation) was cancelled.")
        case .interrupted: throw ToolFailure(message: "\(operation) was cut off when the session host stopped; check git_status, then run it again if it is still needed.")
        default:
            let (code, message) = GitFailure.split(end.message)
            throw GitFailure.describe(operation, code: code, message: message, reason: reason, host: host, forced: forced)
        }
    }

    static func gitResult(_ json: ApelinCore.JSONValue?) -> GitTaskToolResponse {
        guard let json else { return GitTaskToolResponse() }
        var updates: [GitRefUpdate]?
        if case let .array(entries)? = json["updated"] {
            updates = entries.compactMap { e in
                guard let ref = e["ref"]?.stringValue, let to = e["to"]?.stringValue else { return nil }
                return GitRefUpdate(ref: ref, from: e["from"]?.stringValue, to: to)
            }
        }
        let upToDate: Bool? = if case let .bool(flag)? = json["upToDate"] {
            flag
        } else {
            nil
        }
        let forced: Bool? = if case let .bool(flag)? = json["forced"] {
            flag
        } else {
            nil
        }
        return GitTaskToolResponse(
            remote: json["remote"]?.stringValue, branch: json["branch"]?.stringValue, commit: json["commit"]?.stringValue,
            from: json["from"]?.stringValue, to: json["to"]?.stringValue, upToDate: upToDate, updated: updates,
            comparison: try? json["comparison"]?.decode(GitBranchComparison.self), forced: forced,
            projectFile: json["projectFile"]?.stringValue.flatMap(GitProjectFile.init(rawValue:)).flatMap(projectFileNote),
        )
    }

    static func projectFileNote(_ file: GitProjectFile) -> String? {
        switch file {
        case .repository: "apelin-project.json is now the repository's, as it is: the project is what it describes, with its projectID. A build of that description asks the user first in Strict mode."
        case .repositoryWithProjectID: "apelin-project.json is now the repository's, with this project's own projectID in place of the one it carried, so git_status shows it changed: commit it with your next change. The project is what it describes; a build of that description asks the user first in Strict mode."
        case .project: nil
        }
    }

    static func bounded(_ text: String, bytes: Int) -> (String, Bool) {
        let utf8 = text.utf8
        guard utf8.count > bytes else { return (text, false) }
        var cut = utf8.index(utf8.startIndex, offsetBy: bytes)
        while cut > utf8.startIndex, String.Index(cut, within: text) == nil {
            cut = utf8.index(before: cut)
        }
        let head = text[..<cut], lines = head.lastIndex(of: "\n").map { head[...$0] } ?? head
        return (String(lines) + "\n… (diff cut at \(bytes / 1024) KiB; pass a path to see one file)\n", true)
    }

    private func readEnvironmentTask<R: Decodable>(_ handle: TaskHandle, resultKey: String, as _: R.Type) async throws -> (end: TaskEnd, record: R?, stages: [String], warnings: [String]) {
        var stages: [String] = [], warnings: [String] = [], record: R?
        let end = try await read(handle) { event in
            if event.kind == "stage", let stage = event.payload?["stage"]?.stringValue, stages.last != stage {
                stages.append(stage)
            } else if event.kind == "warning", let msg = event.payload?["message"]?.stringValue, warnings.count < 10 {
                warnings.append(msg)
            } else if event.kind == "result", let decoded = try? event.payload?[resultKey]?.decode(R.self) {
                record = decoded
            }
        }
        return (end, record, stages, warnings)
    }

    private func toolchainTask(_ handle: TaskHandle, operation: String) async throws -> ToolchainTaskToolResponse {
        let (end, record, stages, warnings) = try await readEnvironmentTask(handle, resultKey: "toolchain", as: ToolchainRecord.self)
        let failed = (record?.selfTests ?? []).filter { !$0.passed }.map {
            let f = "The \($0.language) self-test failed on \($0.architecture)."
            return $0.detail.isEmpty ? f : f + "\n" + String($0.detail.prefix(400))
        }
        return ToolchainTaskToolResponse(succeeded: end.state == .succeeded, toolchain: record.map { Self.installed($0, defaultID: nil, boundID: nil) }, stages: stages, failedTests: failed, warnings: warnings, message: Self.environmentEndMessage(end, operation: operation))
    }

    private static func environmentEndMessage(_ end: TaskEnd, operation: String) -> String? {
        switch end.state {
        case .succeeded: nil
        case .interrupted: "\(operation) was cut off when the session host stopped. A toolchain setup keeps its progress: \(operation) for the same release goes on from it. \(end.message ?? "")"
        case .cancelled: "\(operation) was cancelled. \(end.message ?? "")"
        case .queued, .running, .waitingForApproval: "Stopped following \(operation); the task goes on in the session host, and apelin_toolchain_list counts it among running tasks until it ends."
        case .failed: end.message ?? "\(operation) failed"
        }
    }

    private static func unreadEnvironmentFailure(_ diagnostics: [ProjectDiagnostic]) -> String {
        let errors = diagnostics.filter { $0.severity == .error }, createdMembers: Set = ["missing template", "missing environment"]
        var message = "apelin_project_set_environment failed: the project file did not read (\(errors.map(fieldAndMessage).joined(separator: "; ")))."
        if errors.contains(where: { $0.code == schemaErrorCode && $0.field == "/" && createdMembers.contains($0.message) }) {
            message += " This apelin-project.json lacks the template and environment only apelin_project_create writes, so it is not an Apelin build description and no toolchain or SDK can be bound to it. An imported or empty workspace keeps \"kind\": \"workspace\" and builds with a script of its own (the apelin-external-build skill); shell_run already has the device's toolchain and SDK."
        } else if errors.contains(where: { $0.code == schemaErrorCode }) {
            message += " " + schemaPointer
        }
        return message
    }

    static func installed(_ record: ToolchainRecord, defaultID: String?, boundID: String?) -> InstalledToolchain {
        let tests = record.selfTests.map { "\($0.count { $0.passed }) of \($0.count) passed" + (record.selfTestSDK.map { " against iPhoneOS \($0)" } ?? "") }
        return InstalledToolchain(
            id: record.id, version: record.version, components: record.components.filter { $0.selfCheckPassed == true }.map(\.kind.rawValue),
            newestSDK: record.newestSDK, selfTests: tests, isDefault: record.id == defaultID,
            problem: record.components.compactMap(\.problem).first ?? record.compatibility?.unavailableReason,
            outdated: record.predatesCurrentRetarget ? InstalledToolchain.earlierRetargetNote : nil, boundByThisProject: record.id == boundID,
        )
    }

    static func installed(_ record: SDKRecord, readBy: [String], boundID: String?) -> InstalledSDK {
        InstalledSDK(id: record.id, version: record.version, targets: record.targets, swiftCompilerVersion: record.swiftCompilerVersion, readBy: readBy, boundByThisProject: record.id == boundID)
    }

    static func available(_ p: ToolchainCatalogProduct, installed: [ToolchainRecord]) -> AvailableToolchain {
        let swift = p.supportsSwift == true ? p.swiftRequirements.map { "Swift \($0.version)" } ?? "Swift" : nil
        return AvailableToolchain(
            productID: p.productID, version: p.version, sizeBytes: p.size, newestSDK: p.newestSDK,
            recommendedSDK: p.compatibility?.recommendedSDK, minimumIOS: p.compatibility?.minimumHost,
            cpuFeatures: p.compatibility?.cpuFeatures ?? [], swift: swift,
            swiftUnavailable: swift == nil ? p.swiftUnavailableReason ?? p.swiftRequirements?.unavailableReason : nil,
            unavailable: p.unsupportedReason,
            installedAs: installed.filter { $0.origin?.split(separator: " ").first.map(String.init) == p.productID }.map(\.id),
        )
    }

    static func binding(projectURL: URL) -> ProjectEnvironmentSummary? {
        boundedJSON(projectURL.appendingPathComponent("apelin-project.json")).map {
            ProjectEnvironmentSummary(toolchainID: $0.value(at: "environment.toolchain.id")?.stringValue, sdkID: $0.value(at: "environment.sdk.id")?.stringValue)
        }
    }

    static func version(ofBranch branch: String, prefix: String) -> String? {
        guard branch.hasPrefix(prefix) else { return nil }
        let name = branch.dropFirst(prefix.count)
        guard name.lowercased().hasPrefix("iphoneos") else { return nil }
        let version = String(name.dropFirst("iphoneos".count)), parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        return version
    }

    private func linkedRepository() -> PackagePublication.Repository? {
        guard let link = Self.boundedJSON(dataFolder.appendingPathComponent("Settings/distribution.json")),
              let fullName = link["fullName"]?.stringValue, !fullName.isEmpty,
              let projectID = link["projectID"]?.stringValue, !projectID.isEmpty,
              (try? resolveProject(projectID))?.id == projectID else { return nil }
        return PackagePublication.Repository(fullName: fullName, sourceURL: link["sourceURL"]?.stringValue)
    }

    func packageRecord(_ buildID: String) -> PackageBuildRecord? {
        guard let record = Self.artifactRecord(buildID, in: dataFolder),
              let projectID = record["projectID"]?.stringValue, let configuration = record["configuration"]?.stringValue,
              let bootstrap = record["bootstrap"]?.stringValue, let packageID = record["packageID"]?.stringValue,
              let version = record["packageVersion"]?.stringValue, let architecture = record["architecture"]?.stringValue,
              let recorded = record["path"]?.stringValue, recorded.hasPrefix("/"), let digest = record["digest"]?.stringValue else { return nil }
        // Rebase a build from before roothide renamed its root (issue #34).
        let file = BootstrapRootPath.rebased(recorded, onto: dataFolder.path)
        var metadata = stat()
        let present = lstat(file, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
        return PackageBuildRecord(buildID: record["buildID"]?.stringValue ?? buildID, projectID: projectID, configuration: configuration, bootstrap: bootstrap, packageID: packageID, version: version, architecture: architecture, file: file, digest: digest, present: present)
    }

    private static func distributionFailure(message: String, reason: String?, signInNeeded: String, prefix: String) -> ToolFailure {
        if reason == ApelinError.Reason.authenticationRequired.rawValue {
            return ToolFailure(message: signInNeeded)
        }
        return ToolFailure(message: prefix + (message.isEmpty ? "no reason was given." : message))
    }

    static func published(_ result: ApelinCore.JSONValue?, publication: PackagePublishApproval) -> PackagePublishToolResponse {
        func names(_ key: String) -> [String] {
            if case let .array(items)? = result?[key] {
                items.compactMap(\.stringValue)
            } else {
                []
            }
        }
        let published = names("published"), repository = result?["repository"]?.stringValue ?? publication.repository, source = result?["sourceURL"]?.stringValue ?? publication.sourceURL
        let next = published.isEmpty
            ? "Every package was in \(repository) already, with the same bytes; nothing new was published."
            : "Package managers see \(published.count == 1 ? "it" : "them") once the repository's workflow on GitHub has indexed debs/, usually within a few minutes\(source.map { "; the source to add is \($0)" } ?? "")."
        return PackagePublishToolResponse(repository: repository, sourceURL: source, published: published, alreadyPublished: names("skipped"), commit: result?["commit"]?.stringValue, next: next)
    }

    static func released(_ r: DistributionReleaseResult) -> PackageReleaseToolResponse {
        let next = r.uploaded.isEmpty && r.checksums == "unchanged" && !r.created
            ? "The release \(r.tag) held every package already, with the same bytes; nothing new was uploaded. Give the user its link."
            : "The release \(r.tag) is published on GitHub; give the user its link. A source that indexes the repository's newest stable release takes it the next time it runs."
        return PackageReleaseToolResponse(repository: r.repository, tag: r.tag, commit: r.commit, url: r.url, uploaded: r.uploaded, alreadyThere: r.skipped, checksums: r.checksums, created: r.created, warnings: r.warnings, next: next)
    }
}

// MARK: - GitFailure

enum GitFailure {
    static func split(_ text: String?) -> (ApelinError.Code?, String) {
        guard let text, !text.isEmpty else { return (nil, "") }
        if let colon = text.firstIndex(of: ":"), let code = ApelinError.Code(rawValue: String(text[..<colon])) {
            return (code, text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return ApelinError.Code(rawValue: text).map { ($0, "") } ?? (nil, text)
    }

    static func describe(_ operation: String, code: ApelinError.Code?, message: String, reason: String?, host: String?, forced: Bool = false) -> ToolFailure {
        let detail = message.isEmpty ? (code?.rawValue ?? "no reason given") : message
        var text = "\(forced ? "forced " : "")\(operation) failed: \(detail)"
        if !text.hasSuffix(".") {
            text += "."
        }
        if let suffix = (forced ? forcedHint(code: code, reason: reason) : nil) ?? hint(operation, code: code, message: message, reason: reason, host: host) {
            text += " " + suffix
        }
        return ToolFailure(message: text)
    }

    static func isAuthentication(_ message: String, reason: String?) -> Bool {
        let words = (message + " " + (reason ?? "")).lowercased()
        // Avoid matching bare "auth": a missing commit author is not a credential failure.
        return ["authenticat", "authoriz", "credential", "forbidden", "token", "password"].contains { words.contains($0) }
            || words.range(of: #"\b40[13]\b"#, options: .regularExpression) != nil
    }

    private static func hint(_ operation: String, code: ApelinError.Code?, message: String, reason: String?, host: String?) -> String? {
        switch reason {
        case ApelinError.Reason.notARepository.rawValue: return "This project has no repository yet: make one with git_init, then commit with git_commit and all: true."
        case ApelinError.Reason.noSuchRemote.rawValue:
            return operation == "git push"
                ? "The project has no such remote yet: ask the user whether to create a GitHub repository for it with apelin_git_create_repository, and with which owner, name and visibility, or for the HTTPS address of an empty repository they made (no README, licence or .gitignore); then git_push with url."
                : "The project has no remote of that name: git_remote_list lists the ones it has, and git_remote_set adds one at the address the user gave you."
        case ApelinError.Reason.headChanged.rawValue: return "The branch moved after the user saw what would be squashed, so nothing was squashed. Tell the user; to squash it still, call git_squash again, which reads the commits again and asks again."
        case ApelinError.Reason.remoteURLDiffers.rawValue: return nil
        default: break
        }
        if isAuthentication(message, reason: reason) {
            return host == "github.com"
                ? "The remote wants a credential Apelin does not have for github.com, or refused the saved one: ask the user to sign in with Sign In with GitHub in Settings ▸ Git, then try again."
                : "The remote wants a credential Apelin does not have, or refused the saved one: ask the user for a token \(host.map { "for \($0) " } ?? "")to save with apelin_git_save_credential, then try again."
        }
        if operation == "git commit", message.lowercased().contains("author") {
            return "Ask the user to set the commit author in Settings ▸ Git."
        }
        guard code == .conflict else { return nil }
        return switch operation {
        case "git pull": "Pull only fast-forwards: the branch has diverged from its upstream, or a local change is in the way. Tell the user; do not force it."
        case "git push": "The remote has commits this branch does not. Fetch and pull first (pull only fast-forwards), then merge or rebase as the user agrees. A refused push is never a reason to force it: force_with_lease is only for a forced push the user explicitly asked for."
        case "git reset to remote": "Nothing was changed. Call git_reset_to_remote again, so the user sees what it would discard now and decides again."
        case "git clone": "The workspace already has a repository, or files with the same names as the repository's. Tell the user; do not delete their files to make room."
        default: nil
        }
    }

    private static func forcedHint(code: ApelinError.Code?, reason: String?) -> String? {
        switch reason {
        case ApelinError.Reason.remoteChanged.rawValue: "The remote's branch changed after the user approved overwriting it, so nothing was pushed. Tell the user what it is at now; to overwrite it still, call git_push with force_with_lease again, which fetches and asks them again with what would be lost now."
        case ApelinError.Reason.localChanged.rawValue: "This branch moved after the user approved the forced push, so nothing was pushed. Tell the user; to push it still, call git_push with force_with_lease again, which asks them again with the commit sent now."
        default: code == .conflict ? "The remote refused the forced push in its own words above, and nothing was pushed: a protected branch, for one, is the user's to change on the remote. Tell the user what blocks it; never try to get around it." : nil
        }
    }
}

// MARK: - ConversationReader

struct ConversationReader {
    let afterSeq: UInt64; let byteLimit: Int
    private(set) var lastSeq = EventSeq.start, truncated = false
    private var provider, model, reasoningEffort, serviceTier: String?
    private var taskState = TaskState.running, finishedAfter = false, askedAfter = false, turnEnded: Bool?
    private var pending: [ConversationApproval] = [], messages: [ConversationMessage] = [], bytes = 0, resumeSeq: UInt64?

    init(
        afterSeq: UInt64, byteLimit: Int,
        provider: String? = nil, model: String? = nil, reasoningEffort: String? = nil, serviceTier: String? = nil,
    ) {
        self.afterSeq = afterSeq; self.byteLimit = byteLimit
        self.provider = provider; self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
    }

    mutating func take(_ batch: TaskEventBatch) {
        for event in batch.events where event.seq > lastSeq {
            take(event); lastSeq = event.seq
        }
        taskState = batch.state
    }

    private mutating func take(_ event: TaskEvent) {
        let seq = event.seq.rawValue, payload = event.payload
        switch event.kind {
        case "prompt", "steer", "messageStarted": turnEnded = false
        case "finished": turnEnded = true; if seq > afterSeq {
                finishedAfter = true
            }
        case "approvalRequested":
            if let id = payload?["approvalID"]?.stringValue {
                let rawTool = payload?["tool"]?.stringValue ?? ""
                pending.append(ConversationApproval(approvalID: id, tool: AgentToolName.canonical(rawTool)?.rawValue ?? rawTool, reason: payload?["reason"]?.stringValue ?? ""))
                if seq > afterSeq {
                    askedAfter = true
                }
            }
        case "approvalResolved":
            let id = payload?["approvalID"]?.stringValue
            pending.removeAll { $0.approvalID == id }
        case "message", "error":
            let text = (event.kind == "message" ? payload?["text"] : payload?["message"])?.stringValue ?? ""
            guard seq > afterSeq, !text.isEmpty, !truncated else { break }
            add(ConversationMessage(seq: seq, role: event.kind == "message" ? "assistant" : "error", text: text))
        case "model":
            if let value = payload?["provider"]?.stringValue {
                provider = value
            }
            if let value = payload?["model"]?.stringValue, !value.isEmpty {
                model = value
            }
            reasoningEffort = payload?["reasoningEffort"]?.stringValue
            serviceTier = payload?["serviceTier"]?.stringValue
        case TaskEvent.stateKind:
            if let name = payload?["state"]?.stringValue, let state = TaskState(rawValue: name) {
                taskState = state
            }
        default: break
        }
    }

    private mutating func add(_ message: ConversationMessage) {
        let size = message.text.utf8.count
        if bytes + size <= byteLimit {
            messages.append(message); bytes += size; return
        }
        truncated = true
        if messages.isEmpty {
            var cut = message
            cut.text = String(decoding: Data(message.text.utf8).prefix(byteLimit), as: UTF8.self) + "\n… (cut at \(byteLimit / 1024) KiB)"
            messages.append(cut); resumeSeq = message.seq
        } else {
            resumeSeq = messages.last?.seq
        }
    }

    var state: ConversationState {
        if taskState.isTerminal {
            return .ended
        }
        if !pending.isEmpty || taskState == .waitingForApproval {
            return .waitingForApproval
        }
        return turnEnded == true ? .idle : .running
    }

    var isSettled: Bool {
        switch state {
        case .ended: true
        case .waitingForApproval: askedAfter || truncated
        case .idle: finishedAfter || truncated
        case .running: truncated
        }
    }

    func response(sessionID: String, title: String?, timedOut: Bool) -> ConversationReadToolResponse {
        ConversationReadToolResponse(
            sessionID: sessionID, title: title, state: state,
            provider: provider, model: model, reasoningEffort: reasoningEffort, serviceTier: serviceTier,
            messages: messages, pendingApprovals: state == .ended ? [] : pending,
            lastSeq: resumeSeq ?? max(lastSeq.rawValue, afterSeq), truncated: truncated, timedOut: timedOut,
        )
    }
}
