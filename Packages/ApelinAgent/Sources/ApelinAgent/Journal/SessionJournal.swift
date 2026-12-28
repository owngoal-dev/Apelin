import struct ApelinCore.DataFolder
import struct ApelinCore.LogRedaction
import enum ApelinCore.PrivateShapes
import enum ApelinProtocol.AgentToolName
import struct ApelinProtocol.ApelinError
import Foundation
import KWWKAgent
import KWWKAI

enum ToolCallStatus: String, Sendable {
    case succeeded, failed, denied, cancelled, timedOut = "timed-out", interrupted

    var level: DiagnosticLevel {
        switch self {
        case .succeeded, .cancelled: .info
        case .failed, .denied, .timedOut: .warning
        case .interrupted: .error
        }
    }
}

struct ToolCallOutcome: Sendable, Equatable {
    var status: ToolCallStatus
    var detail: String?

    init(_ status: ToolCallStatus, _ detail: String? = nil) {
        self.status = status
        self.detail = detail
    }

    static func of(_ error: any Error, stopped: Bool) -> ToolCallOutcome {
        guard !stopped, !(error is CancellationError) else { return ToolCallOutcome(.cancelled, "the run was stopped") }
        return switch error {
        // Missing sign-in is a fixable failure, not a refusal.
        case let refusal as ApelinError where refusal.reason == .authenticationRequired: ToolCallOutcome(.failed, "a sign-in is needed")
        case let refusal as ApelinError:
            switch refusal.code {
            case .denied: ToolCallOutcome(.denied, "the session host refused it")
            case .timeout: ToolCallOutcome(.timedOut, "the session host's time ran out")
            case .cancelled: ToolCallOutcome(.cancelled, "the session host cancelled it")
            default: ToolCallOutcome(.failed, "the session host answered \(refusal.code.rawValue)")
            }
        case is ConversationClosingError: ToolCallOutcome(.cancelled, "the conversation was closing")
        case is ToolDeniedError: ToolCallOutcome(.denied, "the tool refused it")
        case is HostRefusedPresetError: ToolCallOutcome(.denied, "the session host does not count it as a preset")
        case let failure as ToolExtensionError where failure.code == "timeout": ToolCallOutcome(.timedOut, "the extension did not answer in time")
        case is ToolTimeoutError: ToolCallOutcome(.timedOut)
        case let failure as URLError where failure.code == .timedOut: ToolCallOutcome(.timedOut, "the request timed out")
        default: ToolCallOutcome(.failed)
        }
    }
}

struct ToolTimeoutError: Error, LocalizedError {
    var message: String
    var errorDescription: String? {
        message
    }
}

struct ConversationClosingError: Error, LocalizedError {
    var errorDescription: String? {
        "the conversation is closing"
    }
}

/// Redacts and bounds tool arguments, results, errors, and endpoint hosts before writing to a journal.
struct JournalRedaction: Sendable {
    static let argumentBytes = 1024, resultBytes = 512, errorBytes = 4096, fieldBytes = 256, fieldCount = 64

    /// Content-bearing tools whose successful results are journaled by size only (owner, 2026-10-31).
    static let contentTools: Set<AgentToolName> = [
        .fileRead, .fileList, .fileGrep, .fileFind, .fileShow, .memoryList, .memorySave, .memoryDelete,
        .skillList, .skillRead, .skillSave, .skillRemove, .conversationRead, .webFetch, .logRead,
        .crashList, .crashRead, .crashSymbolicate, .screenCapture, .screenReadTree, .screenInteract,
    ]

    let log: LogRedaction

    init(home: String?, installRoot: String?, names: [String] = []) {
        log = LogRedaction(home: home, installRoot: installRoot, names: names)
    }

    /// Walks JSON directly so huge payloads (e.g. file_write) are masked and cut per field before serialising.
    func arguments(_ arguments: JSONValue, tool _: String) -> String {
        log.text(summarized(arguments).canonicalJSON, limit: Self.argumentBytes)
    }

    private func summarized(_ value: JSONValue) -> JSONValue {
        switch value {
        case let .object(fields):
            var kept: [String: JSONValue] = [:]
            for key in fields.keys.sorted().prefix(Self.fieldCount) {
                guard let field = fields[key] else { continue }
                kept[key] = LogRedaction.isSecretName(key) && field != .null ? .string(LogRedaction.redacted) : summarized(field)
            }
            if fields.count > Self.fieldCount {
                kept["…"] = .string("\(fields.count - Self.fieldCount) more fields")
            }
            return .object(kept)
        case let .array(values):
            let overflow = values.count > Self.fieldCount ? [JSONValue.string("… \(values.count - Self.fieldCount) more")] : []
            return .array(values.prefix(Self.fieldCount).map(summarized) + overflow)
        case let .string(string): return .string(log.text(string, limit: Self.fieldBytes))
        default: return value
        }
    }

    func result(_ result: AgentToolResult, tool: String, isError: Bool) -> String {
        if !isError, let name = AgentToolName.canonical(tool), Self.contentTools.contains(name) {
            return Self.size(of: result)
        }
        let joined = result.content.map { block -> String in
            switch block {
            case let .text(text): text.text
            case let .image(image): "[image \(image.mimeType)]"
            case let .audio(audio): "[audio \(audio.mimeType)]"
            }
        }.joined(separator: "\n")
        return log.text(joined, limit: Self.resultBytes)
    }

    static func size(of result: AgentToolResult) -> String {
        var bytes = 0, lines = 0, images = 0, audioClips = 0
        for block in result.content {
            switch block {
            case let .text(text):
                bytes += text.text.utf8.count
                // Count trailing text without a newline as its own line.
                lines += text.text.count(where: \.isNewline) + (text.text.last.map { $0.isNewline ? 0 : 1 } ?? 0)
            case .image: images += 1
            case .audio: audioClips += 1
            }
        }
        let parts = [
            bytes > 0 || (images == 0 && audioClips == 0) ? "\(LogRedaction.grouped(bytes)) bytes in \(LogRedaction.grouped(lines)) \(lines == 1 ? "line" : "lines")" : nil,
            images > 0 ? "\(images) \(images == 1 ? "image" : "images")" : nil,
            audioClips > 0 ? "\(audioClips) \(audioClips == 1 ? "audio clip" : "audio clips")" : nil,
        ].compactMap(\.self)
        return "\"\(parts.joined(separator: ", "))\""
    }

    static func endpoint(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "-" }
        return PrivateShapes.isLocalHost(host) ? "local-endpoint" : host
    }
}

/// Asynchronous, redacted per-session diagnostic journal (`DiagnosticJournal`) for Settings ▸ Logs.
/// All state mutation, redaction, and file writes run on one serial utility queue so callers never block.
final class SessionJournal: @unchecked Sendable {
    enum Category: String { case session = "Session", model = "Model", tool = "Tool", approval = "Approval", compaction = "Compaction" }
    enum CompactionTrigger: String { case automatic, requested, tool }

    private struct Compaction {
        var trigger: CompactionTrigger
        var started: Date
        var nativeFailed = false, nativeAnswered = false
        var status: Int?
    }

    private struct WeakRef { weak var value: SessionJournal? }

    static let unfinishedTailBytes = 128 * 1024

    let sessionID: String
    let redaction: JournalRedaction
    private let file: DiagnosticJournal?
    private let queue = DispatchQueue(label: "wiki.qaq.apelin.agent.journal", qos: .utility)
    private let clock = DiagnosticJournal.formatter("HH:mm:ss.SSS")
    /// In-flight calls by call ID, oldest first, so providers reusing call IDs pair in order.
    private var calls: [String: [(tool: String, started: Date)]] = [:]
    private var outcomes: [String: ToolCallOutcome] = [:]
    private var approvals: [String: (call: String, tool: String, asked: Date)] = [:]
    @objc private dynamic var runs = 0
    private var run: (number: Int, started: Date, calls: Int)?
    private var compaction: Compaction?

    init(sessionID: String, file: DiagnosticJournal?, redaction: JournalRedaction) {
        self.sessionID = sessionID
        self.file = file
        self.redaction = redaction
        Self.liveLock.withLock { Self.live[ObjectIdentifier(self)] = WeakRef(value: self) }
    }

    deinit {
        Self.liveLock.withLock { Self.live[ObjectIdentifier(self)] = nil }
    }

    static func open(dataRoot: ApelinDataRoot, sessionID: String, installRoot: String?) -> SessionJournal {
        let redaction = JournalRedaction(home: dataRoot.home.path, installRoot: installRoot, names: PrivateShapes.currentHostName().map { [$0] } ?? [])
        let folder = dataRoot.agentJournals
        guard (try? DataFolder(root: dataRoot.url).makeLevels(to: folder)) != nil else {
            return SessionJournal(sessionID: sessionID, file: nil, redaction: redaction)
        }
        let journal = SessionJournal(sessionID: sessionID, file: DiagnosticJournal(folder: folder, name: sessionID), redaction: redaction)
        journal.queue.async { DiagnosticJournal.prune(folder: folder, sparing: sessionID) }
        return journal
    }

    func flush() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { done.resume() }
        }
    }

    @objc dynamic func drain() {
        queue.sync {}
    }

    func sessionOpened(_ configuration: AgentSessionConfiguration, model: Model, reopened: Bool, historyMessages: Int) {
        emit(.session) { journal in
            let provider = switch configuration.provider {
            case .registered: "registered"
            default: configuration.provider.storeID ?? "-"
            }
            let tier = configuration.serviceTier?.rawValue ?? "default"
            let limits = Self.limits(model, userLimits: configuration.modelLimits?.sanitized != nil)
            return "\(reopened ? "Reopened" : "Opened") session=\(journal.sessionID) project=\"\(configuration.project.name.rawValue)\" (\(configuration.project.id)) provider=\(provider) \(Self.describe(model)) \(limits) mode=\(configuration.approval.mode.rawValue) thinking=\(configuration.thinking.rawValue) tier=\(tier) history=\(historyMessages) messages"
        }
    }

    @objc dynamic func sessionOpenFailed(_ error: any Error) {
        let message = error.localizedDescription
        emit(.session, level: .error) { "Could not open session=\($0.sessionID): \($0.errorText(message))" }
    }

    func modelChanged(to model: Model, userLimits: Bool = false) {
        emit(.session) { _ in "Model is now \(Self.describe(model)) \(Self.limits(model, userLimits: userLimits))" }
    }

    func modeChanged(to mode: ApprovalMode) {
        emit(.session) { _ in "Approval mode is now \(mode.rawValue)" }
    }

    @objc dynamic func sessionClosed() {
        perform { journal, now in
            journal.interruptCalls(reason: "the conversation closed while it ran", at: now)
            journal.write(.session, "Closed session=\(journal.sessionID)", at: now)
        }
    }

    func runStarted(model: Model, messages: Int) {
        perform { journal, now in
            journal.runs += 1
            journal.run = (journal.runs, now, 0)
            journal.write(.model, "Run \(journal.runs) started \(Self.describe(model)) messages=\(messages)", at: now)
        }
    }

    func runEnded(_ reason: FinishReason) {
        perform { journal, now in
            guard let run = journal.run else { return }
            journal.run = nil
            journal.write(.model, "Run \(run.number) ended reason=\(reason.rawValue) duration=\(Self.seconds(since: run.started, to: now)) tools=\(run.calls)", level: reason == .failed ? .warning : .info, at: now)
        }
    }

    @objc dynamic func runFailed(_ message: String) {
        emit(.model, level: .error) { "Run\($0.run.map { " \($0.number)" } ?? "") failed: \($0.errorText(message))" }
    }

    func replyFailed(_ message: AssistantMessage) {
        emit(.model, level: .error) { journal in
            let failure = message.providerFailure
            let error = message.errorMessage ?? failure?.message ?? "the provider returned an error"
            return "Reply failed \(Self.failureFields(failure)) model=\(Self.token(message.model)) api=\(Self.token(message.api)) error=\(journal.errorText(error))"
        }
    }

    @objc dynamic func retrying(attempt: Int, delayMs: UInt64, reason: String) {
        emit(.model, level: .warning) { "Retrying the request (attempt \(attempt + 2)) in \(LogRedaction.grouped(Int(delayMs))) ms: \($0.errorText(reason))" }
    }

    @objc dynamic func waitingForNetwork() {
        emit(.model, level: .warning) { _ in "Waiting for the network before the request goes again" }
    }

    @objc dynamic func replyDiscarded() {
        emit(.model) { _ in "Discarded a partial reply; the request goes again" }
    }

    @objc dynamic func titleFailed(_ error: any Error) {
        let message = error.localizedDescription
        emit(.model, level: .warning) { "Title request failed: \($0.errorText(message))" }
    }

    func requestFailed(_ message: AssistantMessage, model: Model) {
        perform { journal, now in
            let failure = message.providerFailure
            journal.compaction?.status = failure?.httpStatus ?? journal.compaction?.status
            let error = failure?.message ?? message.errorMessage ?? "unknown error"
            journal.write(.model, "Request failed \(Self.failureFields(failure)) \(Self.describe(model)) error=\(journal.errorText(error))", level: .warning, at: now)
        }
    }

    func toolStarted(id: String, name: String, arguments: JSONValue) {
        perform { journal, now in
            journal.calls[id, default: []].append((name, now))
            journal.run?.calls += 1
            journal.write(.tool, "Started call=\(Self.token(id)) tool=\(Self.token(name)) session=\(journal.sessionID) at=\(journal.time(now)) arguments=\(journal.redaction.arguments(arguments, tool: name))", at: now)
        }
    }

    func note(_ outcome: ToolCallOutcome, for id: String) {
        perform { journal, _ in journal.outcomes[id] = journal.outcomes[id] ?? outcome }
    }

    func toolEnded(id: String, name: String, result: AgentToolResult, isError: Bool, runStopped: Bool) {
        perform { journal, now in
            let call = journal.calls[id]?.isEmpty == false ? journal.calls[id]?.removeFirst() : nil
            if journal.calls[id]?.isEmpty == true {
                journal.calls[id] = nil
            }
            let outcome = journal.outcomes.removeValue(forKey: id) ?? (isError
                ? (runStopped ? ToolCallOutcome(.cancelled, "the run was stopped") : ToolCallOutcome(.failed))
                : ToolCallOutcome(.succeeded))
            let timing = call.map { "started=\(journal.time($0.started)) ended=\(journal.time(now)) duration=\(Self.seconds(since: $0.started, to: now))" } ?? "ended=\(journal.time(now))"
            let detail = outcome.detail.map { " detail=\"\($0)\"" } ?? ""
            let kept = journal.redaction.result(result, tool: name, isError: isError)
            journal.write(.tool, "Ended call=\(Self.token(id)) tool=\(Self.token(name)) session=\(journal.sessionID) status=\(outcome.status.rawValue) \(timing)\(detail) result=\(kept)", level: outcome.status.level, at: now)
        }
    }

    @objc dynamic func interruptOpenCalls(reason: String) {
        perform { $0.interruptCalls(reason: reason, at: $1) }
    }

    @objc private dynamic func interruptCalls(reason: String, at now: Date) {
        let open = calls.flatMap { id, calls in calls.map { (id: id, tool: $0.tool, started: $0.started) } }.sorted { $0.started < $1.started }
        calls.removeAll()
        outcomes.removeAll()
        for call in open {
            write(.tool, "Ended call=\(Self.token(call.id)) tool=\(Self.token(call.tool)) session=\(sessionID) status=interrupted started=\(time(call.started)) ended=\(time(now)) duration=\(Self.seconds(since: call.started, to: now)) detail=\"\(reason)\"", level: .error, at: now)
        }
    }

    /// Marks any calls started by an earlier crashed worker process as interrupted.
    @objc dynamic func closeUnfinishedCalls() {
        guard let file else { return }
        perform { journal, now in
            for call in Self.unfinishedCalls(in: file.tail(bytes: Self.unfinishedTailBytes), session: journal.sessionID) {
                journal.write(.tool, "Ended call=\(call.id) tool=\(call.tool) session=\(journal.sessionID) status=interrupted detail=\"the process that ran it ended before the call did; found when the conversation opened again\"", level: .error, at: now)
            }
        }
    }

    static func unfinishedCalls(in text: String, session: String) -> [(id: String, tool: String)] {
        var open: [(id: String, tool: String)] = []
        for line in text.split(separator: "\n") {
            guard line.hasPrefix("* |") else { continue }
            let parts = line.dropFirst(3).split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let message = parts[2].first == " " ? parts[2].dropFirst() : parts[2]
            let isStart = message.hasPrefix("Started call=")
            guard isStart || message.hasPrefix("Ended call=") else { continue }
            let fields = message.split(separator: " ", maxSplits: 4)
            guard fields.count >= 4, fields[2].hasPrefix("tool="), fields[3] == "session=\(session)" else { continue }
            let id = String(fields[1].dropFirst("call=".count))
            if isStart {
                open.append((id, String(fields[2].dropFirst("tool=".count))))
            } else if let index = open.firstIndex(where: { $0.id == id }) {
                open.remove(at: index)
            }
        }
        return open
    }

    func record(_ event: AgentSessionEvent) {
        switch event {
        case let .approvalRequested(request): approvalAsked(request)
        case let .approvalResolved(id, decision): approvalResolved(id: id, decision: decision)
        default: break
        }
    }

    func approvalAsked(_ request: ApprovalRequest) {
        perform { journal, now in
            journal.approvals[request.id] = (request.toolCallID, request.tool, now)
            journal.write(.approval, "Asked approval=\(Self.token(request.id)) call=\(Self.token(request.toolCallID)) tool=\(Self.token(request.tool)) reason=\"\(journal.redaction.log.text(request.reason, limit: JournalRedaction.argumentBytes))\"", at: now)
        }
    }

    func approvalResolved(id: String, decision: ApprovalDecision) {
        perform { journal, now in
            let asked = journal.approvals.removeValue(forKey: id)
            let answer = switch decision {
            case .approve(.once): "approved once"
            case .approve(.session): "approved for the session"
            case let .deny(reason): "denied" + (reason.map { ": " + journal.redaction.log.text($0, limit: JournalRedaction.argumentBytes) } ?? "")
            }
            let context = asked.map { " call=\(Self.token($0.call)) tool=\(Self.token($0.tool)) after=\(Self.seconds(since: $0.asked, to: now))" } ?? ""
            journal.write(.approval, "Resolved approval=\(Self.token(id))\(context) decision=\"\(answer)\"", at: now)
        }
    }

    func contextNoted(percent: Int, usage: AgentContextUsage, call: String) {
        emit(.compaction) { _ in "Suggested call=\(Self.token(call)) full=\(percent)% tokens≈\(LogRedaction.grouped(usage.tokens)) window=\(LogRedaction.grouped(usage.window))" }
    }

    func compactionStarted(_ trigger: CompactionTrigger, model: Model, messages: Int, usage: AgentContextUsage) {
        perform { journal, now in
            journal.compaction = Compaction(trigger: trigger, started: now)
            journal.write(.compaction, "Started trigger=\(trigger.rawValue) messages=\(messages) tokens≈\(LogRedaction.grouped(usage.tokens)) window=\(LogRedaction.grouped(usage.window)) \(Self.describe(model))", at: now)
        }
    }

    func compactionEnded(_ outcome: AgentContextCompactionOutcome, usage: AgentContextUsage, nativeSummary: Bool, stopped: Bool) {
        perform { journal, now in
            guard let compaction = journal.compaction else { return }
            journal.compaction = nil
            let fields = "trigger=\(compaction.trigger.rawValue) duration=\(Self.seconds(since: compaction.started, to: now))"
            let (level, text): (DiagnosticLevel, String) = switch outcome {
            case let .compacted(count, _):
                // A native summary kwwk set aside as too large is not a native compaction.
                (.info, "Ended outcome=compacted \(fields) summary=\(nativeSummary ? "native" : compaction.nativeAnswered ? "local native=too-large" : "local") messages=\(count) tokens≈\(LogRedaction.grouped(usage.tokens))")
            case let .refusedTooFewMessages(count): (.info, "Ended outcome=tooShort \(fields) messages=\(count)")
            case .failed where stopped: (.info, "Ended outcome=cancelled \(fields)")
            case .refusedAgentBusy: (.error, "Failed \(fields) error=\"the chat was busy\"")
            case let .failed(reason):
                (.error, "Failed \(fields) summary=\(compaction.nativeFailed ? "native" : "local")\(compaction.status.map { " status=\($0)" } ?? "") error=\(journal.errorText(reason))")
            }
            journal.write(.compaction, text, level: level, at: now)
        }
    }

    func observingCompaction(_ configuration: AgentContextCompactionConfig) -> AgentContextCompactionConfig {
        guard let native = configuration.nativeCompaction else { return configuration }
        var configuration = configuration
        configuration.nativeCompaction = { [weak self] model, context, instructions, options in
            let started = Date()
            let routed = await (APIRegistry.shared.provider(scope: model.provider, api: model.api) as? any NativeCompactionProvider)?.supportsNativeCompaction(for: model) == true
            do {
                let result = try await native(model, context, instructions, options)
                if result != nil || routed {
                    let summarised = result != nil
                    self?.perform { journal, now in
                        journal.compaction?.nativeAnswered = summarised
                        let fields = "\(Self.describe(model)) duration=\(Self.seconds(since: started, to: now))"
                        journal.write(.compaction, summarised ? "Native compaction answered \(fields)" : "Native compaction brought no summary back; kwwk summarises instead \(fields)", at: now)
                    }
                }
                return result
            } catch {
                let failure = error as? ProviderFailure
                let message = failure?.message ?? error.localizedDescription
                self?.perform { journal, now in
                    journal.compaction?.nativeFailed = true
                    journal.compaction?.status = failure?.httpStatus ?? journal.compaction?.status
                    journal.write(.compaction, "Native compaction failed \(Self.failureFields(failure)) \(Self.describe(model)) duration=\(Self.seconds(since: started, to: now)) error=\(journal.errorText(message))", level: .warning, at: now)
                }
                throw error
            }
        }
        return configuration
    }

    private func perform(_ work: @escaping @Sendable (SessionJournal, Date) -> Void) {
        let now = Date()
        queue.async { work(self, now) }
    }

    private func emit(_ category: Category, level: DiagnosticLevel = .info, _ message: @escaping @Sendable (SessionJournal) -> String) {
        perform { $0.write(category, message($0), level: level, at: $1) }
    }

    private func write(_ category: Category, _ message: String, level: DiagnosticLevel = .info, at date: Date = Date()) {
        file?.write(category.rawValue, redaction.log.redacted(message), level: level, date: date)
    }

    @objc private dynamic func errorText(_ text: String) -> String {
        "\"\(redaction.log.text(text, limit: JournalRedaction.errorBytes))\""
    }

    @objc private dynamic func time(_ date: Date) -> String {
        clock.string(from: date)
    }

    @objc dynamic static func token(_ id: String) -> String {
        id.isEmpty ? "-" : String(id.map { $0.isWhitespace || $0.isNewline || $0 == "|" ? "_" : $0 })
    }

    static func describe(_ model: Model) -> String {
        "model=\(token(model.id)) api=\(token(model.api)) host=\(token(JournalRedaction.endpoint(URL(string: model.baseURL)?.host)))"
    }

    static func limits(_ model: Model, userLimits: Bool) -> String {
        let output = OutputTokenPolicy.automaticLimit(for: model).map(LogRedaction.grouped) ?? "-"
        return "window=\(LogRedaction.grouped(model.contextWindow)) output=\(output)\(userLimits ? " limits=user" : "")"
    }

    private static func failureFields(_ failure: ProviderFailure?) -> String {
        (["status=\(failure?.httpStatus.map(String.init) ?? "-")", failure?.providerCode.map { "code=\(token($0))" }, failure?.requestId.map { "request=\(token($0))" }] as [String?]).compactMap(\.self).joined(separator: " ")
    }

    @objc dynamic static func seconds(since start: Date, to end: Date = Date()) -> String {
        String(format: "%.3fs", max(0, end.timeIntervalSince(start)))
    }

    @objc dynamic static func interruptAll(reason: String) {
        for journal in liveLock.withLock({ live.values.compactMap(\.value) }) {
            journal.interruptOpenCalls(reason: reason)
            journal.drain()
        }
    }

    private static let liveLock = NSLock()
    private nonisolated(unsafe) static var live: [ObjectIdentifier: WeakRef] = [:]
}
