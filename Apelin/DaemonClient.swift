import ApelinCore
import ApelinProtocol
import Dispatch
import Foundation
@preconcurrency import XPC

@_silgen_name("xpc_connection_create_mach_service")
private func appCreateMachServiceConnection(_ name: UnsafePointer<CChar>, _ queue: DispatchQueue?, _ flags: UInt64) -> xpc_connection_t?

/// XPC `ApelinTransport` to `apelind`: retries `hello` across `gracePeriod` from the first miss before
/// falling back to unprivileged mode, and re-probes once on later calls in case the daemon started since.
final class DaemonClient: ApelinTransport, @unchecked Sendable {
    static let shared = DaemonClient()

    private static let gracePeriod: TimeInterval = 10, callMargin: TimeInterval = 30
    private static let helloTimeout: DispatchTimeInterval = .seconds(5), retryDelay: DispatchTimeInterval = .seconds(1)

    private enum State {
        case unknown, connected(xpc_connection_t), unprivileged
    }

    private let queue = DispatchQueue(label: "wiki.qaq.apelin.client")
    @objc private dynamic var firstMiss: Date?
    private var state = State.unknown
    private var helloWaiters: [(xpc_connection_t?) -> Void] = []

    func call(_ request: WireRequest, descriptors: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        guard let connection = await connection() else {
            throw ApelinError(.backendUnavailable, "Apelin’s background service is not running")
        }
        let wait = (try? JSONCoding.decode(WaitField.self, from: request.payload))?.waitMilliseconds ?? 0
        let bound = Self.callMargin + Double(wait) / 1000
        let message = XPCEnvelope.message(for: request, descriptors: descriptors)
        return try await withCheckedThrowingContinuation { continuation in
            send(message, on: connection, timeout: .now() + bound) { reply in
                guard let reply else {
                    let waited = Duration.seconds(Int(bound)).formatted(.units(allowed: [.seconds], width: .wide))
                    return continuation.resume(throwing: ApelinError(.timeout, String(localized: "Apelin’s background service did not answer within \(waited). Try again.")))
                }
                if xpc_get_type(reply) == AppXPC.typeError {
                    self.dropped(connection)
                    return continuation.resume(throwing: ApelinError(.unavailable, String(localized: "The connection to Apelin’s background service closed. Try again.")))
                }
                continuation.resume(returning: XPCEnvelope.reply(from: reply, requestID: request.requestID))
            }
        }
    }

    private func send(_ message: xpc_object_t, on connection: xpc_connection_t, timeout: DispatchTime, finish: @escaping (xpc_object_t?) -> Void) {
        let once = Once()
        func deliver(_ reply: xpc_object_t?) {
            guard once.claim() else { return }
            finish(reply)
        }
        xpc_connection_send_message_with_reply(connection, message, queue) { deliver($0) }
        queue.asyncAfter(deadline: timeout) { deliver(nil) }
    }

    private func connection() async -> xpc_connection_t? {
        await withCheckedContinuation { continuation in
            queue.async {
                switch self.state {
                case let .connected(connection): continuation.resume(returning: connection)
                case .unprivileged:
                    self.state = .unknown
                    self.firstMiss = Date().addingTimeInterval(-Self.gracePeriod)
                    fallthrough
                case .unknown: self.ensureHello { continuation.resume(returning: $0) }
                }
            }
        }
    }

    @objc private dynamic func ensureHello(_ completion: @escaping (xpc_connection_t?) -> Void) {
        helloWaiters.append(completion)
        guard helloWaiters.count == 1 else { return }
        attempt()
    }

    @objc private dynamic func finishHello(_ connection: xpc_connection_t?) {
        let waiters = helloWaiters
        helloWaiters = []
        waiters.forEach { $0(connection) }
    }

    @objc private dynamic func attempt() {
        guard let connection = AppProtocol.serviceName.withCString({ appCreateMachServiceConnection($0, queue, 0) }) else {
            return missed()
        }
        xpc_connection_set_event_handler(connection) { [weak self] event in
            guard xpc_get_type(event) == AppXPC.typeError else { return }
            self?.dropped(connection)
        }
        xpc_connection_activate(connection)

        let request = try! WireRequest(HelloRequest())
        send(XPCEnvelope.message(for: request, descriptors: []), on: connection, timeout: .now() + Self.helloTimeout) { reply in
            if let reply, case let .success(payload) = XPCEnvelope.reply(from: reply, requestID: request.requestID).0.result,
               (try? JSONCoding.decode(HelloResponse.self, from: payload)) != nil
            {
                self.firstMiss = nil
                self.state = .connected(connection)
                self.finishHello(connection)
            } else {
                xpc_connection_cancel(connection)
                self.missed()
            }
        }
    }

    @objc private dynamic func missed() {
        let first = firstMiss ?? Date()
        firstMiss = first
        if Date().timeIntervalSince(first) < Self.gracePeriod {
            return queue.asyncAfter(deadline: .now() + Self.retryDelay) { self.attempt() }
        }
        state = .unprivileged
        finishHello(nil)
    }

    @objc private dynamic func dropped(_ connection: xpc_connection_t) {
        dispatchPrecondition(condition: .onQueue(queue))
        if case let .connected(current) = state, current === connection {
            xpc_connection_cancel(connection)
            state = .unknown
        }
    }
}

private struct WaitField: Decodable {
    var waitMilliseconds: Int?
}

private final class Once: @unchecked Sendable {
    private let lock = PthreadLock()
    @objc private dynamic var claimed = false

    @objc dynamic func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}
