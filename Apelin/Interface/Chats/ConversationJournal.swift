import ApelinCore
import ApelinProtocol
import Dog
import Foundation

/// Writes redacted single-line conversation errors to the app journal off the main thread.
enum ConversationJournal {
    private static let queue = DispatchQueue(label: "wiki.qaq.apelin.conversation-journal", qos: .utility)

    static func note(_ events: [TaskEvent], session: String?) {
        for event in events {
            switch event.kind {
            case "error":
                write("Error in session=\(session ?? "-"): \(event.payload?["message"]?.stringValue ?? "no message")")
            case "compactionFinished":
                guard let result = try? event.payload?.decode(AgentCompactionResult.self), result.outcome == .failed else { continue }
                write("Compaction failed in session=\(session ?? "-"): \(result.message ?? "no message")")
            default: continue
            }
        }
    }

    static func compactFailed(_ error: any Error, session: String?) {
        write("Compact could not run in session=\(session ?? "-"): \((error as? ApelinError)?.description ?? error.localizedDescription)")
    }

    static func unreadable(_ name: String, _ error: any Error) {
        write("Saved chat \(name) could not be read and was moved to Chats/Unreadable: \(error)")
    }

    private static func write(_ message: String) {
        queue.async { Dog.shared.join("Conversation", LogText.oneLine(AppJournal.redaction.text(message, limit: 4096)), level: .error) }
    }
}
