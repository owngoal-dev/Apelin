import ApelinProtocol
import Foundation
import SPIndicator

@MainActor
enum ChatLinkTarget {
    enum Destination {
        case chat(ChatSummary)
        case newChat(project: String?, draft: String? = nil)
    }

    static func resolve(_ link: ApelinLink, in runtime: ChatRuntime) async -> Destination? {
        switch link {
        case .app, .unknown, .importRepository, .invalidImport: nil
        case let .conversation(id): await conversation(id, in: runtime).map(Destination.chat)
        case let .project(id): await project(id, in: runtime)
        case let .chat(prompt): .newChat(project: nil, draft: prompt)
        }
    }

    static func reportUnresolved(_ link: ApelinLink) {
        let title = switch link {
        case .conversation: String(localized: "Conversation Not Found")
        case .project: String(localized: "Project Not Found")
        case .app, .chat, .importRepository, .invalidImport, .unknown: String(localized: "Link Not Recognized")
        }
        SPIndicator.present(title: title, preset: .error, haptic: .error)
    }

    private static func conversation(_ id: String, in runtime: ChatRuntime) async -> ChatSummary? {
        if let summary = summary(for: id, in: runtime) {
            return summary
        }
        guard let sessions = try? await ApelinService.app.agentList().sessions,
              let session = sessions.first(where: { sameID($0.sessionID, id) }) else { return nil }
        if let summary = summary(for: id, in: runtime) {
            return summary
        }
        var record = ChatAdoption.record(session: session, records: Array(runtime.records.values))
        if record == nil, let projectID = session.projectID, let project = await findProject(projectID) {
            record = ChatAdoption.record(linked: session, projectName: project.name, records: Array(runtime.records.values))
        }
        return record.flatMap(runtime.adoptLinked)
    }

    private static func project(_ id: String, in runtime: ChatRuntime) async -> Destination? {
        guard let project = await findProject(id) else { return nil }
        let latest = SidebarOrder.newest(runtime.records.values.map(\.summary).filter { $0.projectName == project.name })
        return latest.map(Destination.chat) ?? .newChat(project: project.name)
    }

    private static func findProject(_ id: String) async -> ProjectSummary? {
        guard let projects = try? await ProjectSummary.load() else { return nil }
        return projects.first { $0.projectID.map { sameID($0, id) } ?? false } ?? projects.first { $0.name == id }
    }

    private static func summary(for id: String, in runtime: ChatRuntime) -> ChatSummary? {
        runtime.records.values.first { $0.sessionID.map { sameID($0, id) } ?? false }?.summary
            ?? UUID(uuidString: id).flatMap { runtime.records[$0]?.summary }
    }

    private static func sameID(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || (UUID(uuidString: lhs) != nil && UUID(uuidString: lhs) == UUID(uuidString: rhs))
    }
}
