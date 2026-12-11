import Dispatch
import Foundation

/// Tracks on-demand idle exit on `queue`; grace (30s) exceeds launchd's 10s respawn throttle.
final class WorkLedger: @unchecked Sendable {
    private let queue: DispatchQueue
    private let idleGrace: DispatchTimeInterval = .seconds(30)
    private let onIdle: () -> Void
    @objc private dynamic var connections = 0
    @objc private dynamic var requests = 0
    @objc private(set) dynamic var sessionBusy = false
    private var idleTimer: DispatchWorkItem?

    init(queue: DispatchQueue, onIdle: @escaping () -> Void) {
        self.queue = queue
        self.onIdle = onIdle
    }

    @objc private dynamic var isIdle: Bool {
        connections == 0 && requests == 0 && !sessionBusy
    }

    @objc dynamic func start() {
        reevaluate()
    }

    @objc dynamic func connectionOpened() {
        connections += 1; reevaluate()
    }

    @objc dynamic func connectionClosed() {
        connections -= 1; reevaluate()
    }

    @objc dynamic func requestBegan() {
        requests += 1; reevaluate()
    }

    @objc dynamic func requestEnded() {
        requests -= 1; reevaluate()
    }

    @objc dynamic func sessionReported(busy: Bool) {
        sessionBusy = busy; reevaluate()
    }

    @objc private dynamic func reevaluate() {
        dispatchPrecondition(condition: .onQueue(queue))
        idleTimer?.cancel()
        idleTimer = nil
        guard isIdle else { return }
        let timer = DispatchWorkItem { [weak self] in self?.onIdle() }
        idleTimer = timer
        queue.asyncAfter(deadline: .now() + idleGrace, execute: timer)
    }
}
