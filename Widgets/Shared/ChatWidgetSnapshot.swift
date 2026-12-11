#if os(iOS) && canImport(ActivityKit)
    import ActivityKit
#endif
import Foundation

/// Pre-rendered chat snapshot shared between the app, widgets, and Live Activity (no dates, so streamed text never triggers reloads).
struct ChatWidgetSnapshot: Codable, Hashable, Sendable {
    struct Chat: Codable, Hashable, Sendable, Identifiable {
        enum Status: String, Codable, Hashable, Sendable {
            case working, waiting, done, failed
        }

        var id, title: String
        var project: String?
        var status: Status
        var approvalTool: String?

        var link: URL {
            ApelinLink.conversation(id).url
        }
    }

    var chats: [Chat] = []
    var totalCount = 0, workingCount = 0, waitingCount = 0

    static let empty = ChatWidgetSnapshot()
    static let listLimit = 8, activityLimit = 4

    init(chats: [(chat: Chat, updated: Date)], limit: Int = listLimit) {
        let ordered = chats.sorted { lhs, rhs in
            let (left, right) = (Self.rank(lhs.chat.status), Self.rank(rhs.chat.status))
            return left != right ? left < right : lhs.updated != rhs.updated ? lhs.updated > rhs.updated : lhs.chat.id < rhs.chat.id
        }
        self.chats = ordered.prefix(max(0, limit)).map(\.chat)
        totalCount = chats.count
        workingCount = chats.count { $0.chat.status == .working }
        waitingCount = chats.count { $0.chat.status == .waiting }
    }

    init() {}

    var inProgress: ChatWidgetSnapshot {
        var activity = self
        activity.chats = Array(chats.filter { $0.status == .working || $0.status == .waiting }.prefix(Self.activityLimit))
        activity.totalCount = workingCount + waitingCount
        return activity
    }

    var mostUrgent: Chat? {
        chats.first
    }

    private static func rank(_ status: Chat.Status) -> Int {
        switch status {
        case .waiting: 0
        case .working: 1
        case .done, .failed: 2
        }
    }
}

enum ChatWidgetStore {
    static let appGroup = "group.wiki.qaq.apelin"
    static let widgetKind = "wiki.qaq.apelin.chats"

    static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appendingPathComponent("Widgets/chats.json")
    }

    static func read() -> ChatWidgetSnapshot {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(ChatWidgetSnapshot.self, from: data)
        else { return .empty }
        return snapshot
    }

    @discardableResult
    static func write(_ snapshot: ChatWidgetSnapshot) throws -> Bool {
        guard let url = fileURL else { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        return true
    }
}

#if os(iOS) && canImport(ActivityKit)
    @available(iOS 16.2, *)
    struct ChatActivityAttributes: ActivityAttributes {
        typealias ContentState = ChatWidgetSnapshot
    }
#endif
