import ApelinProtocol
import Darwin
import Dispatch
import Foundation
@preconcurrency import XPC

/// On-demand launchd proxy: authenticates peers, answers `hello`, forwards everything else to `apelind-session`.
final class Proxy {
    private let installRoot: String
    private let queue = DispatchQueue(label: "wiki.qaq.apelind")
    private let authenticator: PeerAuthenticator
    private lazy var ledger = WorkLedger(queue: queue) { [weak self] in self?.exitIdle() }
    private lazy var session = SessionLink(executable: ownExecutable, queue: queue, ledger: ledger)
    private let ownExecutable: String

    init(installRoot: String, ownExecutable: String) {
        self.installRoot = installRoot
        self.ownExecutable = ownExecutable
        authenticator = PeerAuthenticator(installRoot: installRoot)
    }

    @objc dynamic func run() -> Never {
        guard let listener = AppProtocol.serviceName.withCString({ daemonCreateMachServiceListener($0, queue, machServiceListener) }) else {
            exit(EX_UNAVAILABLE)
        }
        xpc_connection_set_event_handler(listener) { [self] peer in
            guard xpc_get_type(peer) == AppXPC.typeConnection else { return }
            guard authenticator.authenticate(peer) else { xpc_connection_cancel(peer); return }
            accept(peer)
        }
        xpc_connection_activate(listener)
        queue.async { [self] in
            ledger.start()
            _ = try? session.running() // Resume unfinished session host tasks on every launch.
        }
        dispatchMain()
    }

    @objc private dynamic func accept(_ peer: xpc_connection_t) {
        xpc_connection_set_target_queue(peer, queue)
        ledger.connectionOpened()
        var open = true
        xpc_connection_set_event_handler(peer) { [self] message in
            if xpc_get_type(message) == AppXPC.typeError {
                if open {
                    open = false; ledger.connectionClosed()
                }
                return
            }
            handle(message, from: peer)
        }
        xpc_connection_activate(peer)
    }

    @objc private dynamic func handle(_ message: xpc_object_t, from peer: xpc_connection_t) {
        guard let reply = xpc_dictionary_create_reply(message) else { return }
        let request: WireRequest
        let descriptors: [OwnedDescriptor]
        switch XPCEnvelope.request(from: message) {
        case let .failure(error):
            XPCEnvelope.fill(reply, with: .failure("", error), descriptors: [])
            xpc_connection_send_message(peer, reply)
            return
        case let .success((decoded, received)):
            (request, descriptors) = (decoded, received)
        }
        if request.operation == .hello {
            XPCEnvelope.fill(reply, with: .success(request.requestID, HelloResponse(installRoot: installRoot)), descriptors: [])
            xpc_connection_send_message(peer, reply)
            return
        }
        ledger.requestBegan()
        Task { [queue, ledger, session] in
            let (answer, returned) = await session.forward(request, descriptors: descriptors)
            queue.async {
                XPCEnvelope.fill(reply, with: answer, descriptors: returned)
                xpc_connection_send_message(peer, reply)
                ledger.requestEnded()
            }
        }
    }

    @objc private dynamic func exitIdle() {
        NSLog("apelind: idle, exiting until launchd starts it again")
        session.shutdown()
        exit(0)
    }
}
