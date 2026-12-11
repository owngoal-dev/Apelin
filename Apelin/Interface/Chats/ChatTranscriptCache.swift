import ApelinProtocol
import Foundation

/// Caches per-conversation transcripts, updating incrementally via `ChatTranscript.append`
/// and keeping entries only for followed conversations plus the last unfollowed one.
struct ChatTranscriptCache {
    private var entries: [UUID: Entry] = [:]
    private var unfollowed: UUID?

    mutating func transcript(
        of record: ChatRecord, now: Date, isFollowed: (UUID) -> Bool,
        conversationTitle: (String) -> String?, attachment: (AgentAttachment) -> ComposerAttachment?,
    ) -> ChatTranscript {
        let id = record.summary.id
        let sending = (record.sending ?? []).map { Entry.Sent(id: $0.id, text: $0.text, attachments: $0.attachments.map(\.id)) }
        var entry = entries.removeValue(forKey: id)
        let titlesHold = entry?.senderTitles.allSatisfy { conversationTitle($0.key) == $0.value } ?? false
        if titlesHold, let kept = entry, kept.shows(record, sending: sending, now: now) {
            entries[id] = kept
            return kept.transcript
        }
        var built: Entry
        let previousShown: [ChatMessage]?
        if titlesHold, let kept = entry, kept.transcript.eventCount <= record.events.count {
            entry = nil // uniquely owned so `catchUp` mutates rows in place
            built = kept
            previousShown = nil
        } else {
            previousShown = entry?.transcript.messages
            entry = nil
            built = Entry(builtAt: now, sending: sending)
        }
        built.catchUp(with: record, sending: sending, now: now, shown: previousShown, conversationTitle: conversationTitle, attachment: attachment)
        if !isFollowed(id) {
            unfollowed = id
        }
        entries = entries.filter { isFollowed($0.key) || $0.key == unfollowed }
        entries[id] = built
        return built.transcript
    }

    mutating func remove(_ id: UUID) {
        entries.removeValue(forKey: id)
    }

    /// Reuses unchanged `ChatMessage` instances so downstream diffing compares storage instead of text.
    static func reusing(_ shown: [ChatMessage], in rows: [ChatMessage]) -> [ChatMessage] {
        let earlier = Dictionary(shown.map { ($0.id, $0) }) { first, _ in first }
        return rows.map { earlier[$0.id] == $0 ? earlier[$0.id]! : $0 }
    }

    private struct Entry {
        struct Sent: Equatable {
            let id: UUID
            let text: String
            let attachments: [UUID]
        }

        var transcript = ChatTranscript()
        var builtAt: Date
        var sending: [Sent]
        var senderTitles: [String: String?] = [:]

        func shows(_ record: ChatRecord, sending: [Sent], now: Date) -> Bool {
            let wentQuiet = transcript.quietDeadline.map { builtAt < $0 && $0 <= now } ?? false
            return transcript.eventCount == record.events.count && self.sending == sending && !wentQuiet
        }

        mutating func catchUp(
            with record: ChatRecord, sending: [Sent], now: Date, shown: [ChatMessage]? = nil,
            conversationTitle: (String) -> String?, attachment: (AgentAttachment) -> ComposerAttachment?,
        ) {
            let previous = shown ?? transcript.messages
            var looked: [String: String?] = [:]
            transcript.append(
                record.events[transcript.eventCount...], sending: record.sending ?? [],
                conversationTitle: { sessionID in
                    let title = conversationTitle(sessionID)
                    looked.updateValue(title, forKey: sessionID)
                    return title
                },
                now: now, attachment: attachment,
            )
            if !previous.isEmpty {
                transcript.messages = ChatTranscriptCache.reusing(previous, in: transcript.messages)
            }
            senderTitles.merge(looked) { _, latest in latest }
            builtAt = now
            self.sending = sending
        }
    }
}
