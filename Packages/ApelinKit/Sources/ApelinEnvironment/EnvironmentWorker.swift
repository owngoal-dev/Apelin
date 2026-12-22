import ApelinCore
import ApelinProtocol
import Foundation

/// Request router and task runner for `apelin-environment`.
public final class EnvironmentWorker: @unchecked Sendable {
    public typealias Emit = @Sendable (TaskID, String, JSONValue?) -> Void

    public let layout: EnvironmentLayout
    let sdk: SDKManager
    /// Mutable so tests can point these at local remotes / test GitHub before requests arrive.
    var git: GitService
    var distribution: DistributionService
    var github: GitHubService
    let toolchains: ToolchainService
    let transfers: TransferService
    let archives: ProjectArchives
    let installer: any PackageInstaller
    private let emit: Emit
    private let running = Locked<[TaskID: (flag: CancellationFlag, task: Task<Void, Never>?)]>([:])

    public init(
        layout: EnvironmentLayout, backend: any ToolchainBackend, installer: any PackageInstaller,
        credentials: any GitCredentialStore = MemoryGitCredentialStore(), emit: @escaping Emit,
    ) {
        self.layout = layout
        self.installer = installer
        self.emit = emit
        sdk = SDKManager(layout: layout)
        git = GitService(layout: layout, credentials: credentials)
        distribution = DistributionService(layout: layout, git: git, credentials: credentials)
        github = GitHubService(layout: layout, credentials: credentials)
        toolchains = ToolchainService(layout: layout, backend: backend)
        transfers = TransferService(layout: layout, toolchains: toolchains, sdk: sdk)
        archives = ProjectArchives(layout: layout)
        // Fresh worker: sweep orphaned staging, interrupted imports/clones, and partial exports.
        sdk.store.sweepOrphans()
        try? FileManager.default.removeItem(at: layout.staging)
        try? FileManager.default.removeItem(at: layout.artifacts)
        git.sweepInterruptedClones()
        TransferService.sweepPartialExports(layout)
    }

    public convenience init(context: WorkerContext) {
        self.init(
            layout: EnvironmentLayout(assignment: context.assignment),
            backend: RetargetToolchainBackend(),
            installer: HostPackageInstaller(host: context.host),
            credentials: KeychainGitCredentialStore(),
            emit: { taskID, kind, payload in context.emit(taskID, kind, payload) },
        )
    }

    public func handle(_ request: ChannelRequest) async -> (WireReply, [OwnedDescriptor]) {
        switch request.request.operation {
        case .sdkList:
            await WorkerMain.serve(SDKListRequest.self, request) { [self] typed in
                var response = sdk.list(typed); response.activeTasks = activeTasks; return response
            }
        case .sdkRemove: await WorkerMain.serve(SDKRemoveRequest.self, request) { [self] in try sdk.remove($0) }
        case .sdkImport:
            await startTask(SDKImportRequest.self, request) { [self] typed, _ in
                let prepared = try sdk.prepare(typed, descriptors: request.descriptors)
                return { try await .object(["sdk": JSONValue(encoding: self.sdk.run(prepared, staging: $1, hasSwiftToolchain: self.toolchains.hasSwift, reporter: $0))]) }
            }
        case .toolchainStatus: await WorkerMain.serve(ToolchainStatusRequest.self, request) { [self] _ in toolchains.status(activeTasks: activeTasks) }
        case .toolchainSetDefault: await WorkerMain.serve(ToolchainSetDefaultRequest.self, request) { [self] in try toolchains.setDefault(id: $0.id); return Acknowledged() }
        case .toolchainCatalog: await WorkerMain.serve(ToolchainCatalogRequest.self, request) { [self] _ in try await toolchains.catalog() }
        case .toolchainSetup:
            await startTask(ToolchainSetupRequest.self, request) { [self] typed, taskID in
                let prepared = try toolchains.prepare(typed)
                return { reporter, _ in try await .object(["toolchain": JSONValue(encoding: self.toolchains.setup(prepared, taskID: taskID, installer: self.installer, reporter: reporter))]) }
            }
        case .toolchainRemove:
            await startTask(ToolchainRemoveRequest.self, request) { [self] typed, _ in
                let record = try toolchains.prepareRemoval(typed)
                return { reporter, _ in try await self.toolchains.remove(record, installer: self.installer, reporter: reporter); return .object(["removed": .string(record.id)]) }
            }
        case .toolchainSelfTest:
            await startTask(ToolchainSelfTestRequest.self, request) { [self] typed, taskID in
                let record = try toolchains.prepareSelfTest(typed)
                return { reporter, _ in try await .object(["toolchain": JSONValue(encoding: self.toolchains.selfTest(record, taskID: taskID, reporter: reporter))]) }
            }
        case .gitStatus: await WorkerMain.serve(GitStatusRequest.self, request) { [self] in try git.status($0) }
        case .gitDiff: await WorkerMain.serve(GitDiffRequest.self, request) { [self] in try git.diff($0) }
        case .gitStage: await WorkerMain.serve(GitStageRequest.self, request) { [self] in try git.stage($0) }
        case .gitUnstage: await WorkerMain.serve(GitUnstageRequest.self, request) { [self] in try git.unstage($0) }
        case .gitCommit: await WorkerMain.serve(GitCommitRequest.self, request) { [self] in try git.commit($0) }
        case .gitInit: await WorkerMain.serve(GitInitRequest.self, request) { [self] in try git.initialize($0) }
        case .gitBranchList: await WorkerMain.serve(GitBranchListRequest.self, request) { [self] in try git.branches($0) }
        case .gitBranchSwitch: await WorkerMain.serve(GitBranchSwitchRequest.self, request) { [self] in try git.switchBranch($0) }
        case .gitRemoteList: await WorkerMain.serve(GitRemoteListRequest.self, request) { [self] in try git.remotes($0) }
        case .gitRemoteSet: await WorkerMain.serve(GitRemoteSetRequest.self, request) { [self] in try git.setRemote($0) }
        case .gitRemoteRemove: await WorkerMain.serve(GitRemoteRemoveRequest.self, request) { [self] in try git.removeRemote($0) }
        case .gitSettings: await WorkerMain.serve(GitSettingsRequest.self, request) { [self] _ in try git.settings() }
        case .gitAuthorSet: await WorkerMain.serve(GitAuthorSetRequest.self, request) { [self] in try git.setAuthor($0) }
        case .gitCredentialSet: await WorkerMain.serve(GitCredentialSetRequest.self, request) { [self] in try git.setCredential($0) }
        case .gitCredentialRemove: await WorkerMain.serve(GitCredentialRemoveRequest.self, request) { [self] in try git.removeCredential($0) }
        case .gitSquash: await WorkerMain.serve(GitSquashRequest.self, request) { [self] in try git.squash($0) }
        case .gitClone:
            await startTask(GitCloneRequest.self, request) { [self] typed, taskID in
                if request.resumed, let result = git.finishedClone(typed, taskID: taskID) {
                    return { _, _ in result }
                }
                let root = try git.checkClone(typed)
                return { reporter, _ in try self.git.clone(typed, into: root, taskID: taskID, reporter: reporter) }
            }
        case .gitCloneInto:
            await startTask(GitCloneIntoRequest.self, request) { [self] typed, _ in
                let root = try git.checkCloneInto(typed)
                return { reporter, _ in try self.git.cloneInto(typed, into: root, reporter: reporter) }
            }
        case .gitFetch:
            await startTask(GitFetchRequest.self, request) { [self] typed, _ in
                let target = try git.prepareFetch(typed)
                return { reporter, _ in try self.git.fetch(target, reporter: reporter) }
            }
        case .gitPull:
            await startTask(GitPullRequest.self, request) { [self] typed, _ in
                let target = try git.preparePull(typed)
                return { reporter, _ in try self.git.pull(target, reporter: reporter) }
            }
        case .gitPush:
            await startTask(GitPushRequest.self, request) { [self] typed, _ in
                let target = try git.preparePush(typed)
                return { reporter, _ in try self.git.push(target, reporter: reporter) }
            }
        case .gitResetPreview:
            await startTask(GitResetPreviewRequest.self, request, resultInState: true) { [self] typed, _ in
                let target = try git.prepareResetPreview(typed)
                return { reporter, _ in try self.git.resetPreview(target, reporter: reporter) }
            }
        case .gitResetToRemote:
            await startTask(GitResetToRemoteRequest.self, request, resultInState: true) { [self] typed, _ in
                let target = try git.prepareReset(typed)
                return { reporter, _ in try self.git.reset(target, typed, reporter: reporter) }
            }
        case .distributionRepositoryList: await WorkerMain.serve(DistributionRepositoryListRequest.self, request) { [self] in try await distribution.list($0) }
        case .distributionRepositoryUnlink: await WorkerMain.serve(DistributionRepositoryUnlinkRequest.self, request) { [self] _ in try distribution.unlink() }
        case .distributionRepositoryCreate:
            await startTask(DistributionRepositoryCreateRequest.self, request, resultInState: true) { [self] typed, _ in
                let name = try distribution.prepareCreate(typed)
                return { reporter, _ in try await self.distribution.create(typed, name: name, reporter: reporter) }
            }
        case .distributionRepositoryLink:
            await startTask(DistributionRepositoryLinkRequest.self, request, resultInState: true) { [self] typed, _ in
                try distribution.prepareLink(typed)
                return { reporter, _ in try await self.distribution.link(typed, reporter: reporter) }
            }
        case .distributionPublish:
            await startTask(DistributionPublishRequest.self, request, resultInState: true) { [self] typed, _ in
                let (linked, files) = try distribution.preparePublish(typed)
                return { try await self.distribution.publish(linked, files: files, digests: typed.digests, staging: $1, reporter: $0) }
            }
        case .distributionRelease:
            await startTask(DistributionReleaseRequest.self, request, resultInState: true) { [self] typed, _ in
                let prepared = try distribution.prepareRelease(typed)
                return { try await self.distribution.release(prepared, staging: $1, reporter: $0) }
            }
        case .feedbackSend: await WorkerMain.serve(FeedbackSendRequest.self, request) { [self] in try await github.sendFeedback($0) }
        case .feedbackRead: await WorkerMain.serve(FeedbackReadRequest.self, request) { [self] in try await github.readFeedback($0) }
        case .feedbackEdit: await WorkerMain.serve(FeedbackEditRequest.self, request) { [self] in try await github.editFeedback($0) }
        case .feedbackStarState: await WorkerMain.serve(FeedbackStarStateRequest.self, request) { [self] in try await github.starState($0) }
        case .feedbackStar: await WorkerMain.serve(FeedbackStarRequest.self, request) { [self] in try await github.star($0) }
        case .gitRepositoryCreate: await WorkerMain.serve(GitRepositoryCreateRequest.self, request) { [self] in try await github.createRepository($0) }
        case .gitRepositoryFork: await WorkerMain.serve(GitRepositoryForkRequest.self, request) { [self] in try await github.forkRepository($0) }
        case .gitIssueCreate: await WorkerMain.serve(GitIssueCreateRequest.self, request) { [self] in try await github.createIssue($0) }
        case .gitIssueComment: await WorkerMain.serve(GitIssueCommentRequest.self, request) { [self] in try await github.commentIssue($0) }
        case .gitWorkflowList: await WorkerMain.serve(GitWorkflowListRequest.self, request) { [self] in try await github.listWorkflows($0) }
        case .gitWorkflowRun: await WorkerMain.serve(GitWorkflowRunRequest.self, request) { [self] in try await github.runWorkflow($0) }
        case .gitWorkflowRunList: await WorkerMain.serve(GitWorkflowRunListRequest.self, request) { [self] in try await github.listWorkflowRuns($0) }
        case .archiveExtract:
            await startTask(ArchiveExtractRequest.self, request) { [self] typed, _ in
                let prepared = try archives.prepare(typed)
                return { try JSONValue(encoding: self.archives.run(prepared, staging: $1, reporter: $0)) }
            }
        case .transferInspect: await WorkerMain.serve(TransferInspectRequest.self, request) { [self] in try transfers.inspect($0, descriptors: request.descriptors) }
        case .transferExport:
            await startTask(TransferExportRequest.self, request, resultInState: true) { [self] typed, _ in
                let prepared = try transfers.prepareExport(typed)
                return { try await .object(["export": JSONValue(encoding: self.transfers.export(prepared, staging: $1, reporter: $0))]) }
            }
        case .transferImport:
            await startTask(TransferImportRequest.self, request, resultInState: true) { [self] typed, taskID in
                let prepared = try transfers.prepareImport(typed, descriptors: request.descriptors)
                return { try await self.transfers.runImport(prepared, staging: $1, taskID: taskID, installer: self.installer, reporter: $0) }
            }
        default: WorkerMain.unimplemented(request)
        }
    }

    public func cancel(_ taskID: TaskID) {
        let entry = running.withLock { $0[taskID] }
        entry?.flag.cancel()
        entry?.task?.cancel()
    }

    public var activeTasks: [TaskHandle] {
        running.withLock { $0.keys.sorted { $0.rawValue < $1.rawValue }.map { TaskHandle(taskID: $0, kind: .environment) } }
    }

    // MARK: Tasks

    typealias Body = @Sendable (TaskReporter, URL) async throws -> JSONValue

    /// Validates with `accept`, acknowledges immediately, and runs the body on its own task.
    /// `resultInState` also embeds the returned `result` in the final `state` event for single-event readers.
    private func startTask<R: OperationRequest>(
        _: R.Type, _ request: ChannelRequest, resultInState: Bool = false, _ accept: (R, TaskID) throws -> Body,
    ) async -> (WireReply, [OwnedDescriptor]) {
        let requestID = request.request.requestID
        guard let taskID = request.taskID else {
            return (.failure(requestID, ApelinError(.badRequest, "\(R.operation.rawValue) runs as a task")), [])
        }
        let body: Body, staging: URL
        do {
            body = try accept(request.request.decode(R.self), taskID)
            staging = try layout.makeStaging(taskID.rawValue)
        } catch let error as ApelinError { return (.failure(requestID, error), []) }
        catch { return (.failure(requestID, ApelinError(.badRequest, String(describing: error))), []) }

        let flag = CancellationFlag(), emit = emit
        let reporter = TaskReporter(cancellation: flag) { emit(taskID, $0, $1) }
        running.withLock { $0[taskID] = (flag, nil) }
        let task = Task { [self] in
            emit(taskID, TaskEvent.stateKind, .object(["state": .string(TaskState.running.rawValue)]))
            let state: TaskState
            var message: String?, reason: ApelinError.Reason?, result: JSONValue?
            do {
                let value = try await body(reporter, staging)
                reporter.emit("result", value)
                state = reporter.isCancelled ? .cancelled : .succeeded
                if state == .succeeded, resultInState {
                    result = value
                }
            } catch {
                let failure = GitService.apelinError(error)
                if reporter.isCancelled || failure.code == .cancelled || error is CancellationError {
                    state = .cancelled
                } else {
                    state = .failed
                    message = failure.description
                    reason = failure.reason
                }
            }
            try? FileManager.default.removeItem(at: staging)
            running.withLock { $0[taskID] = nil }
            var payload: [String: JSONValue] = ["state": .string(state.rawValue)]
            if let message {
                payload["message"] = .string(message)
            }
            if let reason {
                payload["reason"] = .string(reason.rawValue)
            }
            if let result {
                payload["result"] = result
            }
            emit(taskID, TaskEvent.stateKind, .object(payload))
        }
        running.withLock { $0[taskID]?.task = task }
        return (.success(requestID, Acknowledged()), [])
    }
}
