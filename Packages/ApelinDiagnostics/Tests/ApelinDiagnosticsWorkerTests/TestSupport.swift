import ApelinCore
import ApelinDiagnosticsCore
@testable import ApelinDiagnosticsWorker
import ApelinProtocol
import Foundation

struct NoHost: ApelinTransport {
    func call(_ request: WireRequest, descriptors _: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        (.failure(request.requestID, .unimplemented(request.operation)), [])
    }
}

final class RespringHost: ApelinTransport, @unchecked Sendable {
    let lock = NSLock()
    var operations: [AppOperation] = []

    func call(_ request: WireRequest, descriptors _: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        lock.withLock { operations.append(request.operation) }
        guard request.operation == .respring else { return (.failure(request.requestID, .unimplemented(request.operation)), []) }
        return (.success(request.requestID, Acknowledged()), [])
    }
}

final class TaskEvents: @unchecked Sendable {
    let lock = NSLock()
    var items: [(TaskID, String, JSONValue?)] = []
    let done = DispatchSemaphore(value: 0)

    func emit(_ taskID: TaskID, _ kind: String, _ payload: JSONValue?) {
        lock.withLock { items.append((taskID, kind, payload)) }
        if kind == TaskEvent.stateKind {
            done.signal()
        }
    }

    var all: [(TaskID, String, JSONValue?)] {
        lock.withLock { items }
    }
}

final class Events: @unchecked Sendable {
    let lock = NSLock()
    var items: [(String, JSONValue?)] = []
    var end: (TaskState, String?)?
    let done = DispatchSemaphore(value: 0)

    func emit(_ kind: String, _ payload: JSONValue?) {
        lock.withLock { items.append((kind, payload)) }
    }

    func finish(_ state: TaskState, _ message: String?) {
        lock.withLock { end = (state, message) }; done.signal()
    }

    var messages: [String] {
        lock.withLock { items.filter { $0.0 == "log" }.compactMap { $0.1?["message"]?.stringValue } }
    }
}

final class FakeSyslogStream: IcliSyslogStream, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let handler: @Sendable (LogEntry) -> Bool
    private let onEnd: @Sendable (String) -> Void
    private var finished = false
    private var heard: [LogEntry] = []

    init(seconds: Double, handler: @escaping @Sendable (LogEntry) -> Bool, onEnd: @escaping @Sendable (String) -> Void) {
        self.handler = handler
        self.onEnd = onEnd
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in self?.end("duration") }
    }

    var isFinished: Bool {
        lock.withLock { finished }
    }

    var heardEntries: [LogEntry] {
        lock.withLock { heard }
    }

    func offer(_ entry: LogEntry) {
        lock.withLock {
            guard !finished else { return }
            heard.append(entry)
            if !handler(entry), !finished {
                endLocked("handler")
            }
        }
    }

    func end(_ reason: String) {
        lock.withLock {
            if !finished {
                endLocked(reason)
            }
        }
    }

    func cancel() {
        end("cancelled")
    }

    private func endLocked(_ reason: String) {
        finished = true
        let onEnd = onEnd
        DispatchQueue.global().async { onEnd(reason) }
    }
}

func processDict(_ pid: Int, _ path: String) -> [String: Any] {
    ["pid": pid, "name": String(decoding: (path as NSString).lastPathComponent.utf8.prefix(16), as: UTF8.self), "executable": path]
}
