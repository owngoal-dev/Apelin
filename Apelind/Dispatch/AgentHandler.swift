import ApelinCore
import ApelinProtocol
import Foundation

/// Serves agent session lifecycle, cross-conversation rules, approvals, `shell_run`, and credential-worker ops.
enum AgentHandler {
    static let credentialInstance = "credential-import"
    static let stopPatience = 10.0

    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .agentOpen: return await open(request, host: host)
        case .agentPrompt: return await prompt(request, host: host)
        case .agentSteer: return await forward(request, AgentSteerRequest.self, host: host) { $0.sessionID }
        case .agentAbort: return await abort(request, host: host)
        case .agentCompact: return await forward(request, AgentCompactRequest.self, host: host) { $0.sessionID }
        case .agentApprove: return await approve(request, host: host)
        case .agentUpdatePolicy: return await updatePolicy(request, host: host)
        case .agentAttach: return await attach(request, host: host)
        case .agentList: return await list(request, host: host)
        case .agentClose:
            let reply = await forward(request, AgentCloseRequest.self, host: host) { $0.sessionID }
            if case .success = reply.0.result, let close = try? request.decode(AgentCloseRequest.self) {
                await forgetClosed(close.sessionID, host: host)
            }
            return reply
        case .agentRunCode: return await runCode(request, host: host)
        case .agentCredentialImport, .agentAccountList, .agentSkillList, .agentAPIConfiguration, .agentModelList, .agentSignOut:
            return await host.forward(request, to: .agent, instance: credentialInstance)
        case .agentModelActivate: return await startCredentialTask(request, AgentModelActivateRequest.self, host: host)
        case .agentSignIn: return await startCredentialTask(request, AgentSignInRequest.self, host: host)
        case .agentSignInRespond: return await respondToSignIn(request, host: host)
        case .agentSignInCancel:
            do { _ = try await signInTask(request.decode(AgentSignInCancelRequest.self).taskID, host: host) }
            catch { return request.fail(error) }
            return await host.cancel(request, AgentSignInCancelRequest.self)
        default: return request.fail(ApelinError(.badRequest, "\(request.operation.rawValue) is not an agent operation"))
        }
    }

    private static func startCredentialTask<R: OperationRequest>(_ request: HostRequest, _: R.Type, host: SessionHost) async -> HostReply {
        do { _ = try request.decode(R.self) } catch { return request.fail(error) }
        return await host.startTask(request, kind: .signIn, role: .agent, instance: credentialInstance)
    }

    private static func forgetClosed(_ sessionID: String, host: SessionHost) async {
        await host.approvals.forgetSession(sessionID)
        await AgentSessionTable.shared.forgetGrants(sessionID)
        AgentRunCode.stop(session: sessionID)
    }

    static func closeSessions(ofProject projectID: String, host: SessionHost) async throws {
        for entry in await AgentSessionTable.shared.running(project: projectID, registry: host.registry) {
            guard let worker = await host.workers.existing(.agent, instance: entry.sessionID), !worker.channel.isClosed else { continue }
            do {
                let (reply, _) = try await worker.call(WireRequest(AgentCloseRequest(sessionID: entry.sessionID)), descriptors: [])
                if case let .failure(error) = reply.result, error.code != .notFound {
                    throw error
                }
            } catch {
                let reason = (error as? ApelinError)?.message ?? String(describing: error)
                throw ApelinError(.conflict, "the project's conversation “\(entry.title ?? entry.sessionID)” could not be closed (\(reason)), so the project was not deleted")
            }
            await forgetClosed(entry.sessionID, host: host)
        }
    }

    private static func signInTask(_ taskID: TaskID, host: SessionHost) async throws -> TaskRegistry.Record {
        guard let record = await host.registry.record(taskID), record.kind == .signIn else {
            throw ApelinError(.notFound, "This sign-in has ended. Try again.")
        }
        return record
    }

    private static func respondToSignIn(_ request: HostRequest, host: SessionHost) async -> HostReply {
        do {
            let record = try await signInTask(request.decode(AgentSignInRespondRequest.self).taskID, host: host)
            guard !record.state.isTerminal else { throw ApelinError(.conflict, "This sign-in has ended. Try again.") }
            guard let worker = await host.workers.existing(.agent, instance: credentialInstance), !worker.channel.isClosed else {
                throw ApelinError(.notFound, "This sign-in has ended. Try again.")
            }
            return try await worker.call(request.request, descriptors: [])
        } catch { return request.fail(error) }
    }

    private static func callerSession(_ request: HostRequest, host: SessionHost) async throws -> AgentSessionTable.Entry? {
        switch request.caller {
        case .app: return nil
        case let .worker(.agent, instance?):
            guard let entry = await AgentSessionTable.shared.entry(instance),
                  let record = await host.registry.record(entry.task.taskID), !record.state.isTerminal
            else { throw ApelinError(.denied, "this agent worker serves no open session") }
            return entry
        case .worker: throw ApelinError(.denied, "\(request.operation.rawValue) is not available to this caller")
        }
    }

    private static func list(_ request: HostRequest, host: SessionHost) async -> HostReply {
        await request.serve(AgentListRequest.self) { list in
            if let caller = try await callerSession(request, host: host) {
                return try await AgentConversationList.list(list, caller: caller, table: .shared, registry: host.registry, home: host.home, state: host.stateDirectory)
            }
            let projectID: String? = (list.projectID != nil || list.projectName != nil)
                ? try AgentProjects.resolve(home: host.home, projectID: list.projectID, projectName: list.projectName).id : nil
            return await AgentListResponse(sessions: AgentSessionTable.shared.summaries(registry: host.registry, projectID: projectID))
        }
    }

    private static func open(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let asked: AgentOpenRequest
        do { asked = try request.decode(AgentOpenRequest.self) } catch { return request.fail(error) }
        let sessionID = (request.caller == .app ? asked.sessionID : nil) ?? UUID().uuidString.lowercased()
        guard UUID(uuidString: sessionID) != nil else { return request.fail(ApelinError(.badRequest, "a session ID must be a UUID")) }
        let reply = await AgentOpenTurns.shared.run(for: sessionID) { () async -> HostReply in
            let opener: AgentSessionTable.Entry?
            let open: AgentOpenRequest
            let project: ResolvedProject
            do {
                opener = try await callerSession(request, host: host)
                if let opener {
                    let target = asked.projectID == nil && asked.projectName == nil
                        ? opener.project
                        : try AgentProjects.resolve(home: host.home, projectID: asked.projectID, projectName: asked.projectName)
                    open = try AgentConversationRules.childOpen(asked, opener: opener, target: target)
                    if target != opener.project, opener.mode.asks {
                        guard await AgentApprovals.spend(entry: opener, registry: host.registry, covers: { AgentConversationRules.coversOpen(open, target: target, asked: $0) }) else {
                            throw ApelinError(.denied, "approval required: opening a conversation in \(target.name) needs the user's approval of this call")
                        }
                    }
                    project = target
                } else {
                    open = asked
                    project = try AgentProjects.resolve(home: host.home, projectID: open.projectID, projectName: open.projectName, temporaryID: open.temporaryID)
                }
            } catch { return request.fail(error) }

            let existing = await AgentSessionTable.shared.entry(sessionID)
            let saved = existing == nil && opener == nil && open.sessionID != nil
                ? AgentSessionLineage.load(session: sessionID, state: host.stateDirectory) : nil
            if let existing {
                guard existing.project == project else { return request.fail(ApelinError(.conflict, "This chat belongs to another project. Start a new chat.")) }
                if let record = await host.registry.record(existing.task.taskID), !record.state.isTerminal {
                    return (.success(request.requestID, AgentOpenResponse(sessionID: sessionID, task: existing.task)), [])
                }
            }
            if open.sessionID != nil {
                let metadataPath = DataFolder(home: host.home).sessions.appendingPathComponent(sessionID).appendingPathComponent("session.json").path
                if let metadata = try? AgentProjects.readManifest(metadataPath), metadata["project"]?["id"]?.stringValue != project.id {
                    return request.fail(ApelinError(.conflict, "This chat belongs to another project. Start a new chat."))
                }
            }
            if opener != nil, await !(AgentSessionTable.shared.reserveChild(project: project.id, registry: host.registry)) {
                return request.fail(ApelinError(.conflict, "\(AgentConversations.maximumOpenChildren) conversations agents opened are already running in this project; stop one first"))
            }

            var resolved = await AgentHostRun.shared.forwarded(open, sessionID: sessionID, byApp: opener == nil)
            resolved.projectID = project.id
            resolved.projectName = project.name
            let asksBeforeScreen = ScreenConsent.asks(open.asksBeforeScreen)
            resolved.asksBeforeScreen = asksBeforeScreen
            let handle = await host.registry.create(kind: .agent, owner: .agent, ownerKey: sessionID)
            await host.notices.opened(session: sessionID, task: handle.taskID, headless: open.closeWhenFinished == true)
            await host.approvals.setMode(open.approvalMode, session: sessionID)
            do {
                var wire = try WireRequest(resolved)
                wire.requestID = request.requestID
                let worker = try await host.workers.worker(.agent, instance: sessionID)
                let (reply, _) = try await worker.call(wire, descriptors: [], taskID: handle.taskID)
                if case let .failure(error) = reply.result {
                    throw error
                }
            } catch {
                let failure = (error as? ApelinError) ?? ApelinError(.unavailable, "The chat could not be started. Try again.")
                await host.registry.finish(handle.taskID, .failed, message: failure.description)
                if opener != nil {
                    await AgentSessionTable.shared.releaseChild(project: project.id)
                }
                return request.fail(failure)
            }
            if open.prompt?.isEmpty == false {
                await AgentHostRun.shared.messageReached(sessionID)
            }
            let title = open.title ?? open.prompt.map { String($0.prefix(AgentConversationRules.maximumTitleLength)) }
            if let opener {
                AgentSessionLineage.save(.init(parentSessionID: opener.sessionID, depth: opener.depth + 1), session: sessionID, state: host.stateDirectory)
            }
            await AgentSessionTable.shared.add(
                AgentSessionTable.Entry(
                    sessionID: sessionID, task: handle, project: project, mode: open.approvalMode,
                    asksBeforeScreen: asksBeforeScreen, title: title ?? existing?.title, createdAt: Date(),
                    parentSessionID: opener?.sessionID ?? existing?.parentSessionID ?? saved?.parentSessionID,
                    depth: opener.map { $0.depth + 1 } ?? existing?.depth ?? saved?.depth ?? 0,
                    provider: open.provider ?? existing?.provider,
                    model: open.model ?? existing?.model,
                    reasoningEffort: open.reasoningEffort ?? existing?.reasoningEffort,
                    serviceTier: open.serviceTier ?? existing?.serviceTier,
                ),
                releasingReservation: opener != nil,
            )
            if let opener,
               let latestOpener = await AgentSessionTable.shared.entry(opener.sessionID),
               latestOpener.mode != open.approvalMode || latestOpener.asksBeforeScreen != asksBeforeScreen
            {
                let syncUpdate = AgentUpdatePolicyRequest(
                    sessionID: sessionID,
                    approvalMode: latestOpener.mode,
                    asksBeforeScreen: latestOpener.asksBeforeScreen,
                )
                if let syncWire = try? WireRequest(syncUpdate) {
                    let syncRequest = HostRequest(request: syncWire, descriptors: [], caller: .app)
                    _ = await applyPolicy(syncUpdate, request: syncRequest, host: host)
                }
            }
            if let opener, let prompt = open.prompt {
                await host.registry.append(
                    opener.task.taskID, kind: AgentConversations.openedEventKind,
                    payload: AgentConversationRules.openedEvent(
                        sessionID: sessionID, task: handle, title: open.title, prompt: prompt, project: project,
                        provider: open.provider, model: open.model, reasoningEffort: open.reasoningEffort, serviceTier: open.serviceTier,
                    ),
                )
            }
            return (.success(request.requestID, AgentOpenResponse(sessionID: sessionID, task: handle)), [])
        }
        return reply ?? request.fail(ApelinError(.cancelled, "the chat was not opened: the request was cancelled"))
    }

    private static func prompt(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let prompt: AgentPromptRequest
        var wire: WireRequest
        do {
            let asked = try request.decode(AgentPromptRequest.self)
            if let sender = try await callerSession(request, host: host) {
                let target = await AgentSessionTable.shared.entry(asked.sessionID)
                prompt = try AgentConversationRules.childPrompt(asked, sender: sender, target: target, descriptorCount: request.descriptors.count)
                if let target, target.project != sender.project, sender.mode.asks {
                    guard await AgentApprovals.spend(entry: sender, registry: host.registry, covers: { AgentConversationRules.coversSend(prompt, target: target, asked: $0) }) else {
                        throw ApelinError(.denied, "approval required: a message to a conversation of \(target.project.name) needs the user's approval of this call")
                    }
                }
            } else {
                prompt = AgentConversationRules.appPrompt(asked)
            }
            wire = try WireRequest(prompt)
            wire.requestID = request.requestID
        } catch { return request.fail(error) }
        let reply = await deliver(request, wire, to: prompt.sessionID, host: host) {
            // Apply mode/screen updates before forwarding so early tool calls observe them.
            if let asks = prompt.asksBeforeScreen {
                await AgentSessionTable.shared.setAsksBeforeScreen(asks, session: prompt.sessionID)
            }
            guard let mode = prompt.approvalMode else { return }
            await host.approvals.setMode(mode, session: prompt.sessionID)
            await AgentSessionTable.shared.setMode(mode, session: prompt.sessionID)
        }
        if case .success = reply.0.result {
            if prompt.provider != nil {
                await AgentSessionTable.shared.setModel(
                    provider: prompt.provider,
                    model: prompt.model,
                    reasoningEffort: prompt.reasoningEffort,
                    serviceTier: prompt.serviceTier,
                    session: prompt.sessionID,
                )
            }
            await AgentHostRun.shared.messageReached(prompt.sessionID)
        }
        return reply
    }

    private static func attach(_ request: HostRequest, host: SessionHost) async -> HostReply {
        do {
            if let caller = try await callerSession(request, host: host) {
                try await AgentConversationList.mayAttach(request.decode(AgentAttachRequest.self).taskID, caller: caller, table: .shared, registry: host.registry, home: host.home)
            }
        } catch { return request.fail(error) }
        return await host.attach(request, AgentAttachRequest.self)
    }

    private static func forward<R: OperationRequest>(_ request: HostRequest, _: R.Type, host: SessionHost, sessionID: (R) -> String) async -> HostReply {
        do { return try await deliver(request, request.request, to: reachable(request, R.self, host: host, sessionID: sessionID), host: host) }
        catch { return request.fail(error) }
    }

    private static func reachable<R: OperationRequest>(_ request: HostRequest, _: R.Type, host: SessionHost, sessionID: (R) -> String) async throws -> String {
        let id = try sessionID(request.decode(R.self))
        if let caller = try await callerSession(request, host: host) {
            try await AgentConversationRules.mayStop(AgentSessionTable.shared.entry(id), caller: caller, sessionID: id)
        }
        return id
    }

    private static func abort(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let id: String
        do { id = try await reachable(request, AgentAbortRequest.self, host: host) { $0.sessionID } }
        catch { return request.fail(error) }
        guard let reply = await Patience.answer(within: stopPatience, of: { await deliver(request, request.request, to: id, host: host) }) else {
            NSLog("apelind-session: agent session %@ did not take a stop; ending its worker", id)
            AgentRunCode.stop(session: id)
            await host.workers.end(.agent, instance: id)
            return (.success(request.requestID, Acknowledged()), [])
        }
        if case .success = reply.0.result {
            AgentRunCode.stop(session: id)
        }
        return reply
    }

    private static func deliver(_ request: HostRequest, _ wire: WireRequest, to id: String, host: SessionHost, prepare: () async -> Void = {}) async -> HostReply {
        guard await AgentSessionTable.shared.entry(id) != nil,
              let worker = await host.workers.existing(.agent, instance: id), !worker.channel.isClosed
        else { return request.fail(ApelinError(.notFound, "This chat is no longer running.")) }
        await prepare()
        do { return try await worker.call(wire, descriptors: request.descriptors) }
        catch { return request.fail((error as? ApelinError) ?? ApelinError(.unavailable, "This chat could not be reached. Try again.")) }
    }

    private static func approve(_ request: HostRequest, host: SessionHost) async -> HostReply {
        do {
            return try await AgentApprovals.relay(
                request.decode(AgentApproveRequest.self), registry: host.registry, ledger: host.approvals,
                forward: { await forward(request, AgentApproveRequest.self, host: host) { $0.sessionID } },
                accepted: { (try? $0.0.result.get()) != nil },
            )
        } catch { return request.fail(error) }
    }

    private static func updatePolicy(_ request: HostRequest, host: SessionHost) async -> HostReply {
        guard request.caller == .app else {
            return request.fail(ApelinError(.denied, "only Apelin can update a session's approval policy"))
        }
        let update: AgentUpdatePolicyRequest
        do { update = try request.decode(AgentUpdatePolicyRequest.self) } catch { return request.fail(error) }
        let reply = await applyPolicy(update, request: request, host: host)
        if case .success = reply.0.result {
            let children = await AgentSessionTable.shared.descendantSessionIDs(of: update.sessionID)
            for childID in children {
                let childUpdate = AgentUpdatePolicyRequest(sessionID: childID, approvalMode: update.approvalMode, asksBeforeScreen: update.asksBeforeScreen)
                guard let childWire = try? WireRequest(childUpdate) else { continue }
                let childHostRequest = HostRequest(request: childWire, descriptors: [], caller: .app)
                _ = await applyPolicy(childUpdate, request: childHostRequest, host: host)
            }
        }
        return reply
    }

    private static func applyPolicy(_ update: AgentUpdatePolicyRequest, request: HostRequest, host: SessionHost) async -> HostReply {
        await deliver(request, request.request, to: update.sessionID, host: host) {
            if let asks = update.asksBeforeScreen {
                await AgentSessionTable.shared.setAsksBeforeScreen(asks, session: update.sessionID)
            }
            if let mode = update.approvalMode {
                await host.approvals.setMode(mode, session: update.sessionID)
                await AgentSessionTable.shared.setMode(mode, session: update.sessionID)
            }
        }
    }

    private static func runCode(_ request: HostRequest, host: SessionHost) async -> HostReply {
        await request.serve(AgentRunCodeRequest.self) { run in
            guard case let .worker(.agent, instance) = request.caller, instance == run.sessionID else {
                throw ApelinError(.denied, "only the agent session's own worker can call shell_run")
            }
            let stopsSeen = AgentRunCode.stopCount(session: run.sessionID)
            guard let entry = await AgentSessionTable.shared.entry(run.sessionID) else {
                throw ApelinError(.notFound, "no agent session \(run.sessionID)")
            }
            let identity = try await AgentApprovals.authorize(run, entry: entry, registry: host.registry, ledger: host.approvals, installRoot: host.installRoot)
            return try await AgentRunCode.run(run, as: identity, project: entry.project, installRoot: host.installRoot, home: host.home, stopsSeen: stopsSeen)
        }
    }
}
