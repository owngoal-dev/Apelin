import ApelinCore
import ApelinProtocol
import Foundation

struct ChatRecord: Codable, Sendable {
    var summary: ChatSummary
    var draft = ComposerDraft()
    var sessionID: String?
    var task: TaskHandle?
    /// Append-only (`take`); `ChatTranscriptCache` folds incrementally off `events.count`.
    var events: [TaskEvent] = []
    /// Optimistic in-flight sends kept on disk until echoed, oldest first.
    var sending: [ComposerDraft]?
    /// Tracks a reopened session's history replay so `take` reads past duplicates.
    var replay: SessionReplay?
}

/// Skips a reopened session's history replay while keeping resolutions of waiting approvals (#38) and terminal states.
struct SessionReplay: Codable, Sendable {
    private static let userMessageKinds: Set<String> = ["prompt", "steer"]
    private static let compactionKind = "compactionStarted"

    var cursor = EventSeq.start
    private var messageIDs: Set<UUID> = []
    private var unnamedMessages = 0
    private var compactions: Int?
    private var waitingApprovals: Set<String>?

    init(of events: [TaskEvent]) {
        var waiting: Set<String> = []
        for event in events {
            if Self.userMessageKinds.contains(event.kind) {
                if let id = ChatTranscript.userMessageID(of: event) {
                    messageIDs.insert(id)
                } else {
                    unnamedMessages += 1
                }
            } else if let approval = Self.approvalID(event, kind: "approvalRequested") {
                waiting.insert(approval)
            } else if let approval = Self.approvalID(event, kind: "approvalResolved") {
                waiting.remove(approval)
            }
        }
        (compactions, waitingApprovals) = (events.count { $0.kind == Self.compactionKind }, waiting)
    }

    mutating func resolvesWaitingApproval(_ event: TaskEvent) -> Bool {
        Self.approvalID(event, kind: "approvalResolved").flatMap { waitingApprovals?.remove($0) } != nil
    }

    private static func approvalID(_ event: TaskEvent, kind: String) -> String? {
        event.kind == kind ? event.payload?["approvalID"]?.stringValue : nil
    }

    mutating func replays(_ event: TaskEvent) -> Bool {
        guard !ChatTranscript.endsTask(event) else { return false }
        if event.kind == Self.compactionKind {
            guard let remaining = compactions, remaining > 0 else { return false }
            compactions = remaining - 1
            return true
        }
        guard Self.userMessageKinds.contains(event.kind) else { return true }
        if let id = ChatTranscript.userMessageID(of: event) {
            return messageIDs.remove(id) != nil
        }
        guard unnamedMessages > 0 else { return false }
        unnamedMessages -= 1
        return true
    }
}

extension ChatRecord {
    var isSending: Bool {
        !(sending ?? []).isEmpty
    }

    var cursor: EventSeq {
        replay?.cursor ?? events.last?.seq ?? .start
    }

    mutating func submit(_ message: ComposerDraft, at now: Date = Date()) {
        sending = (sending ?? []) + [message]
        draft = draft.id == message.id ? ComposerDraft() : draft
        summary.lastInteraction = now
        summary.markRead()
    }

    mutating func takeEchoed(by events: [TaskEvent]) -> [(draft: ComposerDraft, event: TaskEvent)] {
        var echoed: [(draft: ComposerDraft, event: TaskEvent)] = []
        for event in events {
            guard let id = ChatTranscript.userMessageID(of: event) else { continue }
            if let index = sending?.firstIndex(where: { $0.id == id }), let draft = sending?.remove(at: index) {
                echoed.append((draft, event))
            }
            if draft.id == id, draft.text == event.payload?["text"]?.stringValue ?? "" {
                draft = ComposerDraft()
            }
        }
        sending = sending?.isEmpty == true ? nil : sending
        return echoed
    }

    mutating func takeBack(_ message: ComposerDraft) -> Bool {
        sending?.removeAll { $0.id == message.id }
        sending = sending?.isEmpty == true ? nil : sending
        guard !events.contains(where: { ChatTranscript.userMessageID(of: $0) == message.id }),
              draft.text.isEmpty, draft.attachments.isEmpty else { return false }
        draft = message
        return true
    }

    mutating func reopen(as task: TaskHandle) {
        guard self.task != task else { return }
        (self.task, replay) = (task, events.isEmpty ? nil : SessionReplay(of: events))
    }

    mutating func take(_ batch: [TaskEvent]) -> [TaskEvent] {
        let fresh = batch.filter { $0.seq > cursor }
        guard var replay else { events += fresh; return fresh }
        var resolved: [TaskEvent] = []
        for (index, event) in fresh.enumerated() {
            if replay.resolvesWaitingApproval(event) {
                resolved.append(event)
            } else if !replay.replays(event) {
                self.replay = nil
                let taken = resolved + fresh[index...]
                events += taken
                return taken
            }
            replay.cursor = event.seq
        }
        self.replay = replay
        events += resolved
        return resolved
    }

    /// Detects a terminal task state swallowed by an older version's replay cursor.
    func missedEnd(of batch: TaskEventBatch, isWorking: Bool) -> EventSeq? {
        guard isWorking, batch.finished, batch.lastSeq > .start, cursor >= batch.lastSeq else { return nil }
        return batch.lastSeq
    }

    @discardableResult
    mutating func takeMissedEnd(_ end: TaskEvent?, at seq: EventSeq) -> Bool {
        summary.isWorking = false
        guard let end, end.seq == seq, ChatTranscript.endsTask(end), events.last != end else { return false }
        replay = nil
        events.append(end)
        return true
    }

    /// Reclaims un-echoed sends on relaunch back into `draft`, preserving a lone message's ID for dedup.
    mutating func reclaimUnsent() {
        _ = takeEchoed(by: events)
        guard let unsent = sending else { return }
        sending = nil
        let parts = (unsent + [draft]).filter { !$0.text.isEmpty || !$0.attachments.isEmpty }
        draft = parts.count == 1 ? parts[0] : ComposerDraft(
            text: parts.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"),
            attachments: parts.flatMap(\.attachments),
        )
    }
}

/// Serial per-file chat persistence; unreadable files are set aside in `Chats/Unreadable/` (#33).
actor ChatStore {
    private let folder: DataFolder
    private var revisions: [UUID: Int] = [:]

    init(folder: DataFolder) {
        self.folder = folder
    }

    private var chatsDirectory: URL {
        folder.root.appendingPathComponent("Chats")
    }

    private var unreadableDirectory: URL {
        chatsDirectory.appendingPathComponent("Unreadable", isDirectory: true)
    }

    struct Loaded {
        var records: [ChatRecord] = []
        var unreadable: [(name: String, error: any Error)] = []
    }

    func load() throws -> Loaded {
        let directory = chatsDirectory
        try folder.makeLevels(to: directory)
        guard let directoryPath = CanonicalPath.resolve(directory.path) else { throw CocoaError(.fileReadNoSuchFile) }
        restoreReadable(in: directory)
        var loaded = Loaded()
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
            guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  let path = CanonicalPath.resolve(url.path), CanonicalPath.isCanonical(path, inside: directoryPath) else { continue }
            // Skip files that cannot open yet (e.g. before first unlock) rather than moving them aside.
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
            do { try loaded.records.append(JSONDecoder().decode(ChatRecord.self, from: data)) }
            catch {
                loaded.unreadable.append((url.lastPathComponent, error))
                setAside(url)
            }
        }
        return loaded
    }

    private func restoreReadable(in directory: URL) {
        let aside = unreadableDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: aside.path) else { return }
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.prefix(36))) else { continue }
            let source = aside.appendingPathComponent(name)
            let destination = directory.appendingPathComponent(id.uuidString + ".json")
            guard !FileManager.default.fileExists(atPath: destination.path),
                  let data = try? Data(contentsOf: source),
                  (try? JSONDecoder().decode(ChatRecord.self, from: data)) != nil else { continue }
            rename(source.path, destination.path)
        }
    }

    private func setAside(_ url: URL) {
        let aside = unreadableDirectory
        guard (try? folder.makeLevels(to: aside)) != nil else { return }
        let stem = url.deletingPathExtension().lastPathComponent + "-\(Int(Date().timeIntervalSince1970))"
        var destination = aside.appendingPathComponent(stem + ".json")
        var attempt = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            attempt += 1
            destination = aside.appendingPathComponent("\(stem)-\(attempt).json")
        }
        rename(url.path, destination.path)
    }

    func save(_ record: ChatRecord, revision: Int) throws {
        let id = record.summary.id
        guard revision > (revisions[id] ?? -1) else { return }
        let directory = chatsDirectory
        try folder.makeLevels(to: directory)
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent(id.uuidString + ".json"), options: .atomic)
        revisions[id] = revision
    }

    func remove(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: chatsDirectory.appendingPathComponent(id.uuidString + ".json")) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        revisions[id] = Int.max
    }
}
