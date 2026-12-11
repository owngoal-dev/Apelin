import Foundation

enum ChatRowAction: Equatable {
    case pin, unpin, stop, delete

    static func leadingSwipe(for chat: ChatSummary) -> [ChatRowAction] {
        [chat.isPinned ? .unpin : .pin]
    }

    static func trailingSwipe(for chat: ChatSummary) -> [ChatRowAction] {
        chat.isWorking ? [.delete, .stop] : [.delete]
    }

    static func menu(for chat: ChatSummary) -> [ChatRowAction] {
        (chat.isWorking ? [.stop] : []) + leadingSwipe(for: chat) + [.delete]
    }
}
