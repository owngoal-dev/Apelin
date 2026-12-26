import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation

/// Folds ordered host events into visible rows with deterministic IDs.
/// Incremental `append` matches rebuilding from all events at the same `now`.
struct ChatTranscript {
    var messages: [ChatMessage] = []
    var isWorking = false
    var isCompacting = false
    var isActive: Bool {
        isWorking || isCompacting
    }

    var approvalIDs: [UUID: String] = [:]
    private(set) var quietDeadline: Date?
    private(set) var eventCount = 0
    static let quietInterval: TimeInterval = 1.5

    private var rows: [ChatMessage] = []
    private var firstRows: [UUID: Int] = [:]
    private var queued: [ChatMessage] = []
    private var lastEventTime: Date?
    private var thinking: (index: Int, started: Date)?
    private var assistant: Int?
    private var toolRows: [String: Int] = [:]
    private var callReasons: [String: String] = [:]
    private var unanswered: UUID?
    private var receivedTokens: Int?
    /// Streaming attempt range so `messageDiscarded` rolls back partial rows without duplicating replies.
    private var attempt: (rows: Int, unanswered: UUID?)?
    private var recovery: ChatMessage.Recovery?

    private static let endsAttempt: Set<String> = [
        "prompt", "steer", "message", "toolCall", "toolResult", "approvalRequested", "approvalResolved",
        "error", "finished", "compactionStarted", "compactionFinished", TaskEvent.stateKind,
    ]
    private static let endsRecovery = endsAttempt.union(["messageStarted", "thinking", "toolCallPreparing", "text"])

    init() {}

    init(
        events: [TaskEvent], sending: [ComposerDraft] = [], conversationTitle: (String) -> String? = { _ in nil },
        now: Date? = nil, attachment: (AgentAttachment) -> ComposerAttachment?,
    ) {
        append(events, sending: sending, conversationTitle: conversationTitle, now: now, attachment: attachment)
    }

    mutating func append(
        _ events: some Collection<TaskEvent>, sending: [ComposerDraft] = [], conversationTitle: (String) -> String? = { _ in nil },
        now: Date? = nil, attachment: (AgentAttachment) -> ComposerAttachment?,
    ) {
        // Key by event position because reopened sessions restart seq numbering (`ChatRecord.reopen`).
        for (index, event) in zip(eventCount..., events) {
            let payload = event.payload
            let text = payload?["text"]?.stringValue ?? ""
            let id = Self.rowID("event:\(index)")
            lastEventTime = event.time
            attempt = Self.endsAttempt.contains(event.kind) ? nil : attempt
            recovery = Self.endsRecovery.contains(event.kind) ? nil : recovery
            switch event.kind {
            case "prompt", "steer":
                finishThinking(at: event.time)
                assistant = nil
                let messageID = Self.userMessageID(of: event) ?? id
                queued.removeAll { $0.id == messageID }
                if firstRows[messageID] == nil {
                    var message = Self.userMessage(id: messageID, text: text, payload: payload, attachment: attachment)
                    message.sender = payload?["from"]?.stringValue.map { Self.senderLine(conversationTitle($0)) }
                    add(message)
                }
                (unanswered, isWorking) = (messageID, true)
            case "queued":
                guard let messageID = Self.userMessageID(of: event),
                      firstRows[messageID] == nil, !queued.contains(where: { $0.id == messageID }) else { break }
                var message = Self.userMessage(id: messageID, text: text, payload: payload, attachment: attachment)
                message.isQueued = true
                queued.append(message)
            case "queueDropped":
                let ids = Self.identifiers(in: payload?["ids"])
                queued.removeAll { ids.contains($0.id) }
            case "messageStarted":
                assistant = nil
                finishThinking(at: event.time)
                attempt = (rows.count, unanswered)
                startThinking(id: id, at: event.time)
                isWorking = true
            case "messageDiscarded":
                guard let attempt else { break }
                rows.removeSubrange(attempt.rows...)
                firstRows = firstRows.filter { $0.value < attempt.rows }
                (thinking, assistant, unanswered, self.attempt) = (nil, nil, attempt.unanswered, nil)
            case "reconnecting", "waitingForNetwork":
                recovery = event.kind == "reconnecting" ? .reconnecting : .waitingForNetwork
            case "thinking", "toolCallPreparing":
                if thinking == nil {
                    startThinking(id: id, at: event.time)
                }
                if event.kind == "thinking", let thinking {
                    rows[thinking.index].text += text
                }
            case "text", "message":
                finishThinking(at: event.time)
                guard !text.isEmpty else { break }
                unanswered = nil
                if assistant == nil {
                    assistant = rows.count
                    add(ChatMessage(id: id, role: .assistant, text: ""))
                }
                rows[assistant!].text = event.kind == "message" ? text : rows[assistant!].text + text
            case "toolCall":
                if thinking == nil, Self.standInAnchor(after: rows, unanswered: unanswered) != nil {
                    startThinking(id: id, at: event.time)
                }
                finishThinking(at: event.time)
                (assistant, unanswered) = (nil, nil)
                guard let toolID = payload?["id"]?.stringValue else { break }
                toolRows[toolID] = rows.count
                let (name, arguments) = (payload?["tool"]?.stringValue ?? "", payload?["arguments"]?.stringValue)
                let parsed = Self.decodeJSON(arguments)
                var row = ChatMessage(id: id, role: .tool, text: Self.toolTitle(name, values: parsed))
                (row.detail, row.awaitsResult, row.banner) = (arguments ?? "", true, ToolCallBanner(tool: name, arguments: arguments, title: row.text))
                if let reason = parsed?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                    callReasons[toolID] = reason
                }
                add(row)
            case "toolResult":
                if let toolID = payload?["id"]?.stringValue, let index = toolRows[toolID] {
                    let output = payload?["output"]?.stringValue ?? ""
                    rows[index].detail += "\n\n" + output
                    rows[index].awaitsResult = false
                    if rows[index].banner?.file != nil, payload?["isError"]?.boolValue != true {
                        rows[index].banner?.change = ToolCallBanner.lineChange(in: output)
                    }
                }
                let files = Self.attachments(in: payload?["attachments"])
                guard !files.isEmpty else { break }
                add(ChatMessage(id: id, role: .assistant, text: "", attachments: ComposerAttachment.merging(files, read: attachment)))
                unanswered = id
            case "approvalRequested":
                guard let approvalID = payload?["approvalID"]?.stringValue else { break }
                let rowID = Self.rowID(approvalID)
                approvalIDs[rowID] = approvalID
                let title = ApprovalCardText.title(payload)
                    ?? Self.toolTitle(payload?["tool"]?.stringValue ?? "", values: Self.decodeJSON(payload?["arguments"]?.stringValue))
                let callReason = payload?["toolCallID"]?.stringValue.flatMap { callReasons[$0] }
                var request = ChatMessage(id: rowID, role: .approval(nil), text: title + "\n\n" + ApprovalCardText.detail(payload, title: title, callReason: callReason))
                request.runsAsRoot = ApprovalCardText.isRoot(payload)
                request.isScreenControl = payload?["detail"]?[ScreenConsent.detailKey] != nil
                request.approvalSections = ApprovalCardText.sections(payload, title: title, callReason: callReason)
                add(request)
            case "approvalResolved":
                guard let approvalID = payload?["approvalID"]?.stringValue, let index = firstRows[Self.rowID(approvalID)] else { break }
                rows[index].role = .approval(payload?["decision"]?.stringValue == "approve" ? .approve : .deny)
            case "error":
                let message = payload?["message"]?.stringValue.map(ErrorDescription.localized) ?? ""
                var row = ChatMessage(id: id, role: .assistant, text: message)
                row.failure = ChatFailure(message: message, reason: payload?["reason"]?.stringValue.map(ApelinError.Reason.init(rawValue:)))
                add(row)
            case "received":
                receivedTokens = payload?["tokens"]?.doubleValue.map { Int($0) }
            case "finished",
                 TaskEvent.stateKind where Self.endsTask(event):
                finishThinking(at: event.time)
                assistant = event.kind == "finished" ? nil : assistant
                isCompacting = event.kind == "finished" ? isCompacting : false
                (isWorking, receivedTokens) = (false, nil)
            case "compactionStarted":
                isCompacting = true
            case "compactionFinished":
                isCompacting = false
                guard payload?["outcome"]?.stringValue == AgentCompactionResult.Outcome.compacted.rawValue else { break }
                assistant = nil
                add(ChatMessage(id: id, role: .compaction, text: payload?["summary"]?.stringValue ?? ""))
                unanswered = isWorking ? id : unanswered
            default: break
            }
        }
        eventCount += events.count
        show(sending: sending, now: now)
    }

    private mutating func show(sending: [ComposerDraft], now: Date?) {
        messages = Self.presentationRows(rows)
        quietDeadline = nil
        if isWorking {
            if let unanswered, messages.last?.id == unanswered {
                messages.append(Self.standIn(after: unanswered))
            } else if let reply = Self.standInAnchor(after: messages, unanswered: unanswered), let last = lastEventTime {
                let deadline = last.addingTimeInterval(Self.quietInterval)
                if let now, now >= deadline {
                    messages.append(Self.standIn(after: reply))
                } else {
                    quietDeadline = deadline
                }
            }
            Self.keepTrailingSummaryRunning(&messages, receivedTokens: receivedTokens, recovery: recovery)
        }
        messages += queued
        // First optimistic send to an idle chat starts its turn with the same stand-in ID its echo will take.
        var startsTurn = !isWorking
        for draft in sending where !messages.contains(where: { $0.id == draft.id }) {
            var message = ChatMessage(id: draft.id, role: .user, text: draft.text, attachments: draft.attachments)
            message.isQueued = !startsTurn
            messages.append(message)
            if startsTurn {
                messages.append(Self.standIn(after: draft.id))
                startsTurn = false
            }
        }
    }

    private mutating func add(_ row: ChatMessage) {
        firstRows[row.id] = firstRows[row.id] ?? rows.count
        rows.append(row)
    }

    private static func userMessage(
        id: UUID, text: String, payload: JSONValue?, attachment: (AgentAttachment) -> ComposerAttachment?,
    ) -> ChatMessage {
        ChatMessage(id: id, role: .user, text: text, attachments: ComposerAttachment.merging(attachments(in: payload?["attachments"]), read: attachment))
    }

    /// Reads an attachment array strictly (all valid or empty), avoiding JSON round-trip decoding.
    static func attachments(in value: JSONValue?) -> [AgentAttachment] {
        guard case let .array(items)? = value else { return [] }
        let files = items.compactMap { item -> AgentAttachment? in
            guard let path = item["path"]?.stringValue, let name = item["name"]?.stringValue,
                  let mimeType = item["mimeType"]?.stringValue else { return nil }
            guard let video = item["video"], video != .null else { return AgentAttachment(path: path, name: name, mimeType: mimeType) }
            return (try? video.decode(AgentVideoPart.self)).map { AgentAttachment(path: path, name: name, mimeType: mimeType, video: $0) }
        }
        return files.count == items.count ? files : []
    }

    static func identifiers(in value: JSONValue?) -> Set<UUID> {
        guard case let .array(items)? = value else { return [] }
        let ids = items.compactMap { $0.stringValue.flatMap(UUID.init(uuidString:)) }
        return ids.count == items.count ? Set(ids) : []
    }

    static func userMessageID(of event: TaskEvent) -> UUID? {
        guard ["prompt", "steer", "queued"].contains(event.kind) else { return nil }
        return event.payload?["id"]?.stringValue.flatMap(UUID.init(uuidString:))
    }

    static func endsTask(_ event: TaskEvent) -> Bool {
        event.kind == TaskEvent.stateKind
            && event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))?.isTerminal == true
    }

    private static func keepTrailingSummaryRunning(_ rows: inout [ChatMessage], receivedTokens: Int?, recovery: ChatMessage.Recovery?) {
        guard let index = rows.lastIndex(where: { !$0.role.needsApproval }) else { return }
        guard case let .thinking(_, tools) = rows[index].role else {
            guard receivedTokens != nil, rows[index].role == .assistant,
                  let summary = rows[..<index].lastIndex(where: { $0.role != .assistant }),
                  case .thinking = rows[summary].role else { return }
            (rows[summary].receivedTokens, rows[summary].receivedSettles) = (receivedTokens, true)
            return
        }
        rows[index].role = .thinking(seconds: nil, tools: tools)
        rows[index].runningTools = rows[index].trace.count(where: \.awaitsResult)
        rows[index].receivedTokens = receivedTokens
        rows[index].banner = rows[index].trace.last { $0.role == .tool }?.banner
        rows[index].recovery = recovery
    }

    private static func standIn(after row: UUID) -> ChatMessage {
        ChatMessage(id: rowID("answer:\(row)"), role: .thinking(seconds: nil, tools: 0), text: "")
    }

    /// Folds thoughts, tool calls and approvals between replies into one summary row.
    static func presentationRows(_ messages: [ChatMessage]) -> [ChatMessage] {
        var combined: [ChatMessage] = []
        var summary: Int?
        for (index, message) in messages.enumerated() {
            switch message.role {
            case let .thinking(seconds, _):
                let isEmpty = seconds != nil && message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if let summary, case let .thinking(previousSeconds, tools) = combined[summary].role {
                    combined[summary].role = .thinking(seconds: previousSeconds.flatMap { e in seconds.map { e + $0 } }, tools: tools)
                    guard !isEmpty else { break }
                    combined[summary].text = [combined[summary].text, message.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    combined[summary].trace.append(message)
                } else {
                    guard !isEmpty || (messages.indices.contains(index + 1) && (messages[index + 1].role == .tool || messages[index + 1].role.isApproval)) else { break }
                    summary = combined.count
                    var header = message
                    (header.role, header.trace) = (.thinking(seconds: seconds, tools: 0), isEmpty ? [] : [message])
                    combined.append(header)
                }
            case .tool, .approval:
                let index = summary ?? {
                    combined.append(ChatMessage(id: Self.rowID("trace:\(message.id)"), role: .thinking(seconds: 0, tools: 0), text: ""))
                    return combined.count - 1
                }()
                summary = index
                combined[index].trace.append(message)
                if case let .thinking(seconds, _) = combined[index].role {
                    combined[index].role = .thinking(seconds: seconds, tools: combined[index].trace.count(where: { $0.role == .tool }))
                }
                if message.role.needsApproval {
                    combined.append(message)
                }
            case .user, .assistant, .compaction:
                summary = nil
                combined.append(message)
            }
        }
        return combined.filter {
            guard case let .thinking(seconds?, tools) = $0.role else { return true }
            return seconds > 0 || tools > 0
        }
    }

    private static func standInAnchor(after rows: [ChatMessage], unanswered: UUID?) -> UUID? {
        guard let last = rows.last, last.id == unanswered || last.role == .assistant else { return nil }
        return last.id
    }

    private mutating func startThinking(id: UUID, at date: Date) {
        let anchor = Self.standInAnchor(after: rows, unanswered: unanswered) ?? unanswered
        (thinking, unanswered) = ((rows.count, date), nil)
        add(anchor.map(Self.standIn(after:)) ?? ChatMessage(id: id, role: .thinking(seconds: nil, tools: 0), text: ""))
    }

    private mutating func finishThinking(at date: Date) {
        guard let thinking else { return }
        rows[thinking.index].role = .thinking(seconds: max(0, Int(date.timeIntervalSince(thinking.started))), tools: 0)
        self.thinking = nil
    }

    static func senderLine(_ title: String?) -> String {
        guard let title, !title.isEmpty else { return String(localized: "From another chat") }
        return String(localized: "From \(title)")
    }

    private static func decodeJSON(_ raw: String?) -> JSONValue? {
        raw.flatMap { try? JSONCoding.decode(JSONValue.self, from: Data($0.utf8)) }
    }

    private static func toolTitle(_ name: String, values: JSONValue?) -> String {
        guard let tool = AgentToolName.canonical(name) else {
            return name.replacingOccurrences(of: "_", with: " ").capitalized
        }
        let path = values?["path"]?.stringValue ?? ""
        switch tool {
        case .fileRead: return path.isEmpty ? String(localized: "Read a file") : String(localized: "Read \(path)")
        case .fileWrite, .fileCreate: return path.isEmpty ? String(localized: "Write a file") : String(localized: "Write \(path)")
        case .fileEdit: return path.isEmpty ? String(localized: "Edit a file") : String(localized: "Edit \(path)")
        case .fileList: return String(localized: "List files")
        case .fileGrep, .fileFind: return String(localized: "Search files")
        case .fileShow:
            guard case let .array(items)? = values?["paths"] else { return String(localized: "Show a file") }
            let paths = items.compactMap(\.stringValue)
            return paths.count > 1 ? String(localized: "Show \(paths.count) files") : (paths.first.map { String(localized: "Show \($0)") } ?? String(localized: "Show a file"))
        case .fileExtract: return String(localized: "Unpack an archive")
        case .shellRun: return String(localized: "Run a command")
        case .sdkAnalyzeFramework, .sdkReadHeader: return String(localized: "Read the SDK")
        case .projectBuild: return String(localized: "Build the project")
        case .packageInstall: return String(localized: "Install the package")
        case .packageRemove: return String(localized: "Remove the package")
        case .packageList: return String(localized: "List installed packages")
        case .packagePublish: return String(localized: "Publish to the package repository")
        case .packageRelease: return String(localized: "Publish a GitHub release")
        case .packageConfirmLoaded: return String(localized: "Check the tweak loaded")
        case .screenCapture: return String(localized: "Capture the screen")
        case .screenReadTree: return String(localized: "Inspect the screen")
        case .screenInteract: return String(localized: "Interact with the screen")
        case .logRead: return String(localized: "Read logs")
        case .crashList, .crashRead: return String(localized: "Read crash reports")
        case .crashSymbolicate: return String(localized: "Symbolicate a crash")
        case .deviceRespring: return String(localized: "Restart SpringBoard")
        case .memoryList: return String(localized: "Read memories")
        case .memorySave: return String(localized: "Save a memory")
        case .memoryDelete: return String(localized: "Delete a memory")
        case .skillList: return String(localized: "List skills")
        case .skillRead: return String(localized: "Read a skill")
        case .skillSave: return String(localized: "Save a skill")
        case .skillRemove: return String(localized: "Remove a skill")
        case .projectCheckDistribution: return String(localized: "Check for distribution")
        case .gitStatus: return String(localized: "Check the repository")
        case .gitDiff: return String(localized: "Read the changes")
        case .gitStage: return String(localized: "Stage changes")
        case .gitUnstage: return String(localized: "Unstage changes")
        case .gitCommit: return String(localized: "Commit changes")
        case .gitInit: return String(localized: "Create repository")
        case .gitFetch: return String(localized: "Fetch from the remote")
        case .gitPull: return String(localized: "Pull from the remote")
        case .gitPush: return String(localized: "Push to the remote")
        case .gitClone: return String(localized: "Import the repository")
        case .gitSquash: return String(localized: "Squash commits")
        case .gitRemoteList: return String(localized: "List the remotes")
        case .gitRemoteSet: return String(localized: "Set a remote")
        case .gitRemoteRemove: return String(localized: "Remove a remote")
        case .gitResetToRemote: return String(localized: "Reset to the remote")
        case .gitReadSettings: return String(localized: "Read the Git settings")
        case .gitSetAuthor: return String(localized: "Set the commit author")
        case .gitSaveCredential: return String(localized: "Save a Git credential")
        case .gitRemoveCredential: return String(localized: "Remove a Git credential")
        case .gitCreateRepository: return String(localized: "Create a GitHub repository")
        case .gitForkRepository: return String(localized: "Fork a GitHub repository")
        case .gitCreateIssue: return String(localized: "Create a GitHub issue")
        case .gitCommentIssue: return String(localized: "Comment on a GitHub issue")
        case .gitListWorkflows: return String(localized: "List GitHub workflows")
        case .gitRunWorkflow: return String(localized: "Run a GitHub workflow")
        case .gitListWorkflowRuns: return String(localized: "List workflow runs")
        case .conversationCreate: return String(localized: "Create a chat")
        case .conversationSend: return String(localized: "Send to a chat")
        case .conversationList: return String(localized: "List chats")
        case .conversationRead: return String(localized: "Read a chat")
        case .conversationStop: return String(localized: "Stop a chat")
        case .conversationCompact: return String(localized: "Compact the context")
        case .modelList: return String(localized: "List models")
        case .notificationSend: return String(localized: "Send a notification")
        case .webFetch:
            let host = values?["url"]?.stringValue.flatMap { URLComponents(string: $0)?.host } ?? ""
            return host.isEmpty ? String(localized: "Read a webpage") : String(localized: "Read \(host)")
        case .feedbackSend: return String(localized: "Send feedback")
        case .feedbackRead: return String(localized: "Read a feedback issue")
        case .feedbackEdit: return String(localized: "Edit a feedback issue")
        case .toolchainList: return String(localized: "List toolchains")
        case .sdkList: return String(localized: "List SDKs")
        case .toolchainSetup: return String(localized: "Set up a toolchain")
        case .sdkImport: return String(localized: "Import an SDK")
        case .toolchainSelfTest: return String(localized: "Test the toolchain")
        case .projectSetEnvironment: return String(localized: "Switch the toolchain or SDK")
        case .templateList: return String(localized: "List project templates")
        case .projectList: return String(localized: "List projects")
        case .projectRename: return String(localized: "Rename the project")
        case .projectDelete: return String(localized: "Delete a project")
        case .projectCreate:
            let project = values?["name"]?.stringValue ?? ""
            return project.isEmpty ? String(localized: "Create a project") : String(localized: "Create \(project)")
        }
    }

    private static func rowID(_ value: String) -> UUID {
        let b = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
