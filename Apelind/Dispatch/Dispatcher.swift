import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

struct HostRequest: Sendable {
    var request: WireRequest
    var descriptors: [OwnedDescriptor]
    var caller: Caller

    var operation: AppOperation {
        request.operation
    }

    var requestID: String {
        request.requestID
    }

    func decode<R: OperationRequest>(_ type: R.Type) throws -> R {
        do { return try request.decode(type) } catch {
            NSLog("apelind-session: could not read %@", operation.rawValue)
            throw ApelinError(.badRequest, "Apelin could not read this request. Reinstall Apelin with your preferred package manager, then try again.")
        }
    }

    func fail(_ error: any Error) -> HostReply {
        if let error = error as? ApelinError {
            return (.failure(requestID, error), [])
        }
        NSLog("apelind-session: %@ failed: %@", operation.rawValue, String(describing: error))
        return (.failure(requestID, ApelinError(.internal)), [])
    }

    func serve<R: OperationRequest>(_: R.Type, _ body: (R) async throws -> R.Response) async -> HostReply {
        do { return try await (.success(requestID, body(decode(R.self))), []) }
        catch { return fail(error) }
    }

    func serveDescriptors<R: OperationRequest>(_: R.Type, _ body: (R) async throws -> (R.Response, [OwnedDescriptor])) async -> HostReply {
        do { let (r, d) = try await body(decode(R.self)); return (.success(requestID, r), d) }
        catch { return fail(error) }
    }
}

typealias HostReply = (WireReply, [OwnedDescriptor])

/// Exhaustively routes requests after checking `CallerPolicy` and per-operation agent/Confirm authorization.
enum Dispatcher {
    private static let unscopedGit: Set<AppOperation> = [
        .gitSettings, .gitAuthorSet, .gitCredentialSet, .gitCredentialRemove,
        .gitRepositoryCreate, .gitRepositoryFork, .gitIssueCreate, .gitIssueComment,
        .gitWorkflowList, .gitWorkflowRun, .gitWorkflowRunList,
    ]

    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        guard CallerPolicy.allows(request.caller, request.operation) else {
            return request.fail(ApelinError(.denied, "\(request.operation.rawValue) is not available to this caller"))
        }
        if (request.operation.domain == .git && !unscopedGit.contains(request.operation)) || request.operation == .archiveExtract,
           case let .worker(.agent, instance) = request.caller,
           let refusal = await agentProjectScopeRefusal(request, sessionID: instance)
        {
            return request.fail(refusal)
        }
        return await route(request, host: host)
    }

    private static func route(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .hello: return request.fail(ApelinError(.badRequest, "hello is answered by apelind"))
        // Environment, Git, Distribution, Transfer
        case .toolchainStatus, .toolchainCatalog, .toolchainSetDefault, .sdkList, .sdkRemove, .transferInspect,
             .distributionRepositoryList, .distributionRepositoryUnlink, .feedbackRead, .feedbackStarState, .feedbackStar,
             .gitStatus, .gitDiff, .gitStage, .gitUnstage, .gitCommit, .gitInit, .gitRemoteList, .gitRemoteSet, .gitRemoteRemove,
             .gitBranchList, .gitBranchSwitch,
             .gitSettings, .gitAuthorSet, .gitCredentialSet, .gitCredentialRemove, .gitWorkflowList, .gitWorkflowRunList:
            return await host.forward(request, to: .environment)
        case .toolchainSetup, .toolchainRemove, .sdkImport:
            if let refusal = await environmentAgentRefusal(request, host: host) {
                return request.fail(refusal)
            }
            return await host.startTask(request, kind: .environment, role: .environment, resumable: true)
        case .toolchainSelfTest, .distributionRepositoryCreate, .distributionRepositoryLink,
             .gitCloneInto, .gitFetch, .gitPull, .gitResetPreview, .archiveExtract:
            return await host.startTask(request, kind: .environment, role: .environment, resumable: false)
        case .gitClone, .transferExport, .transferImport:
            return await host.startTask(request, kind: .environment, role: .environment, resumable: true)
        case .environmentAttach:
            if case let .worker(.agent, instance) = request.caller {
                guard let instance, let attach = try? request.decode(EnvironmentAttachRequest.self),
                      await AgentSessionTable.shared.started(attach.taskID, session: instance)
                else { return request.fail(ApelinError(.denied, "an agent reads only the environment tasks it started")) }
            }
            return await host.attach(request, EnvironmentAttachRequest.self)
        case .environmentCancel: return await host.cancel(request, EnvironmentCancelRequest.self)
        // Agent-authorized Git & Distribution
        case .gitPush:
            return await envTask(request, GitPushRequest.self, host: host) { await AgentForcePushRules.authorize($0, session: $1, registry: host.registry) }
        case .gitSquash:
            return await envForward(request, GitSquashRequest.self, host: host) { await AgentSquashRules.authorize($0, session: $1, registry: host.registry) }
        case .gitRepositoryCreate:
            return await envForward(request, GitRepositoryCreateRequest.self, host: host) { await AgentRepositoryCreateRules.authorize($0, session: $1, registry: host.registry) }
        case .gitRepositoryFork:
            return await envForward(request, GitRepositoryForkRequest.self, host: host) { await AgentForkRepositoryRules.authorize($0, session: $1, registry: host.registry) }
        case .gitResetToRemote:
            return await envTask(request, GitResetToRemoteRequest.self, host: host) { await AgentResetToRemoteRules.authorize($0, session: $1, registry: host.registry) }
        case .gitIssueCreate:
            return await envForward(request, GitIssueCreateRequest.self, host: host) { await AgentIssueCreateRules.authorize($0, session: $1, registry: host.registry) }
        case .gitIssueComment:
            return await envForward(request, GitIssueCommentRequest.self, host: host) { await AgentIssueCommentRules.authorize($0, session: $1, registry: host.registry) }
        case .gitWorkflowRun:
            return await envForward(request, GitWorkflowRunRequest.self, host: host) { await AgentWorkflowDispatchRules.authorize($0, session: $1, registry: host.registry) }
        case .distributionPublish:
            return await envTask(request, DistributionPublishRequest.self, host: host) { await AgentPublishRules.authorize($0, session: $1, registry: host.registry, artifacts: host.artifacts) }
        case .distributionRelease:
            return await envTask(request, DistributionReleaseRequest.self, host: host) { await AgentReleaseRules.authorize($0, session: $1, registry: host.registry, artifacts: host.artifacts) }
        case .feedbackSend:
            return await envForward(request, FeedbackSendRequest.self, host: host) { await AgentFeedbackRules.authorize($0, session: $1, registry: host.registry) }
        case .feedbackEdit:
            return await envForward(request, FeedbackEditRequest.self, host: host) { await AgentFeedbackRules.authorize($0, session: $1, registry: host.registry) }
        // Projects & Builds
        case .extensionList, .projectCheck: return await host.forward(request, to: .build)
        case .projectCreate:
            let reply = await host.forward(request, to: .build)
            await observeProjectCreate(reply, host: host)
            return reply
        case .projectRename:
            if case let .worker(.agent, instance) = request.caller {
                guard let rename = try? JSONCoding.decode(ProjectRenameRequest.self, from: request.request.payload) else {
                    return request.fail(ApelinError(.badRequest, "projectRename names no project"))
                }
                if let refusal = await AgentProjectRenameRules.authorize(rename, session: instance, home: host.home, registry: host.registry) {
                    return request.fail(refusal)
                }
            }
            return await host.forward(request, to: .build)
        case .projectDelete: return await deleteProject(request, host: host)
        case .buildStart: return await startBuild(request, host: host)
        case .buildAttach: return await host.attach(request, BuildAttachRequest.self)
        case .buildCancel: return await host.cancel(request, BuildCancelRequest.self)
        // Install, Files, Terminals, Tool Hosts
        case .installPackage: return await request.serve(InstallPackageRequest.self) { try await host.install.install($0, caller: request.caller) }
        case .removePackage: return await request.serve(RemovePackageRequest.self) { try await host.install.remove($0, caller: request.caller) }
        case .installationList: return await request.serve(InstallationListRequest.self) { try await host.install.list($0, caller: request.caller) }
        case .respring: return await request.serve(RespringRequest.self) { _ in try await host.install.respring(); return Acknowledged() }
        case .approvalDigestState: return await request.serve(ApprovalDigestStateRequest.self) { try await host.approvals.state(of: $0.digest, kind: $0.kind, project: $0.projectID) }
        case .fileRead: return await fileRead(request, host: host)
        case .protectedEditOpen: return await request.serveDescriptors(ProtectedEditOpenRequest.self) { let (r, fd) = try await host.editor.open($0); return (r, [fd]) }
        case .protectedEditCommit: return await request.serve(ProtectedEditCommitRequest.self) { try await host.editor.commit($0, descriptors: request.descriptors) }
        case .ptyOpen: return await request.serve(PtyOpenRequest.self) { try await host.terminals.open($0) }
        case .ptyAttach: return await attachTerminal(request, host: host)
        case .ptyResize: return await request.serve(PtyResizeRequest.self) { try await host.terminals.resize($0) }
        case .ptyClose: return await request.serve(PtyCloseRequest.self) { try await host.terminals.close($0) }
        case .toolHostOpen: return await request.serve(ToolHostOpenRequest.self) { try await host.toolHosts.open($0, caller: request.caller) }
        case .toolHostCall: return await request.serveDescriptors(ToolHostCallRequest.self) { try await host.toolHosts.call($0, descriptors: request.descriptors, caller: request.caller) }
        case .toolHostClose: return await request.serve(ToolHostCloseRequest.self) { try await host.toolHosts.close($0, caller: request.caller) }
        // Logs & Diagnostics
        case .logStream: return await logStream(request, host: host)
        case .crashOpen: return await CrashReports.open(request)
        case .crashList, .crashSymbolicate, .captureScreen, .devicePasscodeState, .devicePasscodeSave, .devicePasscodeRemove:
            return await host.forward(request, to: .diagnostics)
        case .confirmLoaded: return await host.startTask(request, kind: .confirmLoaded, role: .diagnostics)
        case .confirmLoadedAttach: return await host.attach(request, ConfirmLoadedAttachRequest.self)
        case .confirmLoadedCancel:
            do {
                if let refusal = try await LoadCheckCancelRules.refusal(request.decode(ConfirmLoadedCancelRequest.self), caller: request.caller, registry: host.registry) {
                    return request.fail(refusal)
                }
                return await host.cancel(request, ConfirmLoadedCancelRequest.self)
            } catch { return request.fail((error as? ApelinError) ?? ApelinError(.badRequest, "\(error)")) }
        case .readUITree, .uiAction:
            if let refusal = await AgentScreenRules.authorize(request.request, caller: request.caller, registry: host.registry) {
                return request.fail(refusal)
            }
            var scoped = request
            if request.operation == .uiAction {
                do { scoped.request = try AgentUIActionRules.scoped(request.request, caller: request.caller) }
                catch { return request.fail(error) }
            }
            return await host.forward(scoped, to: .diagnostics)
        // Agent
        case .agentOpen, .agentPrompt, .agentSteer, .agentAbort, .agentCompact, .agentApprove, .agentUpdatePolicy, .agentAttach,
             .agentList, .agentClose, .agentRunCode, .agentCredentialImport, .agentAccountList, .agentSkillList,
             .agentAPIConfiguration, .agentModelList, .agentModelActivate, .agentSignIn, .agentSignInRespond,
             .agentSignInCancel, .agentSignOut:
            return await AgentHandler.handle(request, host: host)
        }
    }

    // MARK: Helpers

    private static func envForward<R: OperationRequest>(_ r: HostRequest, _: R.Type, host: SessionHost, check: (R, String?) async -> ApelinError?) async -> HostReply {
        await authorizeAgent(r, R.self, check: check) { await host.forward(r, to: .environment) }
    }

    private static func envTask<R: OperationRequest>(_ r: HostRequest, _: R.Type, host: SessionHost, check: (R, String?) async -> ApelinError?) async -> HostReply {
        await authorizeAgent(r, R.self, check: check) { await host.startTask(r, kind: .environment, role: .environment, resumable: false) }
    }

    private static func authorizeAgent<R: OperationRequest>(_ request: HostRequest, _: R.Type, check: (R, String?) async -> ApelinError?, run: () async -> HostReply) async -> HostReply {
        if case let .worker(.agent, instance) = request.caller {
            do {
                if let refusal = try await check(request.decode(R.self), instance) {
                    return request.fail(refusal)
                }
            } catch { return request.fail(error) }
        }
        return await run()
    }

    private static func environmentAgentRefusal(_ request: HostRequest, host: SessionHost) async -> ApelinError? {
        guard case let .worker(.agent, instance) = request.caller else { return nil }
        let entry: AgentSessionTable.Entry? = if let instance {
            await AgentSessionTable.shared.entry(instance)
        } else {
            nil
        }
        do {
            try await AgentEnvironmentRules.authorize(request.request, descriptorCount: request.descriptors.count, entry: entry, registry: host.registry)
            return nil
        } catch { return (error as? ApelinError) ?? ApelinError(.badRequest, "\(error)") }
    }

    private static func agentProjectScopeRefusal(_ request: HostRequest, sessionID: String?) async -> ApelinError? {
        struct Scoped: Decodable { var projectID: String }
        guard let sessionID, let entry = await AgentSessionTable.shared.entry(sessionID) else { return ApelinError(.denied, "no agent session for this worker") }
        guard let scoped = try? JSONCoding.decode(Scoped.self, from: request.request.payload) else { return ApelinError(.badRequest, "\(request.operation.rawValue) names no project") }
        return scoped.projectID == entry.project.id || scoped.projectID == entry.project.name ? nil : ApelinError(.denied, "an agent's \(request.operation.rawValue) acts only on its own project")
    }

    private static func startBuild(_ request: HostRequest, host: SessionHost) async -> HostReply {
        var bound = request
        if case let .worker(.agent, session) = request.caller {
            var build: BuildStartRequest
            do { build = try request.decode(BuildStartRequest.self) }
            catch { return request.fail(ApelinError(.badRequest, "\(error)")) }
            build.approvedBuildDigest = nil
            if await host.approvals.mode(session: session).asks {
                let check = HostRequest(request: (try? WireRequest(ProjectCheckRequest(projectID: build.projectID))) ?? request.request, descriptors: [], caller: .app)
                let (reply, _) = await host.forward(check, to: .build)
                let json: JSONValue? = if case let .success(body) = reply.result {
                    try? JSONCoding.decode(JSONValue.self, from: body)
                } else {
                    nil
                }
                if json?["buildSystem"]?.stringValue == BuildSystemKind.external.rawValue {
                    if let refusal = await AgentExternalBuildRules.authorize(build, session: session, registry: host.registry) {
                        return request.fail(refusal)
                    }
                } else {
                    guard let digest = json?["descriptionDigests"]?["build"]?.stringValue else {
                        return request.fail(ApelinError(.denied, "approval required: the host could not compute the build description of \(build.projectID), so it cannot tell it matches the template"))
                    }
                    do {
                        guard try await host.approvals.allows(digest, kind: .build, project: build.projectID) else {
                            return request.fail(ApelinError(.denied, "approval required: the build description \(digest) of project \(build.projectID) changed since the template and was never approved"))
                        }
                    } catch { return request.fail((error as? ApelinError) ?? ApelinError(.internal, "\(error)")) }
                    build.approvedBuildDigest = digest
                }
            }
            do { bound.request.payload = try JSONCoding.encode(build) }
            catch { return request.fail(ApelinError(.internal, "encoding the build request: \(error)")) }
        }
        return await host.startTask(bound, kind: .build, role: .build, resumable: true)
    }

    private static func observeProjectCreate(_ reply: HostReply, host: SessionHost) async {
        guard case let .success(body) = reply.0.result,
              let json = try? JSONCoding.decode(JSONValue.self, from: body),
              let project = json["projectID"]?.stringValue, let digests = json["descriptionDigests"] else { return }
        for kind in ApprovalDescriptionKind.allCases {
            if let digest = digests[kind.rawValue]?.stringValue {
                try? await host.approvals.recordTemplate(digest, kind: kind, project: project)
            }
        }
    }

    private static func deleteProject(_ request: HostRequest, host: SessionHost) async -> HostReply {
        var bound = request
        do {
            let target = try AgentProjectDeleteRules.target(request.decode(ProjectDeleteRequest.self), home: host.home)
            if case let .worker(.agent, instance) = request.caller,
               let refusal = await AgentProjectDeleteRules.authorize(target, session: instance, registry: host.registry)
            {
                return request.fail(refusal)
            }
            try await AgentHandler.closeSessions(ofProject: target.id, host: host)
            bound.request.payload = try JSONCoding.encode(ProjectDeleteRequest(projectID: target.id, projectName: target.name))
        } catch { return request.fail(error) }
        return await host.forward(bound, to: .build)
    }

    private static func fileRead(_ request: HostRequest, host: SessionHost) async -> HostReply {
        await request.serveDescriptors(FileReadRequest.self) { read in
            let (fd, path): (OwnedDescriptor, String)
            switch try host.scopes.resolve(read.scopeID, caller: request.caller) {
            case let .directory(dir): (fd, path) = try FileScopes.open(read.relativePath, inside: dir)
            case let .grant(id):
                guard read.relativePath.isEmpty || read.relativePath == "." else {
                    throw ApelinError(.badRequest, "a grant scope is one file; leave relativePath empty")
                }
                let granted = try await host.editor.grantedPath(id)
                (fd, path) = try FileScopes.openRegular(granted, inside: granted)
            }
            return (FileReadResponse(descriptor: DescriptorSlot(index: 0), version: FileScopes.version(of: fd.rawValue), path: path), [fd])
        }
    }

    private static func attachTerminal(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let attach: PtyAttachRequest
        do { attach = try request.decode(PtyAttachRequest.self) }
        catch { return request.fail(ApelinError(.badRequest, "\(error)")) }
        let (reply, _) = await host.attach(request, PtyAttachRequest.self)
        guard attach.wantsDescriptor, case .success = reply.result else { return (reply, []) }
        do { return try await (reply, [host.terminals.descriptor(for: attach.taskID)]) }
        catch { return request.fail(error) }
    }

    private static func logStream(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let poll: LogStreamRequest
        do { poll = try request.decode(LogStreamRequest.self) } catch { return request.fail(error) }
        if poll.stream != nil {
            return await host.attach(request, LogStreamRequest.self)
        }
        guard poll.filter != nil else { return request.fail(ApelinError(.badRequest, "logStream needs a filter or a stream")) }
        var (reply, descriptors) = await host.startTask(request, kind: .logStream, role: .diagnostics)
        if case let .failure(error) = reply.result, error.code == .denied {
            (reply, descriptors) = await host.startTask(request, kind: .logStream, role: .logReader)
        }
        guard case let .success(payload) = reply.result else { return (reply, descriptors) }
        do {
            let handle = try JSONCoding.decode(TaskHandle.self, from: payload)
            let batch = try await host.registry.attach(handle.taskID, as: .logStream, afterSeq: .start, waitMilliseconds: poll.waitMilliseconds)
            return (.success(request.requestID, batch), [])
        } catch { return request.fail(error) }
    }
}

enum CrashReports {
    private static let directories = [
        "/var/mobile/Library/Logs/CrashReporter",
        "/var/mobile/Library/Logs/DiagnosticReports",
        "/var/mobile/Library/Logs/CrashReporter/Retired",
    ]
    private static let maximumBytes: Int64 = 16 * 1024 * 1024

    static func open(_ request: HostRequest) async -> HostReply {
        await request.serveDescriptors(CrashOpenRequest.self) { crash in
            let id = crash.id
            guard !id.isEmpty, !id.contains("/"), !CanonicalPath.containsNUL(id), !id.hasPrefix("."),
                  id.utf8.count <= 255, id.hasSuffix(".ips") || id.hasSuffix(".crash")
            else { throw ApelinError(.badRequest, "\(id) is not a crash report id") }
            guard let path = directories.compactMap({ dir -> String? in
                guard let root = CanonicalPath.resolve(dir), let p = CanonicalPath.resolve(root + "/" + id),
                      (p as NSString).deletingLastPathComponent == root else { return nil }
                return p
            }).first else { throw ApelinError(.notFound, "no crash report \(id)") }
            let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw ApelinError(.notFound, "\(id) cannot be opened: \(String(cString: strerror(errno)))") }
            let owned = OwnedDescriptor(adopting: fd)
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw ApelinError(.badRequest, "\(id) is not a regular file")
            }
            guard metadata.st_size <= maximumBytes else {
                throw ApelinError(.badRequest, "\(id) is larger than \(maximumBytes / (1024 * 1024)) MB")
            }
            return (CrashOpenResponse(descriptor: DescriptorSlot(index: 0), size: Int64(metadata.st_size)), [owned])
        }
    }
}
