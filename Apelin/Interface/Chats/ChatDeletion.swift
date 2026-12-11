import Foundation

/// Confirmation policy for deleting a chat from the sidebar or More menu.
enum ChatDeletion {
    enum Origin { case sidebarRow, moreMenu }
    enum Confirmation: Equatable { case delete, stopAndDelete }

    static func confirmation(for chat: ChatSummary, from origin: Origin) -> Confirmation? {
        if chat.isWorking {
            return .stopAndDelete
        }
        return origin == .moreMenu ? .delete : nil
    }
}
