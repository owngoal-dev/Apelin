import ApelinCore
import ApelinProtocol
import Foundation

/// Adopts agent-opened or deep-linked sessions into sidebar `ChatRecord` entries.
enum ChatAdoption {
    static func record(opened payload: JSONValue?, parent: ChatRecord, records: [ChatRecord], now: Date = Date()) -> ChatRecord? {
        guard let project = payload?["projectName"]?.stringValue ?? parent.summary.projectName,
              let sessionID = payload?["sessionID"]?.stringValue, UUID(uuidString: sessionID) != nil,
              let task = try? payload?["task"]?.decode(TaskHandle.self), task.kind == .agent
        else { return nil }
        let provider = payload?["provider"]?.stringValue.flatMap(AgentProvider.init(rawValue:)) ?? parent.summary.modelProvider
        let model = payload?["model"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? parent.summary.modelName
        return makeRecord(
            sessionID: sessionID, task: task, project: project,
            title: title(payload?["title"]?.stringValue, prompt: payload?["prompt"]?.stringValue),
            isWorking: true, provider: provider, model: model, records: records, now: now,
        )
    }

    static func record(session: AgentSessionSummary, records: [ChatRecord], now: Date = Date()) -> ChatRecord? {
        guard let parentID = session.parentSessionID, !session.state.isTerminal,
              let parent = records.first(where: { $0.sessionID == parentID }),
              let project = session.projectName ?? parent.summary.projectName
        else { return nil }
        return makeRecord(
            sessionID: session.sessionID, task: session.task, project: project,
            title: title(session.title, prompt: nil), isWorking: false,
            provider: session.provider ?? parent.summary.modelProvider,
            model: session.model ?? parent.summary.modelName,
            records: records, now: now,
        )
    }

    static func record(linked session: AgentSessionSummary, projectName: String, records: [ChatRecord], now: Date = Date()) -> ChatRecord? {
        makeRecord(
            sessionID: session.sessionID, task: session.task, project: projectName,
            title: title(session.title, prompt: nil), isWorking: !session.state.isTerminal,
            provider: session.provider, model: session.model, records: records, now: now,
        )
    }

    private static func makeRecord(
        sessionID: String, task: TaskHandle, project: String, title: String, isWorking: Bool,
        provider: AgentProvider?, model: String?, records: [ChatRecord], now: Date,
    ) -> ChatRecord? {
        guard !records.contains(where: { $0.sessionID == sessionID }) else { return nil }
        return ChatRecord(
            summary: ChatSummary(
                title: title, lastInteraction: now, projectName: project, isWorking: isWorking,
                modelProvider: provider, modelName: model,
            ),
            sessionID: sessionID, task: task,
        )
    }

    static func title(_ title: String?, prompt: String?) -> String {
        for text in [title, prompt] {
            let line = text?.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(80))
            }
        }
        return ""
    }
}
