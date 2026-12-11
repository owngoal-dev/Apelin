import Foundation

enum SidebarOrder {
    struct Sections: Equatable {
        var pinned: [UUID] = []
        var days: [Day] = []
    }

    struct Day: Equatable {
        var start: Date
        var chats: [UUID]
    }

    static func newestFirst(_ chats: [ChatSummary]) -> [ChatSummary] {
        chats.sorted {
            $0.lastInteraction != $1.lastInteraction
                ? $0.lastInteraction > $1.lastInteraction
                : $0.id.uuidString < $1.id.uuidString
        }
    }

    static func newest(_ chats: [ChatSummary]) -> ChatSummary? {
        newestFirst(chats).first
    }

    static func sections(of chats: [ChatSummary], calendar: Calendar = .current) -> Sections {
        var sections = Sections()
        for chat in newestFirst(chats) {
            let start = calendar.startOfDay(for: chat.lastInteraction)
            if sections.days.last?.start != start {
                sections.days.append(Day(start: start, chats: []))
            }
            if chat.isPinned {
                sections.pinned.append(chat.id)
            } else {
                sections.days[sections.days.count - 1].chats.append(chat.id)
            }
        }
        return sections
    }
}
