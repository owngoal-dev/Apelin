import ApelinProtocol
import Foundation

/// Unread state policy (#28): marks a non-viewed chat unread on assistant replies, errors,
/// approvals, or non-aborted finishes, and counts resting unread chats per project.
enum ChatUnread {
    static func isReply(_ event: TaskEvent) -> Bool {
        switch event.kind {
        case "message": !(event.payload?["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case "error", "approvalRequested": true
        case "finished": event.payload?["reason"]?.stringValue != "aborted"
        default: false
        }
    }

    static func menuTitle(_ name: String, unread: Int) -> String {
        unread > 0 ? String(localized: "\(name) - \(unread)") : name
    }

    struct Counts: Equatable {
        var general = 0
        var projects: [String: Int] = [:]

        init(_ chats: some Sequence<ChatSummary>) {
            for chat in chats where chat.showsUnread {
                if let name = chat.projectName {
                    projects[name, default: 0] += 1
                } else {
                    general += 1
                }
            }
        }

        func total(of names: some Sequence<String>) -> Int {
            names.reduce(0) { $0 + (projects[$1] ?? 0) }
        }
    }
}

extension ChatSummary {
    var showsUnread: Bool {
        isUnread && !isWorking
    }

    @discardableResult
    mutating func noteReplies(in events: some Sequence<TaskEvent>, isViewed: Bool) -> Bool {
        guard !isUnread, !isViewed, events.contains(where: ChatUnread.isReply) else { return false }
        isUnread = true
        return true
    }

    @discardableResult
    mutating func markRead() -> Bool {
        defer { isUnread = false }
        return isUnread
    }
}
