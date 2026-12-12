@_exported import ApelinToolCore
import Darwin
import Foundation

public typealias ToolCallFailure = ToolError
public typealias ToolCallOutcome = Result<ToolCallResult, ToolCallFailure>

public enum ToolResultItem: Sendable { case text(String), file(ToolReceivedAttachment) }

public struct ToolCallResult: Sendable {
    public var content: [ToolResultItem]
    public var text: String {
        content.compactMap { switch $0 { case let .text(text): text; case .file: nil } }.joined(separator: "\n")
    }
}

public extension Result where Success == ToolCallResult, Failure == ToolCallFailure {
    var result: ToolCallResult? {
        try? get()
    }

    var failure: ToolCallFailure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

public struct ToolExtensionHello: Hashable, Sendable {
    public var protocolVersion: Int
    public var peer: ToolPeer
    public var tools: [String]
    public var maxConcurrentCalls: Int
}

/// Host-side manager for one extension process: spawns, negotiates `hello`, queues/cancels calls, and maps failures to `ToolCallOutcome`.
/// Passing files as descriptors is a convenience, not a sandbox: a hostile extension still runs with mobile's access.
public final class ToolHostClient: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String]
        public var limits: ToolProtocolLimits
        public var host: ToolPeer
        public var manifest: ToolManifest?
        public var allowRoot: Bool
        public var runAs: ToolProcessIdentity?
        public var logHandler: (@Sendable (String) -> Void)?

        public init(
            executable: String, arguments: [String] = [], environment: [String: String] = Configuration.defaultEnvironment(),
            limits: ToolProtocolLimits = .init(), host: ToolPeer = ToolPeer(name: "apelin", version: "0"),
            manifest: ToolManifest? = nil, allowRoot: Bool = false, runAs: ToolProcessIdentity? = nil,
            logHandler: (@Sendable (String) -> Void)? = nil,
        ) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.limits = limits
            self.host = host
            self.manifest = manifest
            self.allowRoot = allowRoot
            self.runAs = runAs
            self.logHandler = logHandler
        }

        public static func defaultEnvironment() -> [String: String] {
            ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"].merging(
                ["HOME", "TMPDIR"].compactMap { key in ProcessInfo.processInfo.environment[key].map { (key, $0) } },
            ) { _, new in new }
        }
    }

    public let configuration: Configuration
    private let recheck: (validated: ValidatedToolManifest, policy: ToolManifestPolicy)?

    private enum State { case idle, starting, running, stopped }
    private struct Call {
        let payload: Data
        let attachments: [(id: String, file: ToolOutgoingAttachment)]
        let continuation: CheckedContinuation<ToolCallOutcome, Never>
        let timer: DispatchWorkItem
        var sent = false
    }

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "ApelinToolHost.write")
    private let timerQueue = DispatchQueue(label: "ApelinToolHost.timers")
    private var state = State.idle
    private var process: ExtensionProcess?
    private var writer: LineWriter?
    private var channel: ToolAttachmentChannel?
    @objc private dynamic var negotiatedVersion = ToolProtocol.version
    @objc private dynamic var concurrency = 1
    @objc private dynamic var outboundFrameLimit: Int
    @objc private dynamic var helloTools: [String] = []
    private var helloWaiter: CheckedContinuation<ToolFrame, Error>?
    private var calls: [String: Call] = [:]
    @objc private dynamic var queue: [String] = []
    @objc private dynamic var inFlight = 0
    /// Timed-out/cancelled calls still holding a slot until the extension ends them or `cancelGrace` expires.
    private var abandoned: [String: DispatchWorkItem] = [:]
    @objc private dynamic var cancelledEarly = Set<String>()
    private var stopReason: ToolError?
    private var exit: ExtensionExit?
    private var exitWaiters: [CheckedContinuation<ExtensionExit, Never>] = []
    @objc private dynamic var logTail: [String] = []
    @objc private dynamic var counter = 0
    private let stderrFinished = DispatchSemaphore(value: 0)

    public init(configuration: Configuration) {
        self.configuration = configuration
        recheck = nil
        outboundFrameLimit = configuration.limits.maxFrameBytes
    }

    public init(
        validated: ValidatedToolManifest, policy: ToolManifestPolicy = .init(),
        environment: [String: String] = Configuration.defaultEnvironment(), limits: ToolProtocolLimits = .init(),
        host: ToolPeer = ToolPeer(name: "apelin", version: "0"), runAs: ToolProcessIdentity? = nil,
        logHandler: (@Sendable (String) -> Void)? = nil,
    ) {
        configuration = Configuration(
            executable: validated.executablePath, environment: environment, limits: limits,
            host: host, manifest: validated.manifest, runAs: runAs, logHandler: logHandler,
        )
        recheck = (validated, policy)
        outboundFrameLimit = limits.maxFrameBytes
    }

    deinit {
        if let process, exit == nil {
            kill(-process.pid, SIGKILL)
        }
    }

    private var limits: ToolProtocolLimits {
        configuration.limits
    }

    @objc public dynamic var isRunning: Bool {
        lock.withLock { state == .running }
    }

    public var exitStatus: ExtensionExit? {
        lock.withLock { exit }
    }

    @discardableResult
    public func start() async throws -> ToolExtensionHello {
        guard lock.withLock({ guard state == .idle else { return false }; state = .starting; return true }) else {
            throw ToolError(.extensionNotRunning, "this client has already been started; create a new client to start the extension again")
        }
        do {
            let spawned: ExtensionProcess
            do {
                if let recheck {
                    try ToolManifestValidator.recheckExecutable(recheck.validated, policy: recheck.policy)
                }
                spawned = try ExtensionProcess.spawn(
                    executable: configuration.executable, arguments: configuration.arguments,
                    environment: configuration.environment, allowRoot: configuration.allowRoot, runAs: configuration.runAs,
                )
            } catch { throw ToolError(.extensionNotRunning, "\(error)") }

            let channel = ToolAttachmentChannel(socket: spawned.attachmentSocket, maxAttachmentBytes: limits.maxAttachmentBytes, maxPending: limits.maxPendingAttachments)
            lock.withLock { process = spawned; writer = LineWriter(descriptor: spawned.stdinWrite); self.channel = channel }
            channel.start()
            ToolAttachmentChannel.startThread(named: "ApelinToolHost.stdout") { [self] in readFrames(spawned.stdoutRead) }
            ToolAttachmentChannel.startThread(named: "ApelinToolHost.stderr") { [self] in readLog(spawned.stderrRead) }

            let hello = ToolFrame(
                protocolVersion: ToolProtocol.version, type: .hello, requestID: "hello",
                supportedVersions: ToolProtocol.supportedVersions, peer: configuration.host,
                maxConcurrentCalls: limits.maxConcurrentCalls, maxFrameBytes: limits.maxFrameBytes,
            )
            let reply: ToolFrame = try await withCheckedThrowingContinuation { continuation in
                let early: ToolError? = lock.withLock {
                    guard state == .starting else { return stopReason ?? ToolError(.extensionCrashed, "the extension ended before hello") }
                    helloWaiter = continuation
                    return nil
                }
                guard early == nil else { continuation.resume(throwing: early!); return }
                timerQueue.asyncAfter(deadline: .now() + limits.helloTimeout) { [self] in
                    lock.withLock { defer { helloWaiter = nil }; return helloWaiter }?
                        .resume(throwing: ToolError(.timeout, "The tool extension did not respond within \(limits.helloTimeout) seconds. Try again."))
                }
                write(hello)
            }
            guard reply.type != .error else { throw reply.error ?? ToolError(.badFrame, "the extension sent an error with no message") }
            guard reply.type == .hello, ToolProtocol.supportedVersions.contains(reply.protocolVersion) else {
                throw ToolError(.protocolVersionMismatch, "the extension answered hello with version \(reply.protocolVersion)")
            }
            let peer = reply.peer ?? ToolPeer(name: "", version: "")
            let tools = reply.tools ?? []
            if let manifest = configuration.manifest {
                guard peer.name == manifest.id else { throw ToolError(.badFrame, "the extension identifies itself as \(peer.name), but the manifest names \(manifest.id)") }
                if let missing = manifest.tools.map(\.name).first(where: { !tools.contains($0) }) {
                    throw ToolError(.badFrame, "the manifest declares \(missing), the extension does not implement it")
                }
            }
            let agreed = try lock.withLock { () throws -> Int in
                negotiatedVersion = reply.protocolVersion
                concurrency = max(1, min(limits.maxConcurrentCalls, reply.maxConcurrentCalls ?? limits.maxConcurrentCalls))
                outboundFrameLimit = reply.maxFrameBytes.flatMap { $0 > 0 ? min(limits.maxFrameBytes, $0) : nil } ?? outboundFrameLimit
                helloTools = tools
                guard state == .starting else { throw stopReason ?? ToolError(.extensionCrashed, "the extension ended after hello") }
                state = .running
                return concurrency
            }
            return ToolExtensionHello(protocolVersion: reply.protocolVersion, peer: peer, tools: tools, maxConcurrentCalls: agreed)
        } catch {
            stop(error as? ToolError ?? ToolError(.badFrame, "\(error)"))
            throw error
        }
    }

    public func call(
        tool: String, arguments: JSONValue = .object([:]), attachments: [ToolOutgoingAttachment] = [],
        timeout: TimeInterval? = nil, requestID: String? = nil,
    ) async -> ToolCallOutcome {
        let id = requestID ?? nextID(prefix: "c")
        return await withTaskCancellationHandler {
            await withCheckedContinuation { enqueue(id: id, tool: tool, arguments: arguments, attachments: attachments, timeout: timeout, continuation: $0) }
        } onCancel: { cancel(requestID: id) }
    }

    @objc public dynamic func cancel(requestID: String) {
        abandon(requestID, ToolError(.cancelled, "cancelled"), early: true)
    }

    private func enqueue(
        id: String, tool: String, arguments: JSONValue, attachments: [ToolOutgoingAttachment],
        timeout: TimeInterval?, continuation: CheckedContinuation<ToolCallOutcome, Never>,
    ) {
        do {
            guard ToolFrame.isValidRequestID(id) else { throw ToolError(.badFrame, "invalid request ID") }
            let descriptor = configuration.manifest?.tool(named: tool)
            let (version, frameLimit) = try lock.withLock { () throws -> (Int, Int) in
                guard cancelledEarly.remove(id) == nil else { throw ToolError(.cancelled, "cancelled") }
                guard state == .running else {
                    throw ToolError(.extensionNotRunning, stopReason.map { "the extension is not running (\($0))" } ?? "the extension is not running")
                }
                guard configuration.manifest != nil ? descriptor != nil : helloTools.contains(tool) else {
                    throw ToolError(.unknownTool, "no tool named \(tool)")
                }
                guard calls[id] == nil, abandoned[id] == nil else { throw ToolError(.duplicateRequest, "\(id) is already in flight") }
                return (negotiatedVersion, outboundFrameLimit)
            }
            if let schema = descriptor?.parameters, let problem = ToolSchemaValidator.problem(with: arguments, against: schema) {
                throw ToolError(.invalidArguments, problem)
            }
            let prepared = try ToolAttachmentChannel.prepareOutgoing(attachments, limits: limits) { nextID(prefix: "a") }
            let frame = ToolFrame(
                protocolVersion: version, type: .call, requestID: id, tool: tool, args: arguments,
                attachments: prepared.references.isEmpty ? nil : prepared.references,
            )
            guard let encoded = try? ToolFrameCodec.encode(frame), encoded.count - 1 <= frameLimit else {
                throw ToolError(.frameTooLarge, "the call is larger than a frame may be")
            }
            let seconds = min(timeout ?? descriptor?.timeoutSeconds ?? limits.defaultCallTimeout, limits.maxCallTimeout)
            let timer = DispatchWorkItem { [weak self] in
                self?.abandon(id, ToolError(.timeout, "no result within \(seconds) seconds"), early: false)
            }
            try lock.withLock {
                guard state == .running else { throw ToolError(.extensionNotRunning, "the extension is not running") }
                calls[id] = Call(payload: encoded, attachments: prepared.files, continuation: continuation, timer: timer)
                queue.append(id)
            }
            timerQueue.asyncAfter(deadline: .now() + seconds, execute: timer)
            pump()
        } catch {
            continuation.resume(returning: .failure(error as? ToolError ?? ToolError(.attachmentRejected, "\(error)")))
        }
    }

    @objc private dynamic func pump() {
        while true {
            let next: (id: String, payload: Data, attachments: [(id: String, file: ToolOutgoingAttachment)], channel: ToolAttachmentChannel?)? = lock.withLock {
                while state == .running, inFlight < concurrency, !queue.isEmpty {
                    let id = queue.removeFirst()
                    guard var call = calls[id] else { continue }
                    call.sent = true
                    calls[id] = call
                    inFlight += 1
                    return (id, call.payload, call.attachments, channel)
                }
                return nil
            }
            guard let next else { return }
            writeQueue.async { [self] in
                do {
                    try ToolAttachmentChannel.sendAll(next.attachments, over: next.channel)
                    lock.withLock { writer }?.write(next.payload)
                } catch {
                    finish(next.id, .failure(error as? ToolError ?? ToolError(.attachmentRejected, "\(error)")))
                }
            }
        }
    }

    private func abandon(_ id: String, _ failure: ToolError, early: Bool) {
        let action: (call: Call, cancelVersion: Int?)? = lock.withLock {
            guard let call = calls.removeValue(forKey: id) else {
                if early, state == .running || state == .starting, abandoned[id] == nil {
                    if cancelledEarly.count > 1024 {
                        cancelledEarly.removeAll()
                    }
                    cancelledEarly.insert(id)
                }
                return nil
            }
            call.timer.cancel()
            queue.removeAll { $0 == id }
            guard call.sent, state == .running else { return (call, nil) }
            let grace = DispatchWorkItem { [weak self] in self?.graceExpired(id) }
            abandoned[id] = grace
            timerQueue.asyncAfter(deadline: .now() + limits.cancelGrace, execute: grace)
            return (call, negotiatedVersion)
        }
        guard let action else { return }
        action.cancelVersion.map { write(ToolFrame(protocolVersion: $0, type: .cancel, requestID: id)) }
        action.call.continuation.resume(returning: .failure(failure))
    }

    @objc private dynamic func graceExpired(_ id: String) {
        guard lock.withLock({ abandoned[id] != nil }) else { return }
        stop(ToolError(.extensionTerminated, "call \(id) did not end within \(limits.cancelGrace) seconds of its cancel; the extension was stopped"))
    }

    private func finish(_ id: String, _ outcome: ToolCallOutcome) {
        let call: Call? = lock.withLock {
            let call = calls.removeValue(forKey: id)
            call?.timer.cancel()
            if call?.sent == true {
                inFlight -= 1
            } else if call == nil, let grace = abandoned.removeValue(forKey: id) {
                grace.cancel()
                inFlight -= 1
            }
            return call
        }
        call?.continuation.resume(returning: outcome)
        pump()
    }

    @objc private dynamic func readFrames(_ descriptor: Int32) {
        LineReader(descriptor: descriptor, maxLineBytes: limits.maxFrameBytes).forEach(
            onOversized: { stop(ToolError(.frameTooLarge, "the extension sent a frame longer than \(limits.maxFrameBytes) bytes")) },
            onLine: receive,
        )
        close(descriptor)
        processEnded()
    }

    private func receive(_ line: Data) {
        guard let frame = try? ToolFrameCodec.decode(line) else {
            return stop(ToolError(.badFrame, "the extension sent a frame that does not parse"))
        }
        let (currentState, waiter, version, answersHello) = lock.withLock { () -> (State, CheckedContinuation<ToolFrame, Error>?, Int, Bool) in
            let answers = state == .starting && (frame.requestID == "hello" || frame.requestID == nil) && (frame.type == .hello || frame.type == .error)
            let waiter = answers ? helloWaiter : nil
            if answers {
                helloWaiter = nil
            }
            return (state, waiter, negotiatedVersion, answers)
        }
        guard currentState != .starting else {
            guard answersHello else { return stop(ToolError(.badFrame, "the extension sent \(frame.type.rawValue) before answering hello")) }
            waiter?.resume(returning: frame)
            return
        }
        guard currentState == .running else { return }
        guard frame.protocolVersion == version else {
            return stop(ToolError(.protocolVersionMismatch, "the extension sent protocol version \(frame.protocolVersion), but version \(version) was negotiated"))
        }
        switch frame.type {
        case .result, .error:
            guard let id = frame.requestID else { log("extension reported an error for no request: \(frame.error?.message ?? "")"); return }
            end(id, frame)
        case .hello, .call, .cancel:
            stop(ToolError(.badFrame, "an extension does not send \(frame.type.rawValue)"))
        }
    }

    private func end(_ id: String, _ frame: ToolFrame) {
        let attachmentIDs = (frame.content ?? []).compactMap { switch $0 { case let .attachment(ref): ref.id; case .text: nil } }
        let (active, channel) = lock.withLock { () -> (Bool?, ToolAttachmentChannel?) in
            guard let timer = abandoned.removeValue(forKey: id) else { return (calls[id]?.sent == true ? true : nil, channel) }
            timer.cancel()
            inFlight -= 1
            return (false, channel)
        }
        guard let active else { log("ignored \(frame.type.rawValue) for unknown request \(id)"); return }
        guard active else { channel?.discard(ids: attachmentIDs); pump(); return }

        let outcome: ToolCallOutcome
        do {
            guard frame.type != .error else { throw frame.error ?? ToolError(.unknown, "the extension sent an error with no message") }
            guard attachmentIDs.count <= limits.maxAttachmentsPerFrame else {
                throw ToolError(.attachmentRejected, "the result names more than \(limits.maxAttachmentsPerFrame) attachments")
            }
            let items: [ToolResultItem] = try (frame.content ?? []).map { content in
                switch content {
                case let .text(text): return .text(text)
                case let .attachment(ref):
                    guard let channel else { throw ToolError(.attachmentRejected, "no attachment socket") }
                    return try .file(channel.claim(ref, timeout: limits.attachmentWait).mapError { ToolError(.attachmentRejected, $0.description) }.get())
                }
            }
            outcome = .success(ToolCallResult(content: items))
        } catch {
            channel?.discard(ids: attachmentIDs)
            outcome = .failure(error as? ToolError ?? ToolError(.attachmentRejected, "\(error)"))
        }
        finish(id, outcome)
    }

    @objc private dynamic func readLog(_ descriptor: Int32) {
        LineReader(descriptor: descriptor, maxLineBytes: limits.maxLogLineBytes).forEach(
            onOversized: { log("(a log line longer than \(limits.maxLogLineBytes) bytes was dropped)", fromExtension: true) },
            onLine: { log(String(decoding: $0, as: UTF8.self), fromExtension: true) },
        )
        close(descriptor)
        stderrFinished.signal()
    }

    @objc private dynamic func log(_ line: String, fromExtension: Bool = false) {
        if fromExtension {
            lock.withLock { logTail.append(line); logTail.removeFirst(max(0, logTail.count - limits.logTailLines)) }
        }
        configuration.logHandler?(fromExtension ? line : "[host] \(line)")
    }

    @discardableResult
    public func terminate() async -> ExtensionExit? {
        guard lock.withLock({ process != nil }) else { return nil }
        stop(ToolError(.extensionTerminated, "the host stopped the extension"), gently: true)
        return await waitForExit()
    }

    public func waitForExit() async -> ExtensionExit {
        await withCheckedContinuation { continuation in
            let ended: ExtensionExit? = lock.withLock {
                guard exit == nil else { return exit }
                exitWaiters.append(continuation)
                return nil
            }
            ended.map { continuation.resume(returning: $0) }
        }
    }

    private func stop(_ reason: ToolError, gently: Bool = false) {
        let (winner, pid, pending, waiter, stdin) = lock.withLock { () -> (ToolError, pid_t?, [Call], CheckedContinuation<ToolFrame, Error>?, Int32?) in
            stopReason = stopReason ?? reason
            let killPID = (state == .running || state == .starting) && exit == nil ? process?.pid : nil
            state = .stopped
            let pending = Array(calls.values)
            calls.removeAll()
            queue.removeAll()
            abandoned.values.forEach { $0.cancel() }
            abandoned.removeAll()
            inFlight = 0
            let waiter = helloWaiter; helloWaiter = nil
            let stdin = writer != nil ? process?.stdinWrite : nil; writer = nil
            return (stopReason ?? reason, killPID, pending, waiter, stdin)
        }
        waiter?.resume(throwing: winner)
        pending.forEach { $0.timer.cancel(); $0.continuation.resume(returning: .failure(winner)) }
        stdin.map { fd in writeQueue.async { close(fd) } }
        guard let pid else { return }
        guard gently else { kill(-pid, SIGKILL); return }
        timerQueue.asyncAfter(deadline: .now() + limits.cancelGrace + 1) { [self] in
            guard lock.withLock({ exit == nil }) else { return }
            kill(-pid, SIGKILL)
        }
    }

    @objc private dynamic func processEnded() {
        guard let process = lock.withLock({ process }) else { return }
        var status: Int32 = 0
        var reaped = false
        for _ in 0 ..< 200 {
            let result = waitpid(process.pid, &status, WNOHANG)
            guard result != process.pid else { reaped = true; break }
            guard result >= 0 || errno == EINTR else { break }
            usleep(10000)
        }
        if !reaped {
            kill(-process.pid, SIGKILL)
            while waitpid(process.pid, &status, 0) < 0, errno == EINTR {}
        }
        let ended = ExtensionExit(waitStatus: status)
        _ = stderrFinished.wait(timeout: .now() + 1)
        let (crash, waiters, channel) = lock.withLock { () -> (ToolError, [CheckedContinuation<ExtensionExit, Never>], ToolAttachmentChannel?) in
            exit = ended
            let tail = logTail.suffix(10).joined(separator: "\n")
            let crash = ToolError(.extensionCrashed, "the extension \(ended)" + (tail.isEmpty ? "" : "; last log:\n\(tail)"))
            defer { exitWaiters.removeAll() }
            return (crash, exitWaiters, channel)
        }
        stop(crash)
        channel?.stop()
        waiters.forEach { $0.resume(returning: ended) }
    }

    private func write(_ frame: ToolFrame) {
        guard let data = try? ToolFrameCodec.encode(frame) else { return }
        writeQueue.async { [self] in lock.withLock { writer }?.write(data) }
    }

    @objc private dynamic func nextID(prefix: String) -> String {
        lock.withLock { counter += 1; return "\(prefix)\(counter)" }
    }
}
