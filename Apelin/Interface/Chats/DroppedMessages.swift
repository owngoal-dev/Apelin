import ApelinProtocol
import Foundation

/// Restores `queueDropped` messages ahead of any text typed since, preserving `draft.id`.
enum DroppedMessages {
    struct Returned {
        var draft: ComposerDraft
        var messages: Int
        var attachmentsLeftOut: Int
    }

    static func returning(
        _ ids: Set<UUID>, from events: [TaskEvent], to draft: ComposerDraft,
        attachment: (AgentAttachment) -> ComposerAttachment?,
    ) -> Returned? {
        var remaining = ids
        var parts: [ComposerDraft] = []
        var leftOut = 0
        for event in events where event.kind == "queued" {
            guard let id = ChatTranscript.userMessageID(of: event), remaining.remove(id) != nil else { continue }
            let saved = ChatTranscript.attachments(in: event.payload?["attachments"])
            let files = ComposerAttachment.merging(saved, read: attachment)
            leftOut += AgentPromptRequest.attachmentCount(saved.map(\.video)) - files.count
            parts.append(ComposerDraft(text: event.payload?["text"]?.stringValue ?? "", attachments: files))
        }
        guard !parts.isEmpty else { return nil }
        parts.append(draft)
        var merged = draft
        merged.text = parts.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        merged.attachments = parts.flatMap(\.attachments)
        return Returned(draft: merged, messages: parts.count - 1, attachmentsLeftOut: leftOut)
    }
}
