import Foundation

enum ProjectMenuOrder {
    static let topCount = 5

    struct Split: Equatable {
        var top: [String] = []
        var more: [String] = []
    }

    static func split(_ projects: [String], created: [String: Date], chats: [ChatSummary], open: String?) -> Split {
        var latest = created
        for chat in chats {
            if let name = chat.projectName {
                latest[name] = max(latest[name] ?? .distantPast, chat.lastInteraction)
            }
        }
        let newestFirst = projects.sorted {
            let (left, right) = (latest[$0] ?? .distantPast, latest[$1] ?? .distantPast)
            return left != right ? left > right : $0 < $1
        }
        let newest = Set(newestFirst.prefix(topCount))
        return Split(
            top: newestFirst.filter { newest.contains($0) || $0 == open },
            more: newestFirst.filter { !newest.contains($0) && $0 != open },
        )
    }
}
