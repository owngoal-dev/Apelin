import ApelinCore
import ApelinDiagnosticsCore
import ApelinProtocol
import Foundation

public final class LogStreamPump: @unchecked Sendable {
    public static let defaultWindow: Double = 30
    public static let windowRange: ClosedRange<Double> = 1 ... 600
    public static let defaultLimit = 1000

    private let source: any LiveLogSource
    private let lock = PthreadLock()
    private var cancelled: Set<TaskID> = []
    private var listeners: [TaskID: LiveLogListener] = [:]

    public init(source: any LiveLogSource) {
        self.source = source
    }

    public func cancel(_ taskID: TaskID) {
        lock.withLock {
            _ = cancelled.insert(taskID)
            return listeners[taskID]
        }?.finish()
    }

    public static func filter(_ wire: ApelinProtocol.LogFilter, duration: Double, maxEntries: Int) throws -> ApelinDiagnosticsCore.LogFilter {
        let level: LogLevel
        switch wire.level {
        case nil, "debug"?: level = .debug
        case "info"?: level = .info
        case "default"?, "notice"?: level = .default
        case "error"?: level = .error
        case "fault"?: level = .fault
        case let other?: throw ApelinError(.badRequest, "\(other) is not a log level")
        }
        let filter = ApelinDiagnosticsCore.LogFilter(
            subsystem: wire.subsystem,
            process: wire.process,
            messageContains: wire.messageContains,
            minimumLevel: level,
            duration: duration,
            since: wire.since,
            maxEntries: maxEntries,
        )
        do {
            try filter.validate()
        } catch let error as DiagnosticsError {
            throw ApelinError(.badRequest, error.localizedDescription)
        }
        return filter
    }

    public static func window(_ wire: ApelinProtocol.LogFilter) throws -> Double {
        let window = wire.windowSeconds ?? defaultWindow
        guard window.isFinite, windowRange.contains(window) else {
            throw ApelinError(.badRequest, String(format: "windowSeconds must be %g–%g", windowRange.lowerBound, windowRange.upperBound))
        }
        return window
    }

    public static func limit(_ wire: ApelinProtocol.LogFilter) throws -> Int {
        let limit = wire.limit ?? defaultLimit
        let range = ApelinDiagnosticsCore.LogFilter.maxEntriesRange
        guard range.contains(limit) else {
            throw ApelinError(.badRequest, "limit must be \(range.lowerBound)–\(range.upperBound)")
        }
        return limit
    }

    public func start(
        _ request: LogStreamRequest,
        taskID: TaskID,
        emit: @escaping @Sendable (String, JSONValue?) -> Void,
        finish: @escaping @Sendable (TaskState, String?) -> Void,
    ) throws {
        guard let wire = request.filter else { throw ApelinError(.badRequest, "logStream needs a filter") }
        let window = try Self.window(wire)
        let limit = try Self.limit(wire)
        let filter = try Self.filter(wire, duration: min(window, ApelinDiagnosticsCore.LogFilter.durationRange.upperBound), maxEntries: limit)

        let sent = Counter()
        let started = Date()
        let listener: LiveLogListener
        do {
            listener = try source.listen(filter, until: started.addingTimeInterval(window)) { entry in
                emit("log", Self.payload(entry))
                return sent.increment() < limit
            }
        } catch let error as DiagnosticsError {
            if case let .unavailable(message) = error {
                throw ApelinError(.denied, message)
            }
            throw ApelinError(.unavailable, error.localizedDescription)
        }
        if lock.withLock({ listeners[taskID] = listener; return cancelled.contains(taskID) }) {
            listener.finish()
        }
        // Listen for the first second before returning so events triggered after accept are captured.
        listener.settle(until: started.addingTimeInterval(min(1, window)))

        Thread.detachNewThread { [self] in
            var reason: (TaskState, String?) = (.succeeded, nil)
            var dropped = false
            do {
                dropped = try listener.wait()
            } catch {
                reason = (.failed, (error as? DiagnosticsError)?.localizedDescription ?? "\(error)")
            }
            let wasCancelled = lock.withLock {
                listeners[taskID] = nil
                return cancelled.contains(taskID)
            }
            if wasCancelled {
                reason = (.cancelled, nil)
            } else if sent.value >= limit {
                emit("truncated", .object(["limit": .number(Double(limit))]))
            } else if dropped {
                emit("truncated", .object(["limit": .number(Double(limit)), "reason": .string("source")]))
            }
            finish(reason.0, reason.1)
        }
    }

    public static func payload(_ entry: LogEntry) -> JSONValue {
        var object: [String: JSONValue] = [
            "process": .string(entry.process),
            "pid": .number(Double(entry.pid)),
            "subsystem": .string(entry.subsystem),
            "category": .string(entry.category),
            "level": .string(entry.level.rawValue),
            "message": .string(entry.message),
        ]
        if let date = entry.date {
            object["time"] = .string(ISO8601DateFormatter().string(from: date))
        }
        return .object(object)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = PthreadLock()
        @objc private dynamic var count = 0

        @objc dynamic func increment() -> Int {
            lock.withLock { count += 1; return count }
        }

        @objc dynamic var value: Int {
            lock.withLock { count }
        }
    }
}
