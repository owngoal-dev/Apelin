import ApelinCore
import ApelinProtocol
import Foundation

/// Host-side agent approvals matched against the session's own `approvalRequested` events.
enum AgentApprovals {
    enum Precheck { case ok, pass, deny(ApelinError) }

    enum LedgerGrant {
        case description(ApprovalLedger.Grant)
        case removal(installationID: String)
    }

    private enum RequestedInvocation: Decodable {
        case argv([String])
        case shell(String)
        case script(interpreter: String, source: String)
    }

    static func requested(_ approvalID: String, entry: AgentSessionTable.Entry, registry: TaskRegistry) async -> JSONValue? {
        await registry.lastEvent(entry.task.taskID, kind: "approvalRequested", field: "approvalID", equals: approvalID)?.payload
    }

    static func detail(_ asked: JSONValue, tool: AgentToolName, key: String) -> JSONValue? {
        asked["tool"]?.stringValue == tool.rawValue ? asked["detail"]?[key] : nil
    }

    static func requireApproval(
        _ session: String?, _ registry: TaskRegistry, onlyWhenAsking: Bool = true,
        precheck: ((AgentSessionTable.Entry) async -> Precheck)? = nil,
        covers: (AgentSessionTable.Entry, JSONValue) -> Bool,
        refusal: @autoclosure () -> String,
    ) async -> ApelinError? {
        await requireApproval(session, registry, onlyWhenAsking: onlyWhenAsking, precheck: precheck, covers: covers, refusal: refusal)
    }

    static func requireApproval(
        _ session: String?, _ registry: TaskRegistry, onlyWhenAsking: Bool = true,
        precheck: ((AgentSessionTable.Entry) async -> Precheck)? = nil,
        covers: (AgentSessionTable.Entry, JSONValue) -> Bool,
        refusal: () -> String,
    ) async -> ApelinError? {
        guard let session, let entry = await AgentSessionTable.shared.entry(session) else {
            return ApelinError(.denied, "no agent session for this worker")
        }
        if let precheck {
            switch await precheck(entry) {
            case .ok: break
            case .pass: return nil
            case let .deny(error): return error
            }
        }
        if onlyWhenAsking, !entry.mode.asks {
            return nil
        }
        guard await spend(entry: entry, registry: registry, covers: { covers(entry, $0) }) else {
            return ApelinError(.denied, refusal())
        }
        return nil
    }

    static func relay<Reply>(
        _ approve: AgentApproveRequest, registry: TaskRegistry, ledger: ApprovalLedger,
        forward: () async -> Reply, accepted: (Reply) -> Bool,
    ) async throws -> Reply {
        let sessions = AgentSessionTable.shared
        let entry = await sessions.entry(approve.sessionID)
        let asked = if let entry, approve.decision == .approve {
            await requested(approve.approvalID, entry: entry, registry: registry)
        } else {
            JSONValue?.none
        }
        // Root commands require owner verification (biometrics/passcode) in the app.
        if approve.decision == .approve, approve.ownerVerified != true, isRootRequest(asked) {
            throw ApelinError(.denied, "a command that runs as root is approved only in the conversation, with Face ID, Touch ID or the passcode")
        }
        let previous = entry?.approvals[approve.approvalID]
        await sessions.record(approve.sessionID, approvalID: approve.approvalID, decision: approve.decision)
        var grant: LedgerGrant?
        var sessionGrant: RunCodeGrant?
        var reached: String?
        if approve.decision == .approve, let entry {
            do {
                grant = try await recordInLedger(approve, entry: entry, registry: registry, ledger: ledger, asked: asked)
            } catch {
                await sessions.record(approve.sessionID, approvalID: approve.approvalID, decision: previous)
                throw error
            }
            if approve.scope == .session, let asked, asked["tool"]?.stringValue == AgentToolName.shellRun.rawValue,
               asked["allowsSessionScope"] == .bool(true), !isRootRequest(asked), let spec = approvedSpec(asked)
            {
                let g = RunCodeGrant(spec: spec, directory: directoryName(asked["workingDirectory"]?.stringValue))
                if await sessions.mutate(entry.sessionID, { e -> Bool in
                    guard !e.runCodeGrants.contains(g) else { return false }
                    e.runCodeGrants.append(g)
                    return true
                }) == true {
                    sessionGrant = g
                }
            }
            if let projectID = asked?["detail"]?[AgentConversationRules.otherProjectDetail]?["projectID"]?.stringValue,
               projectID != entry.project.id, await sessions.allowProject(projectID, session: entry.sessionID)
            {
                reached = projectID
            }
        }
        let reply = await forward()
        if accepted(reply) {
            if case let .description(granted) = grant {
                await ledger.confirmApproval(granted)
            }
            return reply
        }
        await sessions.mutate(approve.sessionID) { e in
            e.approvals[approve.approvalID] = previous
            if let sessionGrant {
                e.runCodeGrants.removeAll { $0 == sessionGrant }
            }
            if let reached {
                e.reachableProjects.remove(reached)
            }
        }
        switch grant {
        case let .description(granted): try? await ledger.withdrawApproval(granted)
        case let .removal(installationID): _ = await ledger.takeRemoval(installationID: installationID, session: approve.sessionID)
        case nil: break
        }
        return reply
    }

    static func spend(entry: AgentSessionTable.Entry, registry: TaskRegistry, covers: (JSONValue) -> Bool) async -> Bool {
        for approvalID in await AgentSessionTable.shared.approvedIDs(entry.sessionID) {
            guard let asked = await requested(approvalID, entry: entry, registry: registry), covers(asked) else { continue }
            if await AgentSessionTable.shared.mutate(entry.sessionID, { e -> Bool in
                guard e.approvals[approvalID] == .approve else { return false }
                e.approvals[approvalID] = nil
                return true
            }) == true {
                return true
            }
        }
        return false
    }

    @discardableResult
    static func recordInLedger(
        _ approve: AgentApproveRequest, entry: AgentSessionTable.Entry, registry: TaskRegistry,
        ledger: ApprovalLedger, asked: JSONValue? = nil,
    ) async throws -> LedgerGrant? {
        let event: JSONValue? = if let asked {
            asked
        } else {
            await requested(approve.approvalID, entry: entry, registry: registry)
        }
        guard let detail = event?["detail"] else { return nil }
        if let changed = detail["descriptionChanged"],
           let kind = changed["kind"]?.stringValue.flatMap(ApprovalDescriptionKind.init(rawValue:)),
           let digest = changed["digest"]?.stringValue
        {
            return try await ledger.recordApproval(digest, kind: kind, project: entry.project.id).map(LedgerGrant.description)
        }
        if let installationID = detail["packageRemoval"]?["installationID"]?.stringValue {
            return await ledger.allowRemoval(installationID: installationID, session: entry.sessionID) ? .removal(installationID: installationID) : nil
        }
        return nil
    }

    @discardableResult
    static func authorize(
        _ run: AgentRunCodeRequest, entry: AgentSessionTable.Entry, registry: TaskRegistry,
        ledger: ApprovalLedger, installRoot: String,
    ) async throws -> AgentRunCode.Identity {
        if entry.asksBeforeScreen, ScreenConsent.usesScreen(run.spec) {
            if run.asRoot == true {
                try await requireLive(entry, registry: registry)
            }
            try await AgentScreenRules.spend(run, entry: entry, registry: registry)
            return run.asRoot == true ? .root : .mobile(preset: nil)
        }
        if run.asRoot == true {
            try await requireLive(entry, registry: registry)
            if entry.mode == .full, await ledger.mode(session: entry.sessionID) == .full {
                return .root
            }
            guard case let .user(approvalID) = run.approval else {
                throw ApelinError(.denied, "running as root needs the user's approval of this call, every time")
            }
            try await spendShellRunApproval(
                run, approvalID: approvalID, key: RunCodeApproval.rootCommandDetail, entry: entry, registry: registry,
                mismatchMessage: "\(approvalID) is not the user's approval of this command as root here",
            )
            return .root
        }
        if !entry.mode.asks {
            return .mobile(preset: nil)
        }
        switch run.approval {
        case .relaxed:
            throw ApelinError(.denied, "this session is in Strict mode")
        case .preset:
            let directory = try AgentRunCode.workingDirectory(run.workingDirectory, project: entry.project.path)
            guard let preset = await AgentRunCode.preset(run.spec, directory: directory, project: entry.project.path, installRoot: installRoot) else {
                throw RunCodeApproval.presetRefusal
            }
            return .mobile(preset: preset)
        case let .user(approvalID):
            try await spendShellRunApproval(
                run, approvalID: approvalID, key: "command", entry: entry, registry: registry,
                wrongToolMessage: "\(approvalID) is not an approval this session requested for shell_run",
                mismatchMessage: "\(approvalID) was given for another command or working directory",
            )
            return .mobile(preset: nil)
        case .session:
            let grant = RunCodeGrant(spec: run.spec, directory: directoryName(run.workingDirectory))
            guard await AgentSessionTable.shared.entry(run.sessionID)?.runCodeGrants.contains(grant) == true else {
                throw ApelinError(.denied, "the app has not approved this command in this directory for the session")
            }
            return .mobile(preset: nil)
        }
    }

    static func spendShellRunApproval(
        _ run: AgentRunCodeRequest, approvalID: String, key: String, requireScreenMarker: Bool = false,
        entry: AgentSessionTable.Entry, registry: TaskRegistry, wrongToolMessage: String? = nil, mismatchMessage: String,
    ) async throws {
        guard let asked = await requested(approvalID, entry: entry, registry: registry),
              asked["tool"]?.stringValue == AgentToolName.shellRun.rawValue
        else { throw ApelinError(.denied, wrongToolMessage ?? mismatchMessage) }
        let markerOK = !requireScreenMarker || asked["detail"]?[ScreenConsent.detailKey]?["operation"]?.stringValue == AppOperation.agentRunCode.rawValue
        guard markerOK, approvedSpec(asked, key: key) == run.spec,
              directoryName(asked["workingDirectory"]?.stringValue) == directoryName(run.workingDirectory)
        else { throw ApelinError(.denied, mismatchMessage) }
        let consumed = await AgentSessionTable.shared.mutate(entry.sessionID) { e -> Bool in
            guard e.approvals[approvalID] == .approve else { return false }
            e.approvals[approvalID] = nil
            return true
        }
        guard consumed == true else { throw ApelinError(.denied, "the app has not approved \(approvalID)") }
    }

    private static func requireLive(_ entry: AgentSessionTable.Entry, registry: TaskRegistry) async throws {
        guard let record = await registry.record(entry.task.taskID), !record.state.isTerminal else {
            throw ApelinError(.denied, "this session has ended; nothing more runs as root for it")
        }
    }

    static func isRootRequest(_ asked: JSONValue?) -> Bool {
        asked?["detail"]?[RunCodeApproval.rootCommandDetail] != nil
    }

    static func approvedSpec(_ asked: JSONValue, key: String = "command") -> RunCodeSpec? {
        guard let command = asked["detail"]?[key], let invocation = try? command.decode(RequestedInvocation.self) else { return nil }
        switch invocation {
        case let .argv(argv): return .argv(argv)
        case let .shell(text): return .script(interpreter: "sh", source: text)
        case let .script(interpreter, source): return .script(interpreter: interpreter, source: source)
        }
    }

    static func directoryName(_ name: String?) -> String {
        name.flatMap { $0.isEmpty ? nil : $0 } ?? "."
    }
}

struct RunCodeGrant: Equatable, Sendable {
    var spec: RunCodeSpec
    var directory: String
}

actor AgentSessionTable {
    static let shared = AgentSessionTable()

    struct Entry: Sendable {
        var sessionID: String
        var task: TaskHandle
        var project: ResolvedProject
        var mode: ApprovalMode
        var asksBeforeScreen = true
        var title: String?
        var createdAt: Date
        var approvals: [String: ApprovalDecision] = [:]
        var runCodeGrants: [RunCodeGrant] = []
        var parentSessionID: String?
        var depth = 0
        var provider: AgentProvider?
        var model: String?
        var reasoningEffort: AgentReasoningEffort?
        var serviceTier: AgentServiceTier?
        var startedTasks: Set<TaskID> = []
        var reachableProjects: Set<String> = []
    }

    private var entries: [String: Entry] = [:]
    private var reservations: [String: Int] = [:]

    func add(_ entry: Entry, releasingReservation: Bool = false) {
        if releasingReservation {
            releaseChild(project: entry.project.id)
        }
        entries[entry.sessionID] = entry
    }

    @discardableResult
    func mutate<T>(_ sessionID: String, _ body: (inout Entry) -> T) -> T? {
        guard var e = entries[sessionID] else { return nil }
        let result = body(&e)
        entries[sessionID] = e
        return result
    }

    func entry(_ sessionID: String) -> Entry? {
        entries[sessionID]
    }

    func entry(task taskID: TaskID) -> Entry? {
        entries.values.first { $0.task.taskID == taskID }
    }

    func setTitle(_ title: String, session: String) {
        entries[session]?.title = title
    }

    func setMode(_ mode: ApprovalMode, session: String) {
        entries[session]?.mode = mode
    }

    func setAsksBeforeScreen(_ asks: Bool, session: String) {
        entries[session]?.asksBeforeScreen = asks
    }

    func setModel(
        provider: AgentProvider?,
        model: String?,
        reasoningEffort: AgentReasoningEffort?,
        serviceTier: AgentServiceTier?,
        session: String,
    ) {
        entries[session]?.provider = provider
        entries[session]?.model = model
        entries[session]?.reasoningEffort = reasoningEffort
        entries[session]?.serviceTier = serviceTier
    }

    func descendantSessionIDs(of parentSessionID: String) -> [String] {
        var visited: Set<String> = [parentSessionID]
        var queue = [parentSessionID]
        var descendants: [String] = []
        while !queue.isEmpty {
            let current = queue.removeFirst()
            for entry in entries.values where entry.parentSessionID == current && visited.insert(entry.sessionID).inserted {
                descendants.append(entry.sessionID)
                queue.append(entry.sessionID)
            }
        }
        return descendants
    }

    func record(_ sessionID: String, approvalID: String, decision: ApprovalDecision?) {
        entries[sessionID]?.approvals[approvalID] = decision
    }

    func approvedIDs(_ sessionID: String) -> [String] {
        (entries[sessionID]?.approvals ?? [:]).filter { $0.value == .approve }.map(\.key).sorted()
    }

    func recordStarted(_ taskID: TaskID, session sessionID: String) {
        entries[sessionID]?.startedTasks.insert(taskID)
    }

    func started(_ taskID: TaskID, session sessionID: String) -> Bool {
        entries[sessionID]?.startedTasks.contains(taskID) == true
    }

    func allowProject(_ projectID: String, session sessionID: String) -> Bool {
        entries[sessionID]?.reachableProjects.insert(projectID).inserted == true
    }

    func mayReach(_ projectID: String, session sessionID: String) -> Bool {
        entries[sessionID]?.reachableProjects.contains(projectID) == true
    }

    func forgetGrants(_ sessionID: String) {
        mutate(sessionID) { $0.approvals = [:]; $0.runCodeGrants = []; $0.reachableProjects = [] }
    }

    func running(project projectID: String, registry: TaskRegistry) async -> [Entry] {
        var result: [Entry] = []
        for entry in entries.values.filter({ $0.project.id == projectID }).sorted(by: { $0.createdAt < $1.createdAt }) {
            if let record = await registry.record(entry.task.taskID), !record.state.isTerminal {
                result.append(entry)
            }
        }
        return result
    }

    func reserveChild(project: String, registry: TaskRegistry) async -> Bool {
        let children = { self.entries.values.filter { $0.project.id == project && $0.parentSessionID != nil } }
        var checked: Set<TaskID> = []
        var running: Set<TaskID> = []
        for child in children() {
            checked.insert(child.task.taskID)
            if let record = await registry.record(child.task.taskID), !record.state.isTerminal {
                running.insert(child.task.taskID)
            }
        }
        let count = children().count { running.contains($0.task.taskID) || !checked.contains($0.task.taskID) }
        guard count + reservations[project, default: 0] < AgentConversations.maximumOpenChildren else { return false }
        reservations[project, default: 0] += 1
        return true
    }

    func releaseChild(project: String) {
        guard let held = reservations[project] else { return }
        reservations[project] = held > 1 ? held - 1 : nil
    }

    func summaries(registry: TaskRegistry, projectID: String? = nil) async -> [AgentSessionSummary] {
        var result: [AgentSessionSummary] = []
        for entry in entries.values.filter({ projectID == nil || $0.project.id == projectID }).sorted(by: { $0.createdAt < $1.createdAt }) {
            let record = await registry.record(entry.task.taskID)
            result.append(AgentSessionSummary(
                sessionID: entry.sessionID, task: entry.task, projectID: entry.project.id,
                projectName: entry.project.isTemporary ? nil : entry.project.name, title: entry.title,
                state: record?.state ?? .interrupted, updatedAt: record?.updatedAt ?? entry.createdAt,
                parentSessionID: entry.parentSessionID,
                provider: entry.provider, model: entry.model,
                reasoningEffort: entry.reasoningEffort, serviceTier: entry.serviceTier,
            ))
        }
        return result
    }
}

/// Root-owned lineage (`agent-sessions/<id>.json`), never read from mobile's `session.json`.
enum AgentSessionLineage {
    struct Record: Codable, Equatable { var parentSessionID: String; var depth: Int }

    static func save(_ record: Record, session sessionID: String, state: URL) {
        if let file = file(sessionID, state: state) {
            try? writePrivateJSON(record, to: file)
        }
    }

    static func load(session sessionID: String, state: URL) -> Record? {
        file(sessionID, state: state).flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONCoding.decode(Record.self, from: $0) }
    }

    private static func file(_ sessionID: String, state: URL) -> URL? {
        UUID(uuidString: sessionID) == nil ? nil
            : state.appendingPathComponent("agent-sessions", isDirectory: true).appendingPathComponent("\(sessionID).json")
    }
}

actor AgentHostRun {
    static let shared = AgentHostRun()
    private var reached: Set<String> = []

    func forwarded(_ open: AgentOpenRequest, sessionID: String, byApp: Bool) -> AgentOpenRequest {
        var open = open
        open.hostRestarted = (byApp && open.sessionID == sessionID && !reached.contains(sessionID)) ? true : nil
        return open
    }

    func messageReached(_ sessionID: String) {
        reached.insert(sessionID)
    }
}

actor AgentOpenTurns {
    static let shared = AgentOpenTurns()
    private struct Waiter { var token: UUID; var continuation: CheckedContinuation<Bool, Never> }
    private var lines: [String: [Waiter]] = [:]

    nonisolated func run<T>(for sessionID: String, _ open: () async throws -> T) async rethrows -> T? {
        guard await begin(sessionID) else { return nil }
        do { let result = try await open(); await end(sessionID); return result }
        catch { await end(sessionID); throw error }
    }

    func waiting(_ sessionID: String) -> Int {
        lines[sessionID]?.count ?? 0
    }

    private func begin(_ sessionID: String) async -> Bool {
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if lines[sessionID] == nil {
                    lines[sessionID] = []
                    continuation.resume(returning: true)
                } else if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    lines[sessionID]?.append(Waiter(token: token, continuation: continuation))
                }
            }
        } onCancel: { Task { await self.leave(sessionID, token) } }
    }

    private func end(_ sessionID: String) {
        guard var line = lines[sessionID] else { return }
        if line.isEmpty {
            lines[sessionID] = nil; return
        }
        let next = line.removeFirst()
        lines[sessionID] = line
        next.continuation.resume(returning: true)
    }

    private func leave(_ sessionID: String, _ token: UUID) {
        guard let index = lines[sessionID]?.firstIndex(where: { $0.token == token }) else { return }
        lines[sessionID]?.remove(at: index).continuation.resume(returning: false)
    }
}
