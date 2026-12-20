import ApelinCore
import ApelinProtocol
import Foundation

/// Persists task records and numbered JSONL event logs under `<state>/tasks/` and serves long-poll attaches.
actor TaskRegistry {
    struct Record: Codable {
        var id: TaskID
        var kind: TaskKind
        var state: TaskState
        var createdAt: Date
        var updatedAt: Date
        var lastSeq: EventSeq
        var owner: WorkerRole?
        var ownerKey: String?
        var cancelRequested: Bool
        var resume: JSONValue?

        var recencyKey: (Date, UInt64, String) {
            (createdAt, lastSeq.rawValue, id.rawValue)
        }
    }

    static let maximumWaitMilliseconds = 60000
    static let unreadableKind = "unreadable"

    private let directory: URL
    private var records: [TaskID: Record] = [:]
    private var events: [TaskID: [TaskEvent]] = [:]
    private var waiters: [TaskID: [UUID: CheckedContinuation<Void, Never>]] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    @discardableResult
    func load() -> [Record] {
        var unfinished: [Record] = []
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let decoder = JSONCoding.decoder()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), var record = try? decoder.decode(Record.self, from: data) else { continue }
            if record.state.isTerminal {
                records[record.id] = record
                events.removeValue(forKey: record.id)
                continue
            }
            let (replay, _) = readEvents(record.id)
            if let last = replay.last, last.time > record.updatedAt {
                record.updatedAt = last.time
            }
            record.lastSeq = replay.last?.seq ?? .start
            // Advance non-terminal record from event log (events write before record updates).
            var moved = false
            if let state = replay.last(where: { $0.kind == TaskEvent.stateKind }).flatMap(Self.state(of:)), state != record.state {
                record.state = state
                moved = true
            }
            records[record.id] = record
            events[record.id] = replay
            if moved {
                persist(record.id)
            }
            if !record.state.isTerminal {
                unfinished.append(record)
            }
        }
        dropSupersededAgentTasks()
        return unfinished.sorted { $0.createdAt < $1.createdAt }
    }

    func interrupt(_ id: TaskID, message: String = "The background service stopped while this task was running. Start the task again.") {
        finish(id, .interrupted, message: message)
    }

    func setResume(_ id: TaskID, _ value: JSONValue?) {
        guard var record = records[id], !record.state.isTerminal else { return }
        record.resume = value
        records[id] = record
        persist(id)
    }

    func create(kind: TaskKind, owner: WorkerRole?, ownerKey: String? = nil) -> TaskHandle {
        let now = Date()
        let id = TaskID.make()
        records[id] = Record(
            id: id, kind: kind, state: .running, createdAt: now, updatedAt: now, lastSeq: .start,
            owner: owner, ownerKey: ownerKey, cancelRequested: false, resume: nil,
        )
        events[id] = []
        persist(id)
        if kind == .agent, let ownerKey {
            dropSupersededAgentTasks(of: ownerKey)
        }
        return TaskHandle(taskID: id, kind: kind)
    }

    func record(_ id: TaskID) -> Record? {
        records[id]
    }

    @discardableResult
    func append(_ id: TaskID, kind: String, payload: JSONValue?) -> TaskEvent? {
        guard var record = records[id], !record.state.isTerminal else { return nil }
        let event = TaskEvent(seq: record.lastSeq.next, kind: kind, payload: payload)
        record.lastSeq = event.seq
        record.updatedAt = event.time
        let moved: Bool
        if let state = Self.state(of: event), state != record.state {
            record.state = state
            moved = true
        } else {
            moved = false
        }
        records[id] = record
        events[id, default: []].append(event)
        appendEventToDisk(id, event)
        if moved {
            persist(id)
        }
        waiters.removeValue(forKey: id)?.values.forEach { $0.resume() }
        return event
    }

    func finish(_ id: TaskID, _ state: TaskState, message: String? = nil) {
        var payload: [String: JSONValue] = ["state": .string(state.rawValue)]
        if let message {
            payload["message"] = .string(message)
        }
        append(id, kind: TaskEvent.stateKind, payload: .object(payload))
    }

    func attach(_ id: TaskID, as operation: AppOperation, afterSeq: EventSeq, waitMilliseconds: Int) async throws -> TaskEventBatch {
        guard let record = records[id] else { throw ApelinError(.notFound, "This task could not be found.") }
        guard record.kind.attachOperation == operation else {
            throw ApelinError(.badRequest, "task \(id) is read with \(record.kind.attachOperation.rawValue)")
        }
        if !record.state.isTerminal, waitMilliseconds > 0, pending(id, afterSeq).isEmpty {
            let wait = min(waitMilliseconds, Self.maximumWaitMilliseconds)
            let token = UUID()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[id, default: [:]][token] = continuation
                Task {
                    do { try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000) } catch { return }
                    self.timeOut(id, token)
                }
            }
        }
        _ = ensureEventsLoaded(id)
        let current = records[id] ?? record
        let batch = pending(id, afterSeq)
        let last = batch.last?.seq ?? max(afterSeq, .start)
        return TaskEventBatch(taskID: id, events: batch, state: current.state, lastSeq: last, finished: current.state.isTerminal && last >= current.lastSeq)
    }

    func lastEvent(_ id: TaskID, kind: String, field: String? = nil, equals value: String? = nil) -> TaskEvent? {
        ensureEventsLoaded(id).last { $0.kind == kind && (field == nil || $0.payload?[field!]?.stringValue == value) }
    }

    func records(kind: TaskKind) -> [Record] {
        records.values.filter { $0.kind == kind }
    }

    func requestCancel(_ id: TaskID) throws -> Record {
        guard var record = records[id] else { throw ApelinError(.notFound, "This task could not be found.") }
        guard !record.state.isTerminal else { return record }
        record.cancelRequested = true
        records[id] = record
        persist(id)
        return record
    }

    func ownerExited(role: WorkerRole, key: String?) {
        for r in records.values where r.owner == role && r.ownerKey == key && !r.state.isTerminal {
            finish(r.id, r.cancelRequested ? .cancelled : .failed, message: "The background process for this task stopped.")
        }
    }

    func hasActiveTask(owner role: WorkerRole, key: String?) -> Bool {
        records.values.contains { $0.owner == role && $0.ownerKey == key && !$0.state.isTerminal }
    }

    var activeCount: Int {
        records.values.count { !$0.state.isTerminal }
    }

    var activeByKind: [String: Int] {
        records.values.filter { !$0.state.isTerminal }.reduce(into: [:]) { $0[$1.kind.rawValue, default: 0] += 1 }
    }

    static func state(of event: TaskEvent) -> TaskState? {
        event.kind == TaskEvent.stateKind ? event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)) : nil
    }

    static func isFinalState(_ event: TaskEvent) -> Bool {
        state(of: event)?.isTerminal == true
    }

    // MARK: Private

    private func dropSupersededAgentTasks(of session: String? = nil) {
        var bySession: [String: [Record]] = [:]
        for r in records.values where r.kind == .agent {
            if let key = r.ownerKey, session == nil || key == session {
                bySession[key, default: []].append(r)
            }
        }
        for tasks in bySession.values where tasks.count > 1 {
            let newest = tasks.max { $0.recencyKey < $1.recencyKey }
            for r in tasks where r.id != newest?.id && r.state.isTerminal {
                records.removeValue(forKey: r.id)
                events.removeValue(forKey: r.id)
                unlink(eventsURL(r.id).path)
                unlink(recordURL(r.id).path)
            }
        }
    }

    @discardableResult
    private func ensureEventsLoaded(_ id: TaskID) -> [TaskEvent] {
        if let cached = events[id] {
            return cached
        }
        guard var record = records[id] else { return [] }
        var (replay, trailing) = readEvents(id)
        if let last = replay.last, last.time > record.updatedAt {
            record.updatedAt = last.time
        }
        let closed = record.state.isTerminal && !replay.contains(where: Self.isFinalState)
        if closed {
            replay += closingEvents(record, after: replay, skipped: trailing)
        }
        record.lastSeq = replay.last?.seq ?? .start
        records[id] = record
        events[id] = replay
        if closed {
            persist(id)
        }
        return replay
    }

    private func pending(_ id: TaskID, _ afterSeq: EventSeq) -> [TaskEvent] {
        let all = ensureEventsLoaded(id)
        return Array(all[Int(min(UInt64(all.count), afterSeq.rawValue))...].prefix(1000))
    }

    private func timeOut(_ id: TaskID, _ token: UUID) {
        waiters[id]?.removeValue(forKey: token)?.resume()
    }

    private func recordURL(_ id: TaskID) -> URL {
        directory.appendingPathComponent("\(id.rawValue).json")
    }

    private func eventsURL(_ id: TaskID) -> URL {
        directory.appendingPathComponent("\(id.rawValue).events.jsonl")
    }

    private func persist(_ id: TaskID) {
        if let record = records[id], let data = try? JSONCoding.encode(record) {
            try? data.write(to: recordURL(id), options: .atomic)
        }
    }

    private func appendEventToDisk(_ id: TaskID, _ event: TaskEvent) {
        guard var line = try? JSONCoding.encode(event) else { return }
        line.append(0x0A)
        let url = eventsURL(id)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(line); try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }

    private func closingEvents(_ record: Record, after replay: [TaskEvent], skipped: UInt64) -> [TaskEvent] {
        var seq = UInt64(replay.count)
        var closing = (0 ..< skipped).map { _ -> TaskEvent in seq += 1; return Self.unreadable(EventSeq(seq), time: record.updatedAt) }
        let state = TaskEvent(
            seq: EventSeq(seq + 1), kind: TaskEvent.stateKind, time: record.updatedAt,
            payload: .object(["state": .string(record.state.rawValue), "message": .string("The task ended, but its final details could not be read.")]),
        )
        appendEventToDisk(record.id, state)
        closing.append(state)
        return closing
    }

    private static func unreadable(_ seq: EventSeq, time: Date) -> TaskEvent {
        TaskEvent(seq: seq, kind: unreadableKind, time: time, payload: .object(["message": .string("this line of the task's log could not be read")]))
    }

    /// Reads 1…n events contiguously: truncates torn trailing fragments, fills unreadable whole lines with `unreadable` placeholders.
    private func readEvents(_ id: TaskID) -> (events: [TaskEvent], skipped: UInt64) {
        let url = eventsURL(id)
        guard let data = try? Data(contentsOf: url) else { return ([], 0) }
        let decoder = JSONCoding.decoder()
        var result: [TaskEvent] = []
        var skipped: UInt64 = 0
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 0x0A)
            let expected = UInt64(result.count + 1)
            let event = try? decoder.decode(TaskEvent.self, from: Data(data[start ..< (newline ?? data.endIndex)]))
            if let event, event.seq.rawValue >= expected, event.seq.rawValue - expected <= skipped {
                while UInt64(result.count + 1) < event.seq.rawValue {
                    result.append(Self.unreadable(EventSeq(UInt64(result.count + 1)), time: event.time))
                }
                result.append(event)
                skipped = 0
                if newline == nil, let handle = try? FileHandle(forWritingTo: url) {
                    handle.seekToEndOfFile(); handle.write(Data([0x0A])); try? handle.close()
                }
            } else if newline == nil {
                truncate(url.path, off_t(start - data.startIndex))
            } else if (event?.seq.rawValue ?? .max) > expected {
                skipped += 1
            }
            guard let newline else { break }
            start = data.index(after: newline)
        }
        return (result, skipped)
    }
}

final class TaskEventFeed<Item: Sendable>: Sendable {
    private let continuation: AsyncStream<Item>.Continuation

    init(_ apply: @escaping @Sendable (Item) async -> Void) {
        let (stream, continuation) = AsyncStream<Item>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        Task { for await item in stream {
            await apply(item)
        } }
    }

    func send(_ item: Item) {
        continuation.yield(item)
    }

    deinit { continuation.finish() }
}
