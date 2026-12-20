import ApelinCore
import ApelinProtocol
import Darwin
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

/// Lightweight per-chat metadata cached in `Chats/index.json` so app launch does not decode every history file.
struct ChatIndexEntry: Codable, Sendable, Equatable {
    static let currentVersion = 1
    static let maximumPreviewCharacters = 600

    var mtime: TimeInterval
    var size: Int64
    var summary: ChatSummary
    var sessionID: String?
    var hasEvents: Bool
    var hasSending: Bool
    var isUntouched: Bool
    var previewText: String
    var widgetFailed: Bool
    var widgetWaitingTool: String?

    static func make(from record: ChatRecord, mtime: TimeInterval, size: Int64) -> ChatIndexEntry {
        let untouched = record.events.isEmpty && record.sessionID == nil && record.task == nil
            && record.sending == nil && record.draft.text.isEmpty && record.draft.attachments.isEmpty
            && !record.summary.isPinned && record.summary.isNamedByReader != true
        let widget = Self.widgetSummary(of: record.events)
        return ChatIndexEntry(
            mtime: mtime,
            size: size,
            summary: record.summary,
            sessionID: record.sessionID,
            hasEvents: !record.events.isEmpty,
            hasSending: !(record.sending ?? []).isEmpty,
            isUntouched: untouched,
            previewText: Self.previewText(of: record),
            widgetFailed: widget.failed,
            widgetWaitingTool: widget.waitingTool,
        )
    }

    static func previewText(of record: ChatRecord) -> String {
        var chunks: [String] = []
        var remaining = maximumPreviewCharacters
        // Walk from newest events backwards so recent context is searchable first.
        for event in record.events.reversed() where remaining > 0 {
            let text: String? = switch event.kind {
            case "prompt", "steer", "message":
                event.payload?["text"]?.stringValue
            default:
                nil
            }
            guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            let slice = raw.count > remaining ? String(raw.prefix(remaining)) : raw
            chunks.append(slice)
            remaining -= slice.count + 1
        }
        return chunks.reversed().joined(separator: " ")
    }

    static func widgetSummary(of events: [TaskEvent]) -> (failed: Bool, waitingTool: String?) {
        var waiting: [(id: String, tool: String)] = []
        var turnOpen = false, failed = false
        for event in events {
            let payload = event.payload
            switch event.kind {
            case "prompt", "steer", "messageStarted":
                (turnOpen, failed) = (true, false)
            case "approvalRequested":
                if let id = payload?["approvalID"]?.stringValue {
                    let tool = payload?["tool"]?.stringValue ?? ""
                    waiting.append((id, AgentToolName.canonical(tool)?.rawValue ?? tool))
                }
            case "approvalResolved":
                let id = payload?["approvalID"]?.stringValue
                waiting.removeAll { $0.id == id }
            case "finished", TaskEvent.stateKind:
                if event.kind == "finished" {
                    failed = payload?["reason"]?.stringValue == "failed"
                } else {
                    guard let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), state.isTerminal else { continue }
                    failed = failed || (turnOpen && (state == .failed || state == .interrupted))
                }
                turnOpen = false
                waiting.removeAll()
            default:
                break
            }
        }
        return (failed, waiting.last?.tool)
    }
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

/// Per-file chat persistence with a regeneratable summary index (`Chats/index.json`) and unreadable-file quarantine (#33).
actor ChatStore {
    private struct IndexFile: Codable {
        var version: Int
        var entries: [String: ChatIndexEntry]
    }

    private enum DecodedFile: Sendable {
        case record(UUID, ChatRecord, TimeInterval, Int64)
        case unreadable(UUID, URL, String, any Error)
        case skipped
    }

    private let folder: DataFolder
    private var revisions: [UUID: Int] = [:]
    private var mutationEpoch: UInt64 = 0
    private var indexCache: [String: ChatIndexEntry] = [:]
    private var indexLoaded = false
    private static let decodeConcurrency = 6

    init(folder: DataFolder) {
        self.folder = folder
    }

    private var chatsDirectory: URL {
        folder.root.appendingPathComponent("Chats")
    }

    private var unreadableDirectory: URL {
        chatsDirectory.appendingPathComponent("Unreadable", isDirectory: true)
    }

    private var indexURL: URL {
        chatsDirectory.appendingPathComponent("index.json")
    }

    struct Loaded {
        var records: [ChatRecord] = []
        var unreadable: [(name: String, error: any Error)] = []
    }

    struct LaunchLoaded {
        var records: [ChatRecord] = []
        var deferredIDs: Set<UUID> = []
        var indexEntries: [UUID: ChatIndexEntry] = [:]
        var unreadable: [(name: String, error: any Error)] = []
    }

    func load() async throws -> Loaded {
        let directory = chatsDirectory
        try folder.makeLevels(to: directory)
        guard let directoryPath = CanonicalPath.resolve(directory.path) else { throw CocoaError(.fileReadNoSuchFile) }
        restoreReadable(in: directory)
        let candidates = candidateFiles(in: directory, directoryPath: directoryPath)
        let revisionsBefore = revisions
        let epochBefore = mutationEpoch
        let decoded = await Self.decodeConcurrently(candidates)
        var loaded = Loaded()
        var freshIndex: [String: ChatIndexEntry] = [:]
        for outcome in decoded {
            switch outcome {
            case let .record(id, record, mtime, size):
                guard revisions[id] != Int.max else { continue }
                loaded.records.append(record)
                let key = id.uuidString
                if revisions[id] != revisionsBefore[id] {
                    if let current = indexCache[key] {
                        freshIndex[key] = current
                    }
                } else {
                    freshIndex[key] = ChatIndexEntry.make(from: record, mtime: mtime, size: size)
                }
            case let .unreadable(id, url, name, error):
                guard revisions[id] != Int.max, revisions[id] == revisionsBefore[id] else { continue }
                loaded.unreadable.append((name, error))
                setAside(url)
            case .skipped:
                break
            }
        }
        if mutationEpoch != epochBefore {
            for (id, rev) in revisions where rev != Int.max && rev != revisionsBefore[id] {
                let key = id.uuidString
                if let current = indexCache[key] {
                    freshIndex[key] = current
                }
            }
        }
        indexCache = freshIndex
        indexLoaded = true
        persistIndex()
        return loaded
    }

    /// Fast launch loader: serves cached index metadata for inactive chats and decodes only `selected` and changed files.
    func loadForLaunch(selected: UUID?) async throws -> LaunchLoaded {
        let directory = chatsDirectory
        try folder.makeLevels(to: directory)
        guard let directoryPath = CanonicalPath.resolve(directory.path) else { throw CocoaError(.fileReadNoSuchFile) }
        restoreReadable(in: directory)
        let existingIndex = readIndex()
        let candidates = candidateFiles(in: directory, directoryPath: directoryPath)

        var result = LaunchLoaded()
        var toDecode: [(id: UUID, url: URL, path: String, mtime: TimeInterval, size: Int64)] = []
        var nextIndex: [String: ChatIndexEntry] = [:]
        var indexDirty = false

        for item in candidates {
            guard revisions[item.id] != Int.max else { continue }
            let key = item.id.uuidString
            if item.id != selected,
               let cached = existingIndex[key],
               cached.mtime == item.mtime,
               cached.size == item.size,
               !cached.hasSending
            {
                let stub = ChatRecord(summary: cached.summary, sessionID: cached.sessionID)
                result.records.append(stub)
                result.deferredIDs.insert(item.id)
                result.indexEntries[item.id] = cached
                nextIndex[key] = cached
            } else {
                toDecode.append(item)
            }
        }

        if !toDecode.isEmpty {
            let revisionsBefore = revisions
            let epochBefore = mutationEpoch
            let decoded = await Self.decodeConcurrently(toDecode)
            for outcome in decoded {
                switch outcome {
                case let .record(id, record, mtime, size):
                    guard revisions[id] != Int.max else { continue }
                    let key = id.uuidString
                    let entry: ChatIndexEntry
                    if revisions[id] != revisionsBefore[id], let current = indexCache[key] {
                        entry = current
                    } else {
                        entry = ChatIndexEntry.make(from: record, mtime: mtime, size: size)
                    }
                    result.records.append(record)
                    result.indexEntries[id] = entry
                    if existingIndex[key] != entry {
                        indexDirty = true
                    }
                    if revisions[id] == revisionsBefore[id] {
                        nextIndex[key] = entry
                    } else if let current = indexCache[key] {
                        nextIndex[key] = current
                    }
                case let .unreadable(id, url, name, error):
                    guard revisions[id] != Int.max, revisions[id] == revisionsBefore[id] else { continue }
                    result.unreadable.append((name, error))
                    setAside(url)
                    indexDirty = true
                case .skipped:
                    break
                }
            }
            if mutationEpoch != epochBefore {
                let removedIDs = Set(revisions.compactMap { $0.value == Int.max ? $0.key : nil })
                if !removedIDs.isEmpty {
                    result.records.removeAll { removedIDs.contains($0.summary.id) }
                    for id in removedIDs {
                        result.deferredIDs.remove(id)
                        result.indexEntries.removeValue(forKey: id)
                        if nextIndex.removeValue(forKey: id.uuidString) != nil {
                            indexDirty = true
                        }
                    }
                }
                for (id, rev) in revisions where rev != Int.max && rev != revisionsBefore[id] {
                    let key = id.uuidString
                    if let current = indexCache[key] {
                        if nextIndex[key] != current {
                            nextIndex[key] = current
                            indexDirty = true
                        }
                        if result.indexEntries[id] != nil {
                            result.indexEntries[id] = current
                        }
                    }
                }
            }
        }

        if nextIndex.count != existingIndex.count {
            indexDirty = true
        }
        indexCache = nextIndex
        indexLoaded = true
        if indexDirty {
            persistIndex()
        }
        return result
    }

    func loadRecord(_ id: UUID) throws -> ChatRecord? {
        let directory = chatsDirectory
        guard let directoryPath = CanonicalPath.resolve(directory.path) else { return nil }
        let url = directory.appendingPathComponent(id.uuidString + ".json")
        guard let path = CanonicalPath.resolve(url.path), CanonicalPath.isCanonical(path, inside: directoryPath),
              let stamp = Self.fileStamp(at: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let record = try JSONDecoder().decode(ChatRecord.self, from: data)
        if indexLoaded {
            indexCache[id.uuidString] = ChatIndexEntry.make(from: record, mtime: stamp.mtime, size: stamp.size)
            persistIndex()
        }
        return record
    }

    private func candidateFiles(in directory: URL, directoryPath: String) -> [(id: UUID, url: URL, path: String, mtime: TimeInterval, size: Int64)] {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        var items: [(UUID, URL, String, TimeInterval, Int64)] = []
        for url in urls where url.pathExtension == "json" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let path = CanonicalPath.resolve(url.path), CanonicalPath.isCanonical(path, inside: directoryPath),
                  let stamp = Self.fileStamp(at: path) else { continue }
            items.append((id, url, path, stamp.mtime, stamp.size))
        }
        return items
    }

    private static func decodeConcurrently(_ items: [(id: UUID, url: URL, path: String, mtime: TimeInterval, size: Int64)]) async -> [DecodedFile] {
        guard items.count > 1 else {
            return items.map(decodeOne)
        }
        return await withTaskGroup(of: DecodedFile.self) { group in
            var results: [DecodedFile] = []
            results.reserveCapacity(items.count)
            var next = 0
            let limit = min(decodeConcurrency, items.count)
            while next < limit {
                let item = items[next]
                next += 1
                group.addTask { Self.decodeOne(item) }
            }
            while let outcome = await group.next() {
                results.append(outcome)
                if next < items.count {
                    let item = items[next]
                    next += 1
                    group.addTask { Self.decodeOne(item) }
                }
            }
            return results
        }
    }

    private static func decodeOne(_ item: (id: UUID, url: URL, path: String, mtime: TimeInterval, size: Int64)) -> DecodedFile {
        // Skip files that cannot open yet (e.g. before first unlock) rather than moving them aside.
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: item.path)) else { return .skipped }
        do {
            let record = try JSONDecoder().decode(ChatRecord.self, from: data)
            return .record(item.id, record, item.mtime, item.size)
        } catch {
            return .unreadable(item.id, item.url, item.url.lastPathComponent, error)
        }
    }

    private static func fileStamp(at path: String) -> (mtime: TimeInterval, size: Int64)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (mtime, Int64(info.st_size))
    }

    private func readIndex() -> [String: ChatIndexEntry] {
        let url = indexURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        do {
            let data = try Data(contentsOf: url)
            let file = try JSONDecoder().decode(IndexFile.self, from: data)
            guard file.version == ChatIndexEntry.currentVersion else { return [:] }
            return file.entries
        } catch {
            // Regeneratable cache index: discard a stale or corrupt index and fall back to decoding chat files.
            try? FileManager.default.removeItem(at: url)
            return [:]
        }
    }

    private func persistIndex() {
        let file = IndexFile(version: ChatIndexEntry.currentVersion, entries: indexCache)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: indexURL, options: .atomic)
        }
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
        let target = directory.appendingPathComponent(id.uuidString + ".json")
        try JSONEncoder().encode(record).write(to: target, options: .atomic)
        revisions[id] = revision
        mutationEpoch &+= 1
        if let stamp = Self.fileStamp(at: target.path) {
            if !indexLoaded {
                indexCache = readIndex()
                indexLoaded = true
            }
            indexCache[id.uuidString] = ChatIndexEntry.make(from: record, mtime: stamp.mtime, size: stamp.size)
            persistIndex()
        }
    }

    func remove(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: chatsDirectory.appendingPathComponent(id.uuidString + ".json")) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        revisions[id] = Int.max
        mutationEpoch &+= 1
        if indexLoaded || FileManager.default.fileExists(atPath: indexURL.path) {
            if !indexLoaded {
                indexCache = readIndex()
                indexLoaded = true
            }
            if indexCache.removeValue(forKey: id.uuidString) != nil {
                persistIndex()
            }
        }
    }
}
