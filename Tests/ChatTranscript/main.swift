import ApelinCore
import ApelinProtocol
import Foundation

func check(_ ok: Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    precondition(ok, message, file: file, line: line)
}

func event(_ seq: UInt64, _ kind: String, _ values: [String: JSONValue?] = [:], at time: Date? = nil) -> TaskEvent {
    TaskEvent(seq: EventSeq(seq), kind: kind, time: time ?? Date(timeIntervalSince1970: Double(seq)), payload: .object(values.compactMapValues { $0 }))
}

func prompt(_ seq: UInt64, _ text: String, id: UUID? = nil, from: String? = nil, at time: Date? = nil) -> TaskEvent {
    event(seq, "prompt", ["text": .string(text), "id": id.map { .string($0.uuidString) }, "from": from.map(JSONValue.string)], at: time)
}

func textEvent(_ seq: UInt64, _ kind: String, _ text: String, at time: Date? = nil) -> TaskEvent {
    event(seq, kind, ["text": .string(text)], at: time)
}

func stateEvent(_ seq: UInt64, _ state: TaskState, message: String? = nil, at time: Date? = nil) -> TaskEvent {
    event(seq, TaskEvent.stateKind, ["state": .string(state.rawValue), "message": message.map(JSONValue.string)], at: time)
}

func toolCall(_ seq: UInt64, _ id: String, _ tool: String, _ arguments: String = "{}", at time: Date? = nil) -> TaskEvent {
    event(seq, "toolCall", ["id": .string(id), "tool": .string(tool), "arguments": .string(arguments)], at: time)
}

func toolResult(_ seq: UInt64, _ id: String, _ output: String = "", tool: String? = nil, isError: Bool? = nil, attachments: JSONValue? = nil, at time: Date? = nil) -> TaskEvent {
    event(seq, "toolResult", ["id": .string(id), "output": output.isEmpty ? nil : .string(output), "tool": tool.map(JSONValue.string), "isError": isError.map(JSONValue.bool), "attachments": attachments], at: time)
}

func approvalReq(_ seq: UInt64, _ id: String, _ tool: String = "shell_run", args: String = "{}", at time: Date? = nil) -> TaskEvent {
    event(seq, "approvalRequested", ["approvalID": .string(id), "tool": .string(tool), "arguments": .string(args)], at: time)
}

func approvalRes(_ seq: UInt64, _ id: String, _ decision: String, at time: Date? = nil) -> TaskEvent {
    event(seq, "approvalResolved", ["approvalID": .string(id), "decision": .string(decision)], at: time)
}

func transcript(_ events: [TaskEvent], sending: [ComposerDraft] = [], conversationTitle: (String) -> String? = { _ in nil }, now: Date? = nil, attachment: (AgentAttachment) -> ComposerAttachment? = { _ in nil }) -> ChatTranscript {
    ChatTranscript(events: events, sending: sending, conversationTitle: conversationTitle, now: now, attachment: attachment)
}

func jsonValue(_ raw: String) -> JSONValue {
    try! JSONCoding.decode(JSONValue.self, from: Data(raw.utf8))
}

func jsonString(_ values: [String: JSONValue]) -> String {
    String(decoding: (try? JSONCoding.encode(JSONValue.object(values))) ?? Data(), as: UTF8.self)
}

func roundTrip<T: Codable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
}

func agentTask(_ id: String? = nil) -> TaskHandle {
    TaskHandle(taskID: id.map { TaskID($0) } ?? .make(), kind: .agent)
}

func makeRecord(_ title: String = "Chat", project: String? = nil, events: [TaskEvent] = [], sessionID: String? = nil, task: TaskHandle? = nil, isWorking: Bool = false) -> ChatRecord {
    ChatRecord(summary: ChatSummary(title: title, lastInteraction: Date(), projectName: project, isWorking: isWorking), sessionID: sessionID, task: task, events: events)
}

func approvalCard(_ tool: String, arguments: String = "{}", reason: String? = nil, detail: JSONValue? = nil, callArgs: String? = nil, workingDirectory: String? = nil) -> ChatMessage {
    let callEvents = callArgs.map { [toolCall(2, "c1", tool, $0)] } ?? []
    let req = event(UInt64(callEvents.count + 2), "approvalRequested", [
        "approvalID": .string("a"), "tool": .string(tool), "arguments": .string(arguments),
        "toolCallID": callArgs == nil ? nil : .string("c1"), "reason": reason.map(JSONValue.string),
        "detail": detail, "workingDirectory": workingDirectory.map(JSONValue.string),
    ])
    return transcript([prompt(1, "Do it")] + callEvents + [req]).messages.first(where: \.role.needsApproval)!
}

private func checkCoreTranscript() throws {
    let userID = UUID()
    let events = [
        prompt(1, "Make a change", id: userID), event(2, "messageStarted"), textEvent(3, "thinking", "A supplied reasoning summary"),
        toolCall(4, "t1", "file_read", #"{"path":"README.md"}"#), toolResult(5, "t1", "file content"),
        approvalReq(6, "a1"), approvalRes(7, "a1", "deny"), event(8, "messageStarted"),
        textEvent(9, "text", "Partial"), textEvent(10, "message", "Final text"), event(11, "finished"),
    ]
    let full = transcript(events)
    check(!full.isWorking && full.messages.first?.id == userID && full.messages.filter { $0.role == .assistant }.map(\.text) == ["Final text"])
    check(!full.messages.contains { $0.role == .tool || $0.role.isApproval } && full.messages.flatMap(\.trace).first { $0.role.isApproval }?.role == .approval(.deny))
    check(full.messages.contains { $0.role == .thinking(seconds: 3, tools: 1) } && full.messages.map(\.id) == transcript(events).messages.map(\.id))
    check(transcript(Array(events.prefix(6))).messages.contains { $0.role.needsApproval } && transcript(Array(events.prefix(9))).isWorking)

    let combined = transcript([
        event(1, "messageStarted"), textEvent(2, "thinking", "First thought"), toolCall(3, "t1", "file_list"), toolResult(4, "t1"),
        textEvent(4, "message", ""), event(5, "messageStarted"), textEvent(6, "thinking", "Second thought"), toolCall(7, "t2", "file_read"),
        event(8, "messageStarted"), textEvent(9, "message", "Answer"), event(10, "finished"),
    ]).messages
    check(combined.count == 2 && combined[0].role == .thinking(seconds: 5, tools: 2) && combined[0].text == "First thought\n\nSecond thought")
    check(combined[0].trace.filter { $0.role == .tool }.count == 2 && combined[0].trace.first { $0.role == .tool }?.detail != nil && combined[1].role == .assistant && combined[1].text == "Answer")

    let noThought = transcript([event(1, "messageStarted"), textEvent(2, "message", "Answer"), event(3, "finished")])
    let fastThought = transcript([
        event(1, "messageStarted", at: Date(timeIntervalSince1970: 1)), textEvent(2, "thinking", "Reasoning", at: Date(timeIntervalSince1970: 1.1)),
        textEvent(3, "message", "Answer", at: Date(timeIntervalSince1970: 1.2)), event(4, "finished"),
    ])
    check(noThought.messages.count == 1 && noThought.messages[0].role == .assistant && fastThought.messages.count == 1 && fastThought.messages[0].role == .assistant && !fastThought.isWorking)
    check(transcript([toolCall(1, "tool", "file_list"), event(2, "finished")]).messages[0].role == .thinking(seconds: 0, tools: 1))
    let notified = transcript([toolCall(1, "n1", "apelin_notification_send", #"{"body":"Built."}"#), event(2, "notice", ["body": .string("Built.")]), toolResult(3, "n1", "Sent to Apelin as a notification."), event(4, "finished")]).messages
    check(notified.count == 1 && notified[0].trace.map(\.text) == ["Send a notification"])

    let shownFiles = transcript([
        prompt(1, "Let me see the notes"), toolCall(2, "s1", "file_show", #"{"paths":["Docs/notes.pdf"]}"#),
        toolResult(3, "s1", "Shown to the user in this conversation: Docs/notes.pdf.", attachments: jsonValue(#"[{"path":"Attachments/0f1e","name":"notes.pdf","mimeType":"application/pdf"}]"#)),
        toolCall(4, "s2", "file_show", #"{"paths":["a.png","b.log"]}"#), toolCall(5, "s3", "file_show"), textEvent(6, "message", "There they are."), event(7, "finished"),
    ], attachment: { ComposerAttachment(name: $0.name, data: Data($0.path.utf8), isImage: $0.mimeType.hasPrefix("image/")) }).messages
    check(shownFiles.contains { $0.role == .assistant && $0.attachments.map(\.name) == ["notes.pdf"] && !$0.attachments[0].isImage })
    check(shownFiles.flatMap(\.trace).filter { $0.role == .tool }.map(\.text) == ["Show Docs/notes.pdf", "Show 2 files", "Show a file"])

    for (seconds, tools, expected) in [(0 as Int?, 0, ""), (0, 1, "Called 1 tool"), (0, 3, "Called 3 tools"), (2, 0, "Thought for 2 seconds"), (1, 2, "Thought for 1 second and called 2 tools"), (nil, 0, "Thinking…")] {
        check(ChatMessage(role: .thinking(seconds: seconds, tools: tools), text: "").activityTitle == expected)
    }

    // Received tokens & settling
    func received(_ seq: UInt64, _ tokens: Double) -> TaskEvent {
        event(seq, "received", ["tokens": .number(tokens)])
    }
    let running = [prompt(1, "Change the hook"), event(2, "messageStarted"), textEvent(3, "thinking", "Look at the hook"), received(4, 12), toolCall(5, "t1", "file_edit", #"{"reason":"Turn the hook on","path":"Sources/Tweak.x"}"#), received(6, 1234)]
    let patched = running + [toolResult(7, "t1", "Patched Sources/Tweak.x (1 replacement, +3 -1)")]
    let nextRun = patched + [event(8, "finished"), prompt(9, "Again"), event(10, "messageStarted")]
    check(transcript(running).messages.last?.role == .thinking(seconds: nil, tools: 1) && transcript(running).messages.last?.receivedTokens == 1234 && transcript(patched).messages.last?.receivedTokens == 1234)
    check(transcript(patched + [event(8, "finished")]).messages.last?.role.isThinking == false && transcript(patched + [event(8, "finished")]).messages.last?.receivedTokens == nil)
    check(transcript(nextRun).messages.last?.receivedTokens == nil && transcript(nextRun + [received(11, 3)]).messages.last?.receivedTokens == 3 && transcript(Array(running.prefix(3))).messages.last?.receivedTokens == nil)
    check(transcript(running).messages.map(\.id) == transcript(running.filter { $0.kind != "received" }).messages.map(\.id))

    let replying = patched + [event(8, "messageStarted"), textEvent(9, "text", "Done: the hook is on."), received(10, 1400)]
    let settlingRows = transcript(replying).messages
    let summaryAbove = settlingRows[settlingRows.count - 2]
    check(settlingRows.last?.role == .assistant && !summaryAbove.role.isThinking && summaryAbove.receivedTokens == 1400 && summaryAbove.receivedSettles && !transcript(running).messages.contains(where: \.receivedSettles))
    let endedReply = replying + [textEvent(11, "message", "Done: the hook is on."), event(12, "finished")]
    check(transcript(endedReply).messages.allSatisfy { $0.receivedTokens == nil && !$0.receivedSettles })
    check(transcript(endedReply + [prompt(13, "Thanks"), event(14, "messageStarted"), textEvent(15, "text", "You're welcome."), received(16, 5)]).messages.allSatisfy { $0.receivedTokens == nil })

    // Running summary tool banner
    func banner(_ events: [TaskEvent]) -> ToolCallBanner? {
        transcript(events).messages.last?.banner
    }
    let editing = [prompt(1, "Change the hook"), event(2, "messageStarted"), textEvent(3, "thinking", "Look at the hook"), toolCall(4, "t1", "file_edit", #"{"reason":"Turn the hook on","path":"Sources/Tweak.x"}"#)]
    let editedCall = editing + [toolResult(5, "t1", "Patched Sources/Tweak.x (1 replacement, +3 -1)\n--- a/Sources/Tweak.x")]
    let thinkingAfter = editedCall + [event(6, "messageStarted"), textEvent(7, "thinking", "Now build it")]
    let written = thinkingAfter + [toolCall(8, "t2", "file_write", #"{"reason":"Add the preferences","path":"Prefs/Root.plist"}"#), toolResult(9, "t2", "Created Prefs/Root.plist (812 bytes, +24 -0)")]
    check(banner(editing) == ToolCallBanner(reason: "Turn the hook on", file: "Tweak.x") && banner(editedCall) == ToolCallBanner(reason: "Turn the hook on", file: "Tweak.x", change: .init(added: 3, removed: 1)))
    check(banner(editing + [toolResult(5, "t1", "Patched Sources/Tweak.x (1 replacement, +3 -1)", isError: true)])?.change == nil && banner(thinkingAfter)?.reason == "Turn the hook on")
    check(banner(written) == ToolCallBanner(reason: "Add the preferences", file: "Root.plist", change: .init(added: 24, removed: 0)) && banner(written + [toolCall(10, "t3", "apelin_project_build")]) == ToolCallBanner(reason: "Build the project"))
    check(banner(written + [toolCall(10, "t3", "file_read", #"{"reason":"Check the hook","path":"Sources/Tweak.x"}"#)]) == ToolCallBanner(reason: "Check the hook"))
    check(banner(Array(editing.prefix(3)) + [toolCall(4, "t1", "patch_file", #"{"reason":"Turn the hook on","path":"Sources/Tweak.x"}"#)]) == banner(editing))
    check(banner(editedCall + [event(6, "finished")]) == nil && banner(Array(editing.prefix(3))) == nil && transcript(editedCall).messages.count == 2)
    check(ToolCallBanner.lineChange(in: "Replaced Tweak.x (40 bytes, +2 -2)") == .init(added: 2, removed: 2) && ToolCallBanner.lineChange(in: "Unable to patch Tweak.x") == nil && ToolCallBanner.lineChange(in: "Patched Tweak.x (1 replacement)") == nil)

    // Recovery: messageDiscarded, reconnecting, waitingForNetwork
    let askedID = UUID()
    let cutOff = [prompt(1, "Explain the hook", id: askedID), event(2, "messageStarted"), textEvent(3, "thinking", "It chains"), textEvent(4, "text", "The hook ch"), event(5, "messageDiscarded"), event(6, "reconnecting")]
    let answeringID = transcript(Array(cutOff.prefix(2))).messages.last?.id
    let cutOffRows = transcript(cutOff).messages
    check(cutOffRows.map(\.role) == [.user, .thinking(seconds: nil, tools: 0)] && cutOffRows.last?.id == answeringID && cutOffRows.last?.text.isEmpty == true && cutOffRows.last?.recovery == .reconnecting && cutOffRows.last?.activityTitle == "Reconnecting…")
    let cutOffRetried = cutOff + [event(7, "messageStarted"), textEvent(8, "text", "The hook chains to the original."), textEvent(9, "message", "The hook chains to the original."), event(10, "finished")]
    let retriedRunning = transcript(Array(cutOffRetried.prefix(7))).messages.last
    check(retriedRunning?.id == answeringID && retriedRunning?.activityTitle == "Thinking…" && transcript(cutOffRetried).messages.filter { $0.role == .assistant }.map(\.text) == ["The hook chains to the original."])

    let callThenRetry = [prompt(1, "Build it"), event(2, "messageStarted"), toolCall(3, "t1", "apelin_project_build"), toolResult(4, "t1", "Built"), event(5, "reconnecting")]
    check(transcript(callThenRetry).messages.last?.activityTitle == "Reconnecting…" && transcript(callThenRetry + [event(6, "finished")]).messages.allSatisfy { $0.recovery == nil })
    check(transcript(Array(callThenRetry.prefix(4)) + [event(5, "messageDiscarded")]).messages == transcript(Array(callThenRetry.prefix(4))).messages)

    let offline = [prompt(1, "Explain the hook", id: askedID), event(2, "waitingForNetwork")]
    let offlineRows = transcript(offline).messages
    check(offlineRows.map(\.role) == [.user, .thinking(seconds: nil, tools: 0)] && offlineRows.last?.id == answeringID && offlineRows.last?.recovery == .waitingForNetwork && offlineRows.last?.activityTitle == "Waiting for Network…")
    check(transcript(offline + [event(3, "reconnecting")]).messages.last?.activityTitle == "Reconnecting…" && transcript(offline + [event(3, "reconnecting"), event(4, "waitingForNetwork")]).messages.last?.activityTitle == "Waiting for Network…")
    let backOnline = transcript(offline + [event(3, "reconnecting"), event(4, "messageStarted")]).messages.last
    check(backOnline?.id == answeringID && backOnline?.activityTitle == "Thinking…" && transcript(offline + [event(3, "finished")]).messages.allSatisfy { $0.recovery == nil })

    // ChatFailure
    func failureRow(_ message: String, reason: String? = nil) -> ChatMessage? {
        transcript([prompt(1, "Go on"), event(2, "error", ["message": .string(message), "reason": reason.map(JSONValue.string)]), event(3, "finished")]).messages.last
    }
    for (msg, reason, title, detail) in [
        ("The Internet connection appears to be offline.", "offline" as String?, "No Internet Connection", "Connect to the internet, then send your message again."),
        ("You exceeded your current quota.", "quota", "Usage Limit Reached", "You exceeded your current quota."),
        ("", "server", "Model Provider Error", "Wait a moment, then send your message again."),
        ("A skill has a problem. No description.", nil, "Something Went Wrong", "A skill has a problem. No description."),
        ("The moon is in the way.", "eclipse", "Something Went Wrong", "The moon is in the way."),
        (#"Error Domain=NSURLErrorDomain Code=-1009 "The Internet connection appears to be offline." UserInfo={x=1}"#, nil, "Something Went Wrong", "The Internet connection appears to be offline."),
        ("This chat did not stop in time, so Apelin ended it. Send a message to continue.", "unstopped", "Did Not Stop in Time", "Apelin ended this reply. Send a message to continue."),
    ] {
        let row = failureRow(msg, reason: reason)
        check(row?.role == .assistant && row?.failure?.title == title && row?.failure?.detail == detail)
    }
    let noRoute = failureRow("The Internet connection appears to be offline.", reason: "offline")
    check(noRoute?.text == "The Internet connection appears to be offline." && noRoute?.failure?.spoken == "No Internet Connection\nConnect to the internet, then send your message again.")
    check(transcript([textEvent(1, "message", "Done.")]).messages.allSatisfy { $0.failure == nil } && ChatFailure.title(for: .notAPreset) == nil)
    for reason in ["offline", "network", "timeout", "authentication", "quota", "rateLimit", "server", "contextOverflow", "unstopped"] {
        check(ChatFailure.title(for: ApelinError.Reason(rawValue: reason)) != nil)
    }

    // Quiet stand-in
    let replied = [prompt(1, "Write the tweak"), event(2, "messageStarted"), textEvent(3, "text", "I'll write Tweak.x now.")]
    let replyAt = Date(timeIntervalSince1970: 3)
    let stillStreaming = transcript(replied, now: replyAt.addingTimeInterval(1))
    let quiet = transcript(replied, now: replyAt.addingTimeInterval(2))
    let standIn = quiet.messages.last
    check(stillStreaming.messages.last?.role == .assistant && stillStreaming.quietDeadline == replyAt.addingTimeInterval(ChatTranscript.quietInterval))
    check(standIn?.role == .thinking(seconds: nil, tools: 0) && standIn?.activityTitle == "Thinking…" && quiet.quietDeadline == nil && transcript(replied).messages.last?.role == .assistant)
    for next in [event(6, "toolCallPreparing"), event(6, "messageStarted"), textEvent(6, "thinking", "Hooks first"), toolCall(6, "t1", "file_write", #"{"path":"Tweak.x"}"#)] {
        let resumed = transcript(replied + [next], now: Date(timeIntervalSince1970: 6.5)).messages
        check(resumed.last?.id == standIn?.id && resumed.last?.role.isThinking == true && resumed.count == quiet.messages.count)
    }
    let growing = transcript(replied + [textEvent(6, "text", " Hooking SpringBoard.")], now: Date(timeIntervalSince1970: 6.5))
    check(growing.messages.last?.text == "I'll write Tweak.x now. Hooking SpringBoard." && growing.quietDeadline == Date(timeIntervalSince1970: 6 + ChatTranscript.quietInterval))
    check(transcript(replied + [event(4, "finished")], now: Date(timeIntervalSince1970: 60)).quietDeadline == nil && transcript(Array(running.prefix(3)), now: Date(timeIntervalSince1970: 60)).quietDeadline == nil)
    let waitingApproval = transcript([prompt(1, "Install it"), event(2, "messageStarted"), textEvent(3, "message", "Installing."), toolCall(4, "t1", "apelin_package_install"), approvalReq(5, "a1", "apelin_package_install")], now: Date(timeIntervalSince1970: 60))
    check(waitingApproval.messages.last?.role.needsApproval == true && waitingApproval.quietDeadline == nil)
    check(transcript(replied, sending: [ComposerDraft(text: "And a preference bundle")], now: Date(timeIntervalSince1970: 60)).messages.suffix(2).map(\.role) == [.thinking(seconds: nil, tools: 0), .user])
    check(transcript(replied, now: Date(timeIntervalSince1970: 60)).messages.map(\.id) == quiet.messages.map(\.id))

    // Text before call & per-summary tool counts
    func countsOwnCalls(_ rows: [ChatMessage]) -> Bool {
        rows.allSatisfy { row in
            guard case let .thinking(_, tools) = row.role else { return true }
            return tools == row.trace.count(where: { $0.role == .tool }) && countsOwnCalls(row.trace)
        }
    }
    let textBeforeCall = [prompt(1, "Build it"), event(2, "messageStarted"), textEvent(3, "text", "I'll build the release"), event(4, "toolCallPreparing"), textEvent(5, "message", "I'll build the release, install it and open it."), toolCall(6, "t1", "apelin_project_build")]
    let building = transcript(textBeforeCall).messages
    check(building.filter { $0.role == .assistant }.map(\.text) == ["I'll build the release, install it and open it."] && building.count == 3 && building.last?.role == .thinking(seconds: nil, tools: 1) && building.last?.runningTools == 1 && countsOwnCalls(building))
    let built = transcript(textBeforeCall + [toolResult(7, "t1", "Built"), event(8, "messageStarted"), textEvent(9, "message", "Done."), event(10, "finished")]).messages
    check(built.map(\.role) == [.user, .assistant, .thinking(seconds: 2, tools: 1), .assistant] && countsOwnCalls(built))

    let twoSummaries = [
        prompt(1, "Turn the hook on and build"), event(2, "messageStarted"), textEvent(3, "thinking", "Read the hook first"),
        toolCall(4, "t1", "file_read", #"{"path":"Tweak.x"}"#), toolResult(5, "t1", "%hook"), event(6, "messageStarted"),
        textEvent(7, "text", "The hook is off."), event(8, "toolCallPreparing"), textEvent(9, "message", "The hook is off. Turning it on."),
        toolCall(10, "t2", "file_edit", #"{"path":"Tweak.x"}"#), toolResult(11, "t2", "Patched Tweak.x (1 replacement, +1 -1)"),
        event(12, "messageStarted"), event(13, "toolCallPreparing"), textEvent(14, "message", ""),
        toolCall(15, "t3", "apelin_project_build"), toolResult(16, "t3", "Built"), event(17, "messageStarted"), textEvent(18, "message", "Built."), event(19, "finished"),
    ]
    let summaries = transcript(twoSummaries).messages
    check(summaries.map(\.role) == [.user, .thinking(seconds: 3, tools: 1), .assistant, .thinking(seconds: 4, tools: 2), .assistant] && summaries[2].text == "The hook is off. Turning it on." && countsOwnCalls(summaries))
    let stillBuilding = transcript(Array(twoSummaries.prefix(15))).messages.last
    check(stillBuilding?.role == .thinking(seconds: nil, tools: 2) && stillBuilding?.runningTools == 1 && stillBuilding?.activityTitle == "Executing tool…")

    // Sender line (`from`) & sent messages (`sending`)
    let fromEvents = [prompt(1, "Review Tweak.x", from: "opener-session"), prompt(2, "My own words"), prompt(3, "Unknown sender", from: "gone-session")]
    check(transcript(fromEvents, conversationTitle: { $0 == "opener-session" ? "Plan the tweak" : nil }).messages.filter { $0.role == .user }.map(\.sender) == ["From Plan the tweak", nil, "From another chat"] && transcript(fromEvents).messages.first?.sender == "From another chat")

    let file = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes")
    let sent = ComposerDraft(text: "Build it", attachments: [file]), chaser = ComposerDraft(text: "And install it")
    let local = transcript([], sending: [sent]), echoEvent = prompt(1, "Build it", id: sent.id), echoed = transcript([echoEvent], sending: [sent])
    check(local.messages.count == 2 && local.messages[0].id == sent.id && local.messages[0].role == .user && local.messages[0].attachments == [file] && !local.messages[0].isQueued && !local.isWorking && local.messages[1].role == .thinking(seconds: nil, tools: 0) && local.quietDeadline == nil)
    check(echoed.isWorking && echoed.messages.map(\.id) == local.messages.map(\.id) && echoed.messages[1] == local.messages[1])
    check(transcript([echoEvent, event(2, "messageStarted"), textEvent(3, "thinking", "Reading")]).messages.map(\.id) == local.messages.map(\.id))
    let twoSent = transcript([], sending: [sent, chaser]).messages
    check(twoSent.map(\.role) == [.user, .thinking(seconds: nil, tools: 0), .user] && !twoSent[0].isQueued && twoSent[2].id == chaser.id && twoSent[2].isQueued)
    check(transcript([prompt(1, "Earlier"), event(2, "error", ["message": .string("failed")]), event(3, "finished")], sending: [sent]).messages.suffix(2).map(\.id) == local.messages.map(\.id))
    let busy = [prompt(1, "Earlier"), event(2, "messageStarted")], hostQueued = transcript(busy + [event(3, "queued", ["id": .string(sent.id.uuidString), "text": .string("Build it")])], sending: [sent])
    check(transcript(busy, sending: [sent]).messages.last?.id == sent.id && transcript(busy, sending: [sent]).messages.last?.isQueued == true && hostQueued.messages.filter { $0.id == sent.id }.count == 1 && hostQueued.messages.last?.isQueued == true)

    // Compaction row
    let baseHistory = [prompt(1, "Hi"), textEvent(2, "message", "Noted."), event(3, "finished")]
    let summaryText = "The user is building a tweak; <the hook> loads & logs."
    let compactedLog = baseHistory + [event(4, "compactionStarted"), event(5, "compactionFinished", ["outcome": .string("compacted"), "messagesCompacted": .number(6), "summary": .string(summaryText)]), prompt(6, "Carry on", id: UUID())]
    let compactedRows = transcript(compactedLog).messages
    let idx = compactedRows.firstIndex { $0.role == .compaction }!
    check(compactedRows.count(where: { $0.role == .compaction }) == 1 && compactedRows[idx].text == summaryText && compactedRows[idx - 1].text == "Noted." && compactedRows[idx + 1].role == .user && transcript(compactedLog).messages.map(\.id) == compactedRows.map(\.id))
    let notCompacted = transcript(baseHistory + [event(4, "compactionStarted"), event(5, "compactionFinished", ["outcome": .string("tooShort")])])
    let olderCompaction = transcript(baseHistory + [event(4, "compactionStarted"), event(5, "compactionFinished", ["outcome": .string("compacted"), "messagesCompacted": .number(6)])])
    check(!notCompacted.messages.contains { $0.role == .compaction } && !notCompacted.isCompacting && olderCompaction.messages.last?.role == .compaction && olderCompaction.messages.last?.text == "")
    check(transcript([event(1, "messageStarted"), textEvent(2, "text", "Before"), event(3, "compactionFinished", ["outcome": .string("compacted"), "summary": .string("S")]), textEvent(4, "text", "After")]).messages.map(\.text) == ["Before", "S", "After"])

    let midTurn = [prompt(1, "Go on", id: UUID()), event(2, "messageStarted"), toolCall(3, "c1", "apelin_conversation_compact", #"{"reason":"Save space"}"#), toolResult(4, "c1", "Apelin compacts this conversation before your next step."), event(5, "compactionStarted"), event(6, "compactionFinished", ["outcome": .string("compacted"), "summary": .string("S")])]
    let compactingTurn = transcript(midTurn), midRows = compactingTurn.messages
    check(compactingTurn.isWorking && !compactingTurn.isCompacting && midRows.dropLast().last?.role == .compaction && midRows.last?.role == .thinking(seconds: nil, tools: 0))
    check(transcript(midTurn + [event(7, "messageStarted")]).messages.last?.id == midRows.last?.id && midRows.dropLast(2).last?.trace.map(\.text) == ["Compact the context"])
    try check(jsonValue(#"{"outcome":"compacted","messagesCompacted":6}"#).decode(AgentCompactionResult.self) == AgentCompactionResult(outcome: .compacted, messagesCompacted: 6))

    // Legacy tool names & web fetch title
    func callTitles(_ tools: [String]) -> [String] {
        transcript(tools.enumerated().map { toolCall(UInt64($0.offset + 1), "c\($0.offset)", $0.element, #"{"path":"a.m","name":"Demo"}"#) } + [event(UInt64(tools.count + 1), "finished")]).messages.flatMap(\.trace).filter { $0.role == .tool }.map(\.text)
    }
    let earlierNames = AgentToolName.legacyNames.keys.sorted(), earlierTitles = callTitles(earlierNames)
    check(earlierTitles.count == earlierNames.count && earlierTitles == callTitles(earlierNames.compactMap { AgentToolName.canonical($0)?.rawValue }) && !earlierTitles.contains { $0.contains("_") })
    func webFetchTitle(_ args: String) -> String? {
        transcript([toolCall(1, "w", AgentToolName.webFetch.rawValue, args), event(2, "finished")]).messages.flatMap(\.trace).first { $0.role == .tool }?.text
    }
    check(webFetchTitle(#"{"url":"https://docs.example.com/guide?x=1"}"#) == "Read docs.example.com" && webFetchTitle("{}") == "Read a webpage")
    print("ok: core transcript, streaming, recovery, failures, quiet stand-in, sending, compaction and tool titles")
}

try checkCoreTranscript()
checkApprovalCards()
checkToolCallDetail()
checkTraceStep()
try await checkChatStore()
checkChatAdoption()
try checkSendingAndReclaim()
try checkReopenAndReplay()
checkReplayEnd()
checkAbandonedApproval()
checkDroppedMessages()
checkVideoAttachments()
checkDeletedProjects()
checkContainerDataFolder()
try checkChatSummaryNaming()
checkTurnFollowing()
try checkSidebarOrder()
checkProjectMenuOrder()
checkChatDeletion()
try checkChatUnread()
try checkAppPolicies()
checkTranscriptFold()
checkTranscriptCache()
