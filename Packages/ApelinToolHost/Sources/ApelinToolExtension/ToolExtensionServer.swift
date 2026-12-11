@_exported import ApelinToolCore
import Darwin
import Foundation

public struct ToolHandler: Sendable {
    public var descriptor: ToolDescriptor
    public var run: @Sendable (ToolCallContext) async throws -> ToolOutput

    public init(_ descriptor: ToolDescriptor, run: @escaping @Sendable (ToolCallContext) async throws -> ToolOutput) {
        self.descriptor = descriptor
        self.run = run
    }
}

public struct ToolOutput: Sendable {
    public enum Item: Sendable { case text(String), file(ToolOutgoingAttachment) }
    public var content: [Item]

    public init(_ content: [Item]) {
        self.content = content
    }

    public static func text(_ text: String) -> ToolOutput {
        ToolOutput([.text(text)])
    }
}

public typealias ToolFailure = ToolError

public final class ToolCallContext: @unchecked Sendable {
    public let requestID: String
    public let tool: String
    public let arguments: JSONValue
    public let attachmentReferences: [ToolAttachmentReference]
    private let channel: ToolAttachmentChannel?
    private let attachmentWait: TimeInterval
    private let lock = NSLock()
    @objc private dynamic var cancelled = false
    @objc private dynamic var claimed = Set<String>()

    init(requestID: String, tool: String, arguments: JSONValue, attachments: [ToolAttachmentReference], channel: ToolAttachmentChannel?, attachmentWait: TimeInterval) {
        self.requestID = requestID
        self.tool = tool
        self.arguments = arguments
        attachmentReferences = attachments
        self.channel = channel
        self.attachmentWait = attachmentWait
    }

    @objc public dynamic var isCancelled: Bool {
        lock.withLock { cancelled } || Task.isCancelled
    }

    @objc public dynamic func checkCancellation() throws {
        guard !isCancelled else { throw CancellationError() }
    }

    @objc dynamic func markCancelled() {
        lock.withLock { cancelled = true }
    }

    public func attachment(forArgument argument: String) throws -> ToolReceivedAttachment? {
        try attachmentReferences.first { $0.argument == argument }.map(attachment)
    }

    public func unboundAttachments() throws -> [ToolReceivedAttachment] {
        try attachmentReferences.filter { $0.argument == nil }.map(attachment)
    }

    private func attachment(_ reference: ToolAttachmentReference) throws -> ToolReceivedAttachment {
        guard let channel else { throw ToolError("this process has no attachment socket", code: .attachmentRejected) }
        guard lock.withLock({ claimed.insert(reference.id).inserted }) else {
            throw ToolError("attachment \(reference.id) was already taken", code: .attachmentRejected)
        }
        return try channel.claim(reference, timeout: attachmentWait).mapError { ToolError($0.description, code: .attachmentRejected) }.get()
    }

    @objc dynamic func discardUnclaimed() {
        let unclaimed = lock.withLock { attachmentReferences.map(\.id).filter { !claimed.contains($0) } }
        channel?.discard(ids: unclaimed)
    }
}

/// Extension-side frame loop. Moves real stdout aside and redirects fd 1 to stderr so stray prints land in logs.
public final class ToolExtensionServer: @unchecked Sendable {
    public let peer: ToolPeer
    public let handlers: [String: ToolHandler]
    public let descriptors: [ToolDescriptor]
    private let limits: ToolProtocolLimits
    private let supportedVersions: [Int]

    private let lock = NSLock()
    private var writer: LineWriter?
    private var channel: ToolAttachmentChannel?
    private var negotiatedVersion: Int?
    @objc private dynamic var outboundFrameLimit: Int
    private var inFlight: [String: (context: ToolCallContext, task: Task<Void, Never>)] = [:]
    /// Calls writing their final frame release their concurrency slot immediately.
    @objc private dynamic var answering = Set<String>()
    @objc private dynamic var attachmentCounter = 0

    public init(peer: ToolPeer, tools: [ToolHandler], limits: ToolProtocolLimits = .init(), supportedVersions: [Int] = ToolProtocol.supportedVersions) {
        self.peer = peer
        descriptors = tools.map(\.descriptor)
        handlers = Dictionary(tools.map { ($0.descriptor.name, $0) }, uniquingKeysWith: { first, _ in first })
        self.limits = limits
        self.supportedVersions = supportedVersions
        outboundFrameLimit = limits.maxFrameBytes
    }

    @objc public dynamic func run() -> Never {
        guard !CommandLine.arguments.dropFirst().contains("--describe") else { describe(); exit(0) }
        signal(SIGPIPE, SIG_IGN)
        let protocolOut = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard protocolOut >= 0 else {
            FileHandle.standardError.write(Data("cannot reserve the protocol descriptor\n".utf8))
            exit(70)
        }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        writer = LineWriter(descriptor: protocolOut)
        channel = Self.attachmentChannel(limits: limits)
        channel?.start()
        LineReader(descriptor: STDIN_FILENO, maxLineBytes: limits.maxFrameBytes).forEach(
            onOversized: { sendError(.frameTooLarge, "frame longer than \(limits.maxFrameBytes) bytes", requestID: nil) },
            onLine: handle(line:),
        )
        shutDown()
    }

    @_spi(Testing) public func writeRawForTesting(_ data: Data) {
        writer?.write(data)
    }

    @objc private dynamic var currentVersion: Int {
        lock.withLock { negotiatedVersion } ?? supportedVersions.max() ?? ToolProtocol.version
    }

    private func handle(line: Data) {
        guard let frame = try? ToolFrameCodec.decode(line) else {
            return sendError(.badFrame, "frame does not parse", requestID: Self.salvageRequestID(line))
        }
        guard frame.type != .hello else { return hello(frame) }
        guard let version = lock.withLock({ negotiatedVersion }) else {
            return sendError(.notNegotiated, "the host must send hello before any other frame", requestID: frame.requestID)
        }
        guard frame.protocolVersion == version else {
            return sendError(.protocolVersionMismatch, "the frame uses protocol version \(frame.protocolVersion), but version \(version) was negotiated", requestID: frame.requestID, version: version)
        }
        guard let requestID = frame.requestID, ToolFrame.isValidRequestID(requestID) else {
            return sendError(.badFrame, "missing or invalid requestID", requestID: nil, version: version)
        }
        switch frame.type {
        case .call: call(frame, requestID: requestID, version: version)
        case .cancel: cancel(requestID: requestID)
        case .result, .error, .hello:
            sendError(.badFrame, "the host does not send \(frame.type.rawValue)", requestID: requestID, version: version)
        }
    }

    private func hello(_ frame: ToolFrame) {
        let offered = frame.supportedVersions ?? [frame.protocolVersion]
        guard lock.withLock({ negotiatedVersion == nil }) else {
            return sendError(.badFrame, "hello was already exchanged", requestID: frame.requestID)
        }
        guard let version = offered.filter(supportedVersions.contains).max() else {
            return sendError(.protocolVersionMismatch, "no shared protocol version: the host supports \(offered), this extension supports \(supportedVersions)", requestID: frame.requestID)
        }
        lock.withLock {
            negotiatedVersion = version
            outboundFrameLimit = frame.maxFrameBytes.flatMap { $0 > 0 ? min(limits.maxFrameBytes, $0) : nil } ?? outboundFrameLimit
        }
        send(ToolFrame(
            protocolVersion: version, type: .hello, requestID: frame.requestID, supportedVersions: supportedVersions,
            peer: peer, tools: descriptors.map(\.name), maxConcurrentCalls: limits.maxConcurrentCalls, maxFrameBytes: limits.maxFrameBytes,
        ))
    }

    private func call(_ frame: ToolFrame, requestID: String, version: Int) {
        do {
            guard let name = frame.tool, let handler = handlers[name] else { throw ToolError(.unknownTool, "no tool named \(frame.tool ?? "(none)")") }
            let arguments = frame.args ?? .object([:])
            if let problem = ToolSchemaValidator.problem(with: arguments, against: handler.descriptor.parameters) {
                throw ToolError(.invalidArguments, problem)
            }
            let attachments = frame.attachments ?? []
            guard attachments.count <= limits.maxAttachmentsPerFrame else {
                throw ToolError(.attachmentRejected, "more than \(limits.maxAttachmentsPerFrame) attachments")
            }
            let context = ToolCallContext(requestID: requestID, tool: name, arguments: arguments, attachments: attachments, channel: channel, attachmentWait: limits.attachmentWait)
            try lock.withLock {
                guard inFlight[requestID] == nil else { throw ToolError(.duplicateRequest, "\(requestID) is already in flight") }
                guard inFlight.count - answering.count < limits.maxConcurrentCalls else { throw ToolError(.busy, "\(limits.maxConcurrentCalls) calls already in flight") }
                inFlight[requestID] = (context, Task { [self] in await execute(handler, context: context, version: version) })
            }
        } catch let error as ToolError {
            sendError(error.code, error.message, requestID: requestID, version: version)
            channel?.discard(ids: frame.attachments?.map(\.id) ?? [])
        } catch {}
    }

    private func execute(_ handler: ToolHandler, context: ToolCallContext, version: Int) async {
        let id = context.requestID
        defer { context.discardUnclaimed(); lock.withLock { inFlight.removeValue(forKey: id); answering.remove(id) } }
        do {
            let output = try await handler.run(context)
            guard !context.isCancelled else { throw CancellationError() }
            try sendResult(output, requestID: id, version: version)
        } catch {
            let failure = error as? ToolError ?? ToolError(error is CancellationError ? .cancelled : .toolFailed, error is CancellationError ? "cancelled" : "\(error)")
            sendError(context.isCancelled ? .cancelled : failure.code, failure.message, requestID: id, version: version, ending: id)
        }
    }

    private func sendResult(_ output: ToolOutput, requestID: String, version: Int) throws {
        let outgoing = output.content.compactMap { switch $0 { case let .file(file): file; case .text: nil } }
        let prepared = try ToolAttachmentChannel.prepareOutgoing(outgoing, limits: limits, includeArgument: false) { makeAttachmentID() }
        var refs = prepared.references.makeIterator()
        let content: [ToolContent] = output.content.map { switch $0 { case let .text(text): .text(text); case .file: .attachment(refs.next()!) } }
        guard let data = try? ToolFrameCodec.encode(ToolFrame(protocolVersion: version, type: .result, requestID: requestID, content: content)) else {
            throw ToolError(.toolFailed, "the result does not encode")
        }
        let frameLimit = lock.withLock { outboundFrameLimit }
        guard data.count - 1 <= frameLimit else {
            throw ToolError(.resultTooLarge, "the result is \(data.count - 1) bytes, over the \(frameLimit)-byte frame limit")
        }
        try ToolAttachmentChannel.sendAll(prepared.files, over: channel)
        lock.withLock { _ = answering.insert(requestID) }
        writer?.write(data)
    }

    @objc private dynamic func makeAttachmentID() -> String {
        lock.withLock { attachmentCounter += 1; return "x\(attachmentCounter)" }
    }

    @objc private dynamic func cancel(requestID: String) {
        guard let entry = lock.withLock({ inFlight[requestID] }) else { return }
        entry.context.markCancelled()
        entry.task.cancel()
    }

    private func sendError(_ code: ToolErrorCode, _ message: String, requestID: String?, version: Int? = nil, ending: String? = nil) {
        send(.error(code, message, requestID: requestID, protocolVersion: version ?? currentVersion), ending: ending)
    }

    private func send(_ frame: ToolFrame, ending requestID: String? = nil) {
        guard let data = try? ToolFrameCodec.encode(frame) else { return }
        requestID.map { id in lock.withLock { _ = answering.insert(id) } }
        writer?.write(data)
    }

    @objc private dynamic func shutDown() -> Never {
        func waitForCalls(_ seconds: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                guard !lock.withLock({ inFlight.isEmpty }) else { return true }
                usleep(10000)
            }
            return false
        }
        if !waitForCalls(limits.cancelGrace) {
            lock.withLock { Array(inFlight.values) }.forEach { $0.context.markCancelled(); $0.task.cancel() }
            _ = waitForCalls(0.5)
        }
        channel?.stop()
        exit(0)
    }

    @objc private dynamic func describe() {
        struct Description: Encodable { var id, version: String; var protocolVersions: [Int]; var tools: [ToolDescriptor] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if var data = try? encoder.encode(Description(id: peer.name, version: peer.version, protocolVersions: supportedVersions, tools: descriptors)) {
            data.append(0x0A)
            FileHandle.standardOutput.write(data)
        }
    }

    private static func attachmentChannel(limits: ToolProtocolLimits) -> ToolAttachmentChannel? {
        guard let value = ProcessInfo.processInfo.environment[ToolProtocol.attachmentEnvironmentKey],
              let descriptor = Int32(value), descriptor > 2
        else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        return ToolAttachmentChannel(socket: descriptor, maxAttachmentBytes: limits.maxAttachmentBytes, maxPending: limits.maxPendingAttachments)
    }

    private static func salvageRequestID(_ line: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["requestID"] as? String, ToolFrame.isValidRequestID(id)
        else { return nil }
        return id
    }
}
