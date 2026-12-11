import ApelinProtocol
import Darwin
import Foundation

/// Proxy's link to `apelind-session` (child outside launchd's memory limit); restarts immediately if it dies busy.
final class SessionLink: @unchecked Sendable {
    static let sessionArgument = "--session"

    private let executable: String
    private let queue: DispatchQueue
    private let ledger: WorkLedger
    private let lock = PthreadLock()
    private var channel: WorkerChannel?
    @objc private dynamic var lastStart: Date?

    init(executable: String, queue: DispatchQueue, ledger: WorkLedger) {
        self.executable = executable
        self.queue = queue
        self.ledger = ledger
    }

    func forward(_ request: WireRequest, descriptors: [OwnedDescriptor]) async -> (WireReply, [OwnedDescriptor]) {
        do {
            return try await running().call(request, descriptors: descriptors)
        } catch let error as ApelinError {
            return (.failure(request.requestID, error), [])
        } catch {
            return (.failure(request.requestID, ApelinError(.unavailable, "Apelin's background service is unavailable. \(error)")), [])
        }
    }

    func running() throws -> WorkerChannel {
        try lock.withLock {
            if let channel, !channel.isClosed {
                return channel
            }
            if let lastStart, Date().timeIntervalSince(lastStart) < 1 {
                throw ApelinError(.unavailable, "Apelin's background service stopped. Try again in a moment.")
            }
            lastStart = Date()
            let (local, remote) = try WorkerChannel.makePair()
            defer { close(remote) }
            let channel = WorkerChannel(adopting: local)
            channel.onControl { [weak self] frame in
                guard let self, frame.header.name == WorkerControl.work,
                      let report = try? JSONDecoder().decode(WorkReport.self, from: frame.body) else { return }
                queue.async { self.ledger.sessionReported(busy: !report.isIdle) }
            }
            channel.onClose { [weak self] in
                guard let self else { return }
                queue.async {
                    let diedBusy = self.ledger.sessionBusy
                    self.ledger.sessionReported(busy: false)
                    if diedBusy {
                        self.queue.asyncAfter(deadline: .now() + 1.5) { _ = try? self.running() }
                    }
                }
            }
            channel.start()
            let pid = try spawnProcess(
                path: executable,
                arguments: ["apelind-session", Self.sessionArgument],
                environment: ["DISABLE_TWEAKS=1", "PATH=/usr/bin:/bin:/usr/sbin:/sbin"],
                channel: remote,
                identity: nil,
            )
            reapWhenExited(pid, queue: queue) { NSLog("apelind: the session host exited (status %d)", $0) }
            self.channel = channel
            return channel
        }
    }

    @objc dynamic func shutdown() {
        guard let channel = lock.withLock({ self.channel }), !channel.isClosed else { return }
        try? channel.sendControl(WorkerControl.shutdown)
        let deadline = Date().addingTimeInterval(3)
        while !channel.isClosed, Date() < deadline {
            usleep(50000)
        }
        channel.close()
    }
}
