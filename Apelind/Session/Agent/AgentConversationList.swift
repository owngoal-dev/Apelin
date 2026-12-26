import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Lists and authorizes agent access to both live and registry-stored conversations.
enum AgentConversationList {
    static let maximumStoredSessions = 200

    static func list(
        _ request: AgentListRequest,
        caller: AgentSessionTable.Entry,
        table: AgentSessionTable,
        registry: TaskRegistry,
        home: String,
        state: URL,
    ) async throws -> AgentListResponse {
        let (projects, unreached) = try await scope(request, caller: caller, table: table, home: home)
        let running = await table.summaries(registry: registry)
        let listed = running.filter { $0.projectID.map { projects[$0] != nil } ?? false }
        let stored = await stored(registry: registry, home: home, state: state, live: Set(running.map(\.sessionID)), projects: projects)
        return AgentListResponse(sessions: stored + listed, unreachedProjects: unreached > 0 ? unreached : nil)
    }

    static func mayAttach(_ taskID: TaskID, caller: AgentSessionTable.Entry, table: AgentSessionTable, registry: TaskRegistry, home: String) async throws {
        if let target = await table.entry(task: taskID) {
            let reachable = await table.mayReach(target.project.id, session: caller.sessionID)
            try AgentConversationRules.mayRead(taskID, target: target, caller: caller, reachable: reachable)
            return
        }
        if let project = await storedProject(of: taskID, table: table, registry: registry, home: home) {
            let reachable = await table.mayReach(project.id, session: caller.sessionID)
            try AgentConversationRules.mayReach(project, caller: caller, reachable: reachable)
            return
        }
        try AgentConversationRules.mayRead(taskID, target: nil, caller: caller)
    }

    static func scope(
        _ request: AgentListRequest,
        caller: AgentSessionTable.Entry,
        table: AgentSessionTable,
        home: String,
    ) async throws -> (projects: [String: ResolvedProject], unreached: Int) {
        if request.projectID != nil || request.projectName != nil {
            let named = try AgentProjects.resolve(home: home, projectID: request.projectID, projectName: request.projectName)
            let reachable = await table.mayReach(named.id, session: caller.sessionID)
            try AgentConversationRules.mayReach(named, caller: caller, reachable: reachable)
            return ([named.id: named], 0)
        }
        guard caller.project.isTemporary else { return ([caller.project.id: caller.project], 0) }
        var projects: [String: ResolvedProject] = [:]
        var unreached = 0
        for project in AgentProjects.all(home: home).values {
            let reachable = await table.mayReach(project.id, session: caller.sessionID)
            if (try? AgentConversationRules.mayReach(project, caller: caller, reachable: reachable)) != nil {
                projects[project.id] = project
            } else {
                unreached += 1
            }
        }
        return (projects, unreached)
    }

    static func stored(
        registry: TaskRegistry,
        home: String,
        state: URL,
        live: Set<String>,
        projects: [String: ResolvedProject],
    ) async -> [AgentSessionSummary] {
        guard !projects.isEmpty, let sessions = CanonicalPath.resolve(DataFolder(home: home).sessions.path) else { return [] }
        var newest: [String: TaskRegistry.Record] = [:]
        for record in await registry.records(kind: .agent) {
            guard let session = sessionID(of: record), !live.contains(session) else { continue }
            if let kept = newest[session], record.recencyKey <= kept.recencyKey {
                continue
            }
            newest[session] = record
        }
        let recent = newest.sorted { ($0.value.updatedAt, $0.key) > ($1.value.updatedAt, $1.key) }
        var listed: [AgentSessionSummary] = []
        for (session, record) in recent where listed.count < maximumStoredSessions {
            guard let metadata = storedMetadata(of: session, sessions: sessions), let project = projects[metadata.projectID] else { continue }
            let title = await registry.lastEvent(record.id, kind: "title")?.payload?["text"]?.stringValue
            listed.append(AgentSessionSummary(
                sessionID: session,
                task: TaskHandle(taskID: record.id, kind: record.kind),
                projectID: project.id,
                projectName: project.name,
                title: AgentConversationRules.title(title),
                state: record.state,
                updatedAt: record.updatedAt,
                parentSessionID: AgentSessionLineage.load(session: session, state: state)?.parentSessionID,
                provider: metadata.provider,
                model: metadata.model,
            ))
        }
        return listed.reversed()
    }

    static func storedProject(of taskID: TaskID, table: AgentSessionTable, registry: TaskRegistry, home: String) async -> ResolvedProject? {
        guard let record = await registry.record(taskID), let session = sessionID(of: record),
              await table.entry(session) == nil,
              let sessions = CanonicalPath.resolve(DataFolder(home: home).sessions.path),
              let id = projectID(of: session, sessions: sessions)
        else { return nil }
        let superseded = await registry.records(kind: .agent).contains {
            sessionID(of: $0) == session && $0.recencyKey > record.recencyKey
        }
        guard !superseded else { return nil }
        return try? AgentProjects.resolve(home: home, projectID: id, projectName: nil)
    }

    private static func sessionID(of record: TaskRegistry.Record) -> String? {
        guard record.kind == .agent, record.owner == .agent, let key = record.ownerKey, UUID(uuidString: key) != nil else { return nil }
        return key
    }

    private struct StoredMetadata {
        var projectID: String
        var provider: AgentProvider?
        var model: String?
    }

    private static func projectID(of session: String, sessions: String) -> String? {
        storedMetadata(of: session, sessions: sessions)?.projectID
    }

    private static func storedMetadata(of session: String, sessions: String) -> StoredMetadata? {
        let folder = sessions + "/" + session
        var metadata = stat()
        guard lstat(folder, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              let file = try? AgentProjects.readManifest(folder + "/session.json"),
              let id = file["project"]?["id"]?.stringValue, !id.isEmpty
        else { return nil }
        let provider = file["agentProvider"]?.stringValue.flatMap(AgentProvider.init(rawValue:))
        let model = file["modelID"]?.stringValue ?? storedModel(from: file["provider"])
        return StoredMetadata(projectID: id, provider: provider, model: model?.isEmpty == true ? nil : model)
    }

    private static func storedModel(from provider: JSONValue?) -> String? {
        guard case let .object(fields)? = provider else { return nil }
        for key in ["anthropic", "openAICompatible", "githubCopilot", "stored"] {
            if let model = fields[key]?["model"]?.stringValue, !model.isEmpty {
                return model
            }
        }
        return fields["registered"]?["_0"]?["id"]?.stringValue
    }
}
