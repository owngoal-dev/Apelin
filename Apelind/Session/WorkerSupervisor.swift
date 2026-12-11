import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

final class WorkerProcess: @unchecked Sendable {
    let role: WorkerRole
    let key: String?
    let channel: WorkerChannel
    private let kill: @Sendable () -> Void
    private let lock = PthreadLock()
    @objc private dynamic var inFlight = 0
    @objc private dynamic var idleSince = Date()

    init(role: WorkerRole, key: String?, channel: WorkerChannel, kill: @escaping @Sendable () -> Void = {}) {
        self.role = role; self.key = key; self.channel = channel; self.kill = kill
    }

    @objc dynamic func end() {
        channel.close(); kill()
    }

    func call(_ request: WireRequest, descriptors: [OwnedDescriptor], taskID: TaskID? = nil, resumed: Bool = false) async throws -> (WireReply, [OwnedDescriptor]) {
        lock.withLock { inFlight += 1 }
        defer { lock.withLock { inFlight -= 1; idleSince = Date() } }
        return try await channel.call(request, descriptors: descriptors, taskID: taskID, resumed: resumed)
    }

    @objc dynamic func idleFor() -> TimeInterval {
        lock.withLock { inFlight > 0 ? 0 : Date().timeIntervalSince(idleSince) }
    }
}

/// Spawns and supervises workers on demand (mobile roles dropped to uid/gid 501 before exec), sweeping idle workers.
actor WorkerSupervisor {
    static let idleTimeout: TimeInterval = 60
    static let readyTimeout: UInt64 = 10

    struct Key: Hashable { var role: WorkerRole; var instance: String? }

    private let installRoot: String
    private let home: String
    private let queue = DispatchQueue(label: "wiki.qaq.apelind.workers")
    private var workers: [Key: WorkerProcess] = [:]
    private var starting: [Key: Task<WorkerProcess, Error>] = [:]
    private var requestHandler: (@Sendable (WorkerProcess, ChannelRequest) async -> (WireReply, [OwnedDescriptor]))?
    private var eventHandler: (@Sendable (WorkerProcess, ChannelFrame) -> Void)?
    private var exitHandler: (@Sendable (WorkerProcess) -> Void)?
    private var busy: (@Sendable (WorkerRole, String?) async -> Bool)?

    init(installRoot: String, home: String) {
        self.installRoot = installRoot; self.home = home
    }

    func configure(
        onRequest: @escaping @Sendable (WorkerProcess, ChannelRequest) async -> (WireReply, [OwnedDescriptor]),
        onEvent: @escaping @Sendable (WorkerProcess, ChannelFrame) -> Void,
        onExit: @escaping @Sendable (WorkerProcess) -> Void,
        isBusy: @escaping @Sendable (WorkerRole, String?) async -> Bool,
    ) {
        requestHandler = onRequest; eventHandler = onEvent; exitHandler = onExit; busy = isBusy
    }

    var count: Int {
        workers.count
    }

    func existing(_ role: WorkerRole, instance: String? = nil) -> WorkerProcess? {
        workers[Key(role: role, instance: instance)]
    }

    func worker(_ role: WorkerRole, instance: String? = nil) async throws -> WorkerProcess {
        let key = Key(role: role, instance: instance)
        if let worker = workers[key], !worker.channel.isClosed {
            return worker
        }
        if let pending = starting[key] {
            return try await pending.value
        }
        let task = Task { try await self.start(key) }
        starting[key] = task
        defer { starting[key] = nil }
        let worker = try await task.value
        workers[key] = worker
        return worker
    }

    func sweep() async {
        for (key, worker) in workers where worker.idleFor() > Self.idleTimeout {
            if await busy?(key.role, key.instance) == true {
                continue
            }
            guard workers[key] === worker, worker.idleFor() > Self.idleTimeout else { continue }
            worker.channel.close(); workers[key] = nil
        }
    }

    func stopAll() {
        workers.values.forEach { $0.channel.close() }; workers.removeAll()
    }

    func end(_ role: WorkerRole, instance: String? = nil) {
        workers.removeValue(forKey: Key(role: role, instance: instance))?.end()
    }

    private func start(_ key: Key) async throws -> WorkerProcess {
        let (local, remote) = try WorkerChannel.makePair()
        defer { close(remote) }
        let channel = WorkerChannel(adopting: local)
        let ready = ReadySignal()
        channel.onControl {
            if $0.header.name == WorkerControl.ready {
                ready.fire()
            }
        }

        let env = [
            "HOME=\(home)", "PATH=\(bootstrapPath("/usr/bin", installRoot: installRoot)):/usr/bin:/bin",
            "DISABLE_TWEAKS=1", "APELIN_ROLE=\(key.role.rawValue)",
        ]
        let pid: pid_t
        do {
            pid = try spawnProcess(
                path: bootstrapPath(key.role.relativePath, installRoot: installRoot),
                arguments: [key.role.executableName], environment: env, channel: remote,
                identity: key.role.runsAsRoot ? nil : .mobile,
            )
        } catch { channel.close(); throw ApelinError(.unavailable, "\(error)") }

        let reaped = Reaped(), queue = queue
        let worker = WorkerProcess(role: key.role, key: key.instance, channel: channel) {
            queue.async {
                if !reaped.value {
                    kill(pid, SIGKILL)
                }
            }
        }
        let (onRequest, onEvent, onExit) = (requestHandler, eventHandler, exitHandler)
        channel.onRequest { req in
            guard let onRequest else { return (.failure(req.request.requestID, .unimplemented(req.request.operation)), []) }
            return await onRequest(worker, req)
        }
        channel.onEvent { onEvent?(worker, $0) }
        channel.onClose { [weak self] in onExit?(worker); Task { await self?.forget(worker) } }
        reapWhenExited(pid, queue: queue) { status in
            reaped.value = true
            if status != 0 {
                NSLog("apelind-session: %@ exited (status %d)", key.role.executableName, status)
            }
        }
        channel.start()

        do {
            try channel.sendControl(WorkerControl.assign, body: WorkerAssignment(role: key.role, installRoot: installRoot, home: home, sessionID: key.instance))
            guard await ready.wait(seconds: Self.readyTimeout) else {
                throw ApelinError(.unavailable, "A background process did not start in time. Try again.")
            }
            return worker
        } catch { channel.close(); kill(pid, SIGKILL); throw error }
    }

    private func forget(_ worker: WorkerProcess) {
        let key = Key(role: worker.role, instance: worker.key)
        if workers[key] === worker {
            workers[key] = nil
        }
    }
}

private final class Reaped: @unchecked Sendable { @objc dynamic var value = false }

private final class ReadySignal: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    @objc dynamic func fire() {
        semaphore.signal()
    }

    func wait(seconds: UInt64) async -> Bool {
        await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: self.semaphore.wait(timeout: .now() + .seconds(Int(seconds))) == .success) }
        }
    }
}
