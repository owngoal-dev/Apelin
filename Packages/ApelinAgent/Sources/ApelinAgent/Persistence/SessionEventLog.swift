import enum ApelinProtocol.AgentProvider
import Foundation
import KWWKAI

enum SessionStoreError: Error, Equatable, LocalizedError {
    case invalidSessionID(String)
    case corrupt(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case let .invalidSessionID(id): "'\(id)' is not a session id"
        case let .corrupt(detail): "session record is damaged: \(detail)"
        case let .io(detail): detail
        }
    }
}

struct SessionMetadata: Sendable, Hashable, Codable {
    var id: String
    var project: ProjectIdentity
    var provider: ProviderConfiguration
    var agentProvider: AgentProvider?
    var modelID: String?
    var mode: ApprovalMode
    var created: Date
}

/// Persists `sessions/<id>/` (`session.json`, `events.jsonl`, `transcript.json`).
/// Coalesces streamed text/thinking deltas up to `recordBytes` or `recordDeadline` while writing every
/// other event immediately; `attach(afterSeq:)` replays historical records off-actor before going live.
actor SessionEventLog {
    let directory: URL
    let opened: Summary
    private let events: URL
    private var nextSeq: UInt64
    private var length: UInt64
    private var handle: FileHandle?
    private var pending: PendingDelta?
    private var deadline: Task<Void, Never>?
    private var subscribers: [UUID: Subscriber] = [:]
    private(set) var decodes: Int

    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return e
    }()

    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    static let recordBytes = 512
    static let recordDeadline: Duration = .milliseconds(250)
    static let replayChunkBytes = 1 << 20

    private static let newline = UInt8(ascii: "\n")
    private static let quote = UInt8(ascii: "\"")
    private static let dateKey = Array(#"{"date":""#.utf8)
    private static let eventKey = Array(#"","event":{""#.utf8)

    struct Summary: Sendable, Equatable {
        var lastSeq: UInt64 = 0
        var userMessageIDs: Set<UUID> = []
        var hasTitle = false
        var openApprovals: [String] = []

        /// Event kinds decoded during the opening scan (all others are skipped by byte inspection).
        static let kinds: Set<String> = ["userMessage", "titleUpdated", "approvalRequested", "approvalResolved"]

        init() {}
        init(_ records: [SessionEventRecord]) {
            records.forEach { add($0) }
        }

        mutating func add(_ record: SessionEventRecord) {
            lastSeq = record.seq
            switch record.event {
            case let .userMessage(id, _, _): userMessageIDs.insert(id)
            case .titleUpdated: hasTitle = true
            case let .approvalRequested(request): openApprovals.append(request.id)
            case let .approvalResolved(id, _): openApprovals.removeAll { $0 == id }
            default: break
            }
        }
    }

    private struct PendingDelta {
        var thinking: Bool
        var text: String
        var date: Date
        var event: AgentSessionEvent {
            thinking ? .thinkingDelta(text) : .textDelta(text)
        }
    }

    private final class Subscriber {
        let continuation: AsyncStream<SessionEventRecord>.Continuation
        var held: [SessionEventRecord]?
        var replay: Task<Void, Never>?
        init(_ continuation: AsyncStream<SessionEventRecord>.Continuation) {
            self.continuation = continuation
        }
    }

    init(sessionsRoot: URL, sessionID: String) throws {
        guard Self.isValidSessionID(sessionID) else { throw SessionStoreError.invalidSessionID(sessionID) }
        let directory = sessionsRoot.appendingPathComponent(sessionID, isDirectory: true)
        try Self.makeDirectory(sessionsRoot)
        try Self.makeDirectory(directory)
        let events = directory.appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath: events.path) {
            guard FileManager.default.createFile(atPath: events.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw SessionStoreError.io("could not create \(events.lastPathComponent)")
            }
        }
        let scan = try Self.scan(events)
        let handle = try FileHandle(forWritingTo: events)
        if scan.length < scan.size {
            try handle.truncate(atOffset: UInt64(scan.length))
        }
        _ = try handle.seekToEnd()
        self.directory = directory
        self.events = events
        self.handle = handle
        opened = scan.summary
        nextSeq = scan.summary.lastSeq + 1
        length = UInt64(scan.length)
        decodes = scan.decodes
    }

    static func isValidSessionID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    var lastSeq: UInt64 {
        nextSeq - 1
    }

    func append(_ event: AgentSessionEvent) throws {
        guard handle != nil else { return }
        switch event {
        case let .textDelta(text): try join(text, thinking: false)
        case let .thinkingDelta(text): try join(text, thinking: true)
        default: try flush(); try write(event, date: Date())
        }
    }

    /// Replays records after `afterSeq` off-actor, then switches to live delivery without gaps or duplicates.
    func attach(afterSeq: UInt64, pausing pause: (@Sendable () async -> Void)? = nil) throws -> AsyncStream<SessionEventRecord> {
        guard handle != nil else { throw SessionStoreError.io("the session's event log is closed") }
        let (stream, continuation) = AsyncStream<SessionEventRecord>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        let subscriber = Subscriber(continuation)
        subscribers[id] = subscriber
        continuation.onTermination = { [weak self] _ in Task { await self?.detach(id) } }
        if afterSeq < lastSeq {
            subscriber.held = []
            let (events, length, lastSeq) = (events, length, lastSeq)
            subscriber.replay = Task.detached {
                let decodes = await Self.replay(events, length: length, afterSeq: afterSeq, lastSeq: lastSeq, to: continuation, pausing: pause)
                await self.replayEnded(id, decodes: decodes)
            }
        }
        return stream
    }

    func records(afterSeq: UInt64) throws -> [SessionEventRecord] {
        try flush()
        let read = try Self.readRecords(events)
        decodes += read.decodes
        return read.records.filter { $0.seq > afterSeq }
    }

    func close() {
        try? flush()
        for subscriber in subscribers.values {
            subscriber.replay?.cancel(); subscriber.continuation.finish()
        }
        subscribers.removeAll()
        try? handle?.close()
        handle = nil
    }

    private func detach(_ id: UUID) {
        subscribers.removeValue(forKey: id)?.replay?.cancel()
    }

    private func replayEnded(_ id: UUID, decodes: Int) {
        self.decodes += decodes
        guard let subscriber = subscribers[id] else { return }
        for record in subscriber.held ?? [] {
            subscriber.continuation.yield(record)
        }
        subscriber.held = nil
        subscriber.replay = nil
    }

    // MARK: - Writing

    private func join(_ text: String, thinking: Bool) throws {
        if pending?.thinking == !thinking {
            try flush()
        }
        if pending == nil {
            pending = PendingDelta(thinking: thinking, text: "", date: Date())
        }
        pending?.text += text
        if (pending?.text.utf8.count ?? 0) >= Self.recordBytes {
            try flush()
        } else if deadline == nil {
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: Self.recordDeadline) } catch { return }
                await self?.deadlinePassed()
            }
        }
    }

    private func deadlinePassed() {
        guard !Task.isCancelled else { return }; try? flush()
    }

    private func flush() throws {
        deadline?.cancel()
        deadline = nil
        guard let pending else { return }
        try write(pending.event, date: pending.date)
        self.pending = nil
    }

    private func write(_ event: AgentSessionEvent, date: Date) throws {
        guard let handle else { return }
        let record = SessionEventRecord(seq: nextSeq, date: date, event: event)
        var line = try encoder.encode(record)
        line.append(Self.newline)
        do {
            try handle.write(contentsOf: line)
        } catch {
            try? handle.truncate(atOffset: length)
            throw error
        }
        length += UInt64(line.count)
        nextSeq += 1
        for subscriber in subscribers.values {
            if subscriber.held == nil {
                subscriber.continuation.yield(record)
            } else {
                subscriber.held?.append(record)
            }
        }
    }

    // MARK: - Metadata and transcript

    func writeMetadata(_ metadata: SessionMetadata) throws {
        try writeAtomically(encoder.encode(metadata), name: "session.json")
    }

    func readMetadata() throws -> SessionMetadata? {
        try readJSON("session.json")
    }

    func writeTranscript(_ messages: [Message]) throws {
        try writeAtomically(encoder.encode(messages), name: "transcript.json")
    }

    func readTranscript() throws -> [Message] {
        try readJSON("transcript.json") ?? []
    }

    private func readJSON<T: Decodable>(_ name: String) throws -> T? {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Self.decoder.decode(T.self, from: Data(contentsOf: url))
    }

    private func writeAtomically(_ data: Data, name: String) throws {
        let url = directory.appendingPathComponent(name)
        let temporary = directory.appendingPathComponent(".\(name).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw SessionStoreError.io("could not write \(name)")
        }
        guard rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw SessionStoreError.io("could not replace \(name)")
        }
    }

    private static func makeDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw SessionStoreError.io("\(url.lastPathComponent) is not a folder") }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    // MARK: - Reading & replay

    /// Single-pass opening scan: drops a torn trailing line and decodes only `Summary.kinds` plus the last line.
    static func scan(_ url: URL) throws -> (summary: Summary, length: Int, size: Int, decodes: Int) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try data.withUnsafeBytes { bytes in
            var summary = Summary()
            var decodes = 0
            func decode(_ line: Range<Int>) -> SessionEventRecord? {
                decodes += 1
                return try? decoder.decode(SessionEventRecord.self, from: Data(UnsafeRawBufferPointer(rebasing: bytes[line])))
            }
            var length = bytes.count
            while length > 0, bytes[length - 1] != newline {
                length -= 1
            }
            let last = lastLine(in: bytes, before: length)
            var number = 0
            try forEachLine(in: bytes, upTo: last?.lowerBound ?? 0) { line in
                number += 1
                if let kind = kind(of: UnsafeRawBufferPointer(rebasing: bytes[line])), !Summary.kinds.contains(kind) {
                    return
                }
                guard let record = decode(line) else { throw SessionStoreError.corrupt("line \(number)") }
                summary.add(record)
            }
            guard let last else { return (summary, length, bytes.count, decodes) }
            number += 1
            if let record = decode(last) {
                summary.add(record)
            } else if length < bytes.count {
                // The torn write is after this line, so this line itself is corrupt.
                throw SessionStoreError.corrupt("line \(number)")
            } else {
                length = last.lowerBound
                summary.lastSeq = 0
                if let previous = lastLine(in: bytes, before: length) {
                    guard let record = decode(previous) else { throw SessionStoreError.corrupt("line \(number - 1)") }
                    summary.lastSeq = record.seq
                }
            }
            return (summary, length, bytes.count, decodes)
        }
    }

    /// Reads the event case name from a sorted-key JSONL prefix (`{"date":"…","event":{"<case>":`) without decoding.
    static func kind(of line: UnsafeRawBufferPointer) -> String? {
        guard let base = line.baseAddress, line.count > dateKey.count,
              memcmp(base, dateKey, dateKey.count) == 0,
              let dateEnd = memchr(base + dateKey.count, Int32(quote), min(40, line.count - dateKey.count))
        else { return nil }
        let eventStart = base.distance(to: UnsafeRawPointer(dateEnd))
        let kindStart = eventStart + eventKey.count
        guard line.count > kindStart, memcmp(base + eventStart, eventKey, eventKey.count) == 0,
              let kindQuote = memchr(base + kindStart, Int32(quote), min(64, line.count - kindStart))
        else { return nil }
        let kindEnd = base.distance(to: UnsafeRawPointer(kindQuote))
        guard kindEnd > kindStart, kindEnd + 1 < line.count, line[kindEnd + 1] == UInt8(ascii: ":") else { return nil }
        let name = UnsafeRawBufferPointer(rebasing: line[kindStart ..< kindEnd])
        guard name.allSatisfy(isNameByte) else { return nil }
        return String(decoding: name, as: UTF8.self)
    }

    private static func isNameByte(_ b: UInt8) -> Bool {
        (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(b) || (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(b) || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(b)
    }

    /// Streams records after `afterSeq` from the first `length` bytes in chunks; corrupt lines become inline error records.
    static func replay(_ url: URL, length: UInt64, afterSeq: UInt64, lastSeq: UInt64, to continuation: AsyncStream<SessionEventRecord>.Continuation, pausing pause: (@Sendable () async -> Void)?) async -> Int {
        var (decodes, seq): (Int, UInt64) = (0, 0)
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var (offset, carry): (UInt64, Data) = (0, Data())
            while offset < length {
                try Task.checkCancellation()
                guard let chunk = try file.read(upToCount: Int(min(UInt64(replayChunkBytes), length - offset))), !chunk.isEmpty else {
                    throw SessionStoreError.io("events.jsonl ended early")
                }
                offset += UInt64(chunk.count)
                carry.append(chunk)
                var records: [SessionEventRecord] = []
                let read = carry.withUnsafeBytes { bytes in
                    forEachLine(in: bytes, upTo: bytes.count) { line in
                        decodes += 1
                        let data = Data(UnsafeRawBufferPointer(rebasing: bytes[line]))
                        let record = (try? decoder.decode(SessionEventRecord.self, from: data))
                            ?? SessionEventRecord(seq: seq + 1, date: Date(), event: .error(message: "Part of this chat's history could not be read."))
                        seq = record.seq
                        records.append(record)
                    }
                }
                carry = carry.subdata(in: read ..< carry.count)
                for record in records where record.seq > afterSeq {
                    continuation.yield(record)
                }
                await pause?()
            }
        } catch is CancellationError {
            // Subscriber detached.
        } catch {
            if seq < lastSeq {
                continuation.yield(SessionEventRecord(seq: lastSeq, date: Date(), event: .error(message: "The rest of this chat's history could not be read: \(error.localizedDescription)")))
            }
        }
        return decodes
    }

    /// Reads all valid records (dropping a torn last line; throwing on earlier damage).
    static func readRecords(_ url: URL) throws -> (records: [SessionEventRecord], decodes: Int) {
        guard FileManager.default.fileExists(atPath: url.path) else { return ([], 0) }
        let lines = try Data(contentsOf: url).split(separator: newline, omittingEmptySubsequences: true)
        var records: [SessionEventRecord] = []
        for (index, line) in lines.enumerated() {
            do {
                try records.append(decoder.decode(SessionEventRecord.self, from: Data(line)))
            } catch {
                if index == lines.count - 1 {
                    break
                }
                throw SessionStoreError.corrupt("line \(index + 1)")
            }
        }
        return (records, lines.count)
    }

    @discardableResult
    private static func forEachLine(in bytes: UnsafeRawBufferPointer, upTo end: Int, _ body: (Range<Int>) throws -> Void) rethrows -> Int {
        guard let base = bytes.baseAddress else { return 0 }
        var start = 0
        while start < end, let found = memchr(base + start, Int32(newline), end - start) {
            let stop = base.distance(to: UnsafeRawPointer(found))
            if stop > start {
                try body(start ..< stop)
            }
            start = stop + 1
        }
        return start
    }

    private static func lastLine(in bytes: UnsafeRawBufferPointer, before end: Int) -> Range<Int>? {
        var stop = end
        while stop > 0, bytes[stop - 1] == newline {
            stop -= 1
        }
        var start = stop
        while start > 0, bytes[start - 1] != newline {
            start -= 1
        }
        return start < stop ? start ..< stop : nil
    }
}
