import ApelinCore
import ApelinProtocol
import Foundation

func checkTranscriptFold() {
    checkPayloadReaders()
    var states = 0, mask: UInt16 = 0
    for seed in UInt64(1) ... 64 {
        checkFold(seed: seed, states: &states, mask: &mask)
    }
    for seed in UInt64(1) ... 32 {
        checkCache(seed: seed, states: &states, mask: &mask)
    }
    check(mask == (1 << 13) - 1, "missing coverage bitmask: \(String(mask, radix: 2))")
    print("ok: incremental fold and cache match full rebuild (\(states) states)")
}

func checkTranscriptCache() {
    let turn = [prompt(1, "Hi", id: UUID(), from: "s1"), event(2, "messageStarted"), toolCall(3, "t1", "file_list"), toolResult(4, "t1"), textEvent(5, "message", "Ok"), event(6, "finished")]
    var titles = ["s1": "Docs"], cache = ChatTranscriptCache(), chat = makeRecord("Cached", events: turn)
    let early = Date(timeIntervalSince1970: 0)
    let fetch: (ChatRecord, Set<UUID>, Date) -> ChatTranscript = { cache.transcript(of: $0, now: $2, isFollowed: { [f = $1] in f.contains($0) }, conversationTitle: { titles[$0] }) { _ in nil } }
    check(fetch(chat, [], early).messages == fetch(chat, [], early).messages)
    let draft = ComposerDraft(text: "Queued")
    chat.events += [prompt(7, "Again"), event(8, "messageStarted"), textEvent(9, "text", "Stream")]
    chat.sending = [draft]
    check(fetch(chat, [], early).messages.last?.text == "Queued" && fetch(chat, [], early).isWorking)
    chat.sending = [ComposerDraft(id: draft.id, text: "Edited")]
    titles["s1"] = "Renamed"
    let current = fetch(chat, [], early).messages
    let rebuilt = transcript(chat.events, sending: chat.sending ?? [], conversationTitle: { titles[$0] }, now: early).messages
    check(current.last?.text == "Edited" && current[0].sender == ChatTranscript.senderLine("Renamed") && ChatTranscriptCache.reusing(current, in: rebuilt) == current)
    let followed = makeRecord("F", events: turn), other = makeRecord("O", events: turn)
    check(fetch(followed, [followed.summary.id], early).messages == fetch(other, [followed.summary.id], early).messages)
    cache.remove(followed.summary.id)
    let quietChat = makeRecord("Q", events: [prompt(1, "W"), event(2, "messageStarted"), textEvent(3, "text", "Hi")])
    let at = Date(timeIntervalSince1970: 3).addingTimeInterval(ChatTranscript.quietInterval)
    check(fetch(quietChat, [], at.addingTimeInterval(-0.1)).quietDeadline == at && fetch(quietChat, [], at.addingTimeInterval(0.05)).messages.last?.role == .thinking(seconds: nil, tools: 0))
    print("ok: transcript cache behavior")
}

private func checkPayloadReaders() {
    let att = jsonValue(#"{"path":"A/1.png","name":"1.png","mimeType":"image/png"}"#), id = JSONValue.string(UUID().uuidString)
    let values: [JSONValue?] = [
        nil, .null, .string("x"), .number(1), .array([]), .object([:]), .array([att]), .array([att, att]),
        .array([att, jsonValue(#"{"path":"p","name":"n"}"#)]), .array([jsonValue(#"{"path":1,"name":"n","mimeType":"m"}"#)]),
        .array([jsonValue(#"{"path":"p","name":"n","mimeType":"m","extra":null}"#)]), .array([att, .null]),
        .array([jsonValue(#"{"path":"p","name":"n","mimeType":"m","video":null}"#), jsonValue(#"{"path":"p","name":"n","mimeType":"m","video":{"id":"v","name":"clip.mov","duration":4,"time":1.5}}"#)]),
        .array([att, jsonValue(#"{"path":"p","name":"n","mimeType":"m","video":{"name":"clip.mov"}}"#)]), .array([jsonValue(#"{"path":"p","name":"n","mimeType":"m","video":"v"}"#)]),
        .array([id]), .array([id, id]), .array([id, .string("not an id")]), .array([.number(3)]),
    ]
    for value in values {
        check(ChatTranscript.attachments(in: value) == (value.flatMap { try? $0.decode([AgentAttachment].self) } ?? []))
        check(ChatTranscript.identifiers(in: value) == Set(value.flatMap { try? $0.decode([UUID].self) } ?? []))
    }
}

private func noteCoverage(_ built: ChatTranscript, events: [TaskEvent], sending: [ComposerDraft], now: Date?, states: inout Int, mask: inout UInt16) {
    states += 1
    let rows = built.messages
    let flags = [
        built.quietDeadline != nil, now != nil && built.isWorking && built.quietDeadline == nil && transcript(events).quietDeadline != nil,
        rows.contains { $0.receivedTokens != nil }, rows.contains(where: \.receivedSettles), built.isCompacting,
        rows.contains { $0.role == .compaction && !$0.text.isEmpty }, rows.contains { r in r.isQueued && !sending.contains { $0.id == r.id } },
        sending.contains { d in rows.contains { $0.id == d.id && $0.text == d.text } },
        rows.contains { $0.trace.contains { $0.role == .approval(.approve) || $0.role == .approval(.deny) } },
        rows.contains { $0.sender != nil }, rows.contains { !$0.attachments.isEmpty },
        rows.contains { $0.role.isThinking && $0.banner?.change != nil }, rows.contains { $0.recovery == .reconnecting },
    ]
    mask |= flags.enumerated().reduce(0) { $1.element ? $0 | (1 << $1.offset) : $0 }
}

private func makeFoldFiles() -> (AgentAttachment) -> ComposerAttachment? {
    var cache: [String: ComposerAttachment] = [:]
    return { item in
        guard !item.path.contains("missing") else { return nil }
        return cache[item.path] ?? {
            let f = ComposerAttachment(name: item.name, data: Data(item.path.utf8), isImage: item.mimeType.hasPrefix("image/"))
            cache[item.path] = f
            return f
        }()
    }
}

private func checkFold(seed: UInt64, states: inout Int, mask: inout UInt16) {
    var random = FoldRandom(state: seed), read = 0
    let log = FoldLog.make(count: 240, random: &random), files = makeFoldFiles()
    var folded = ChatTranscript(events: [], attachment: files)
    while read < log.events.count {
        let next = min(log.events.count, read + random.int(0 ... 7)), sending = log.sending(&random), now = log.now(after: next, &random)
        folded.append(log.events[read ..< next], sending: sending, conversationTitle: FoldLog.title, now: now, attachment: files)
        read = next
        let events = Array(log.events[..<read]), built = transcript(events, sending: sending, conversationTitle: FoldLog.title, now: now, attachment: files)
        expectSame(folded, built, "seed \(seed), \(read) events")
        noteCoverage(built, events: events, sending: sending, now: now, states: &states, mask: &mask)
    }
}

private func checkCache(seed: UInt64, states: inout Int, mask: inout UInt16) {
    var random = FoldRandom(state: seed &* 31), cache = ChatTranscriptCache(), record = makeRecord("Fold"), renamed = false, clock = Date.distantPast
    let log = FoldLog.make(count: 240, random: &random), files = makeFoldFiles()
    while record.events.count < log.events.count {
        switch random.int(0 ... 9) {
        case 0: renamed.toggle()
        case 1: break
        default: record.events += log.events[record.events.count ..< min(log.events.count, record.events.count + random.int(1 ... 6))]
        }
        let drafts = log.sending(&random)
        record.sending = drafts.isEmpty ? nil : drafts
        clock = max(clock, log.now(after: record.events.count, &random) ?? clock)
        let title: (String) -> String? = { renamed ? FoldLog.title($0).map { $0 + " (renamed)" } : FoldLog.title($0) }
        let cached = cache.transcript(of: record, now: clock, isFollowed: { _ in true }, conversationTitle: title, attachment: files)
        let built = transcript(record.events, sending: drafts, conversationTitle: title, now: clock, attachment: files)
        expectSame(cached, built, "cache seed \(seed), \(record.events.count) events")
        noteCoverage(built, events: record.events, sending: drafts, now: clock, states: &states, mask: &mask)
    }
}

private func expectSame(_ folded: ChatTranscript, _ built: ChatTranscript, _ context: String) {
    guard folded.messages == built.messages, folded.isWorking == built.isWorking, folded.isCompacting == built.isCompacting,
          folded.approvalIDs == built.approvalIDs, folded.quietDeadline == built.quietDeadline, folded.eventCount == built.eventCount,
          folded.messages.map(\.receivedTokens) == built.messages.map(\.receivedTokens)
    else {
        let diff = zip(folded.messages, built.messages).first { $0 != $1 }.map { "\n  folded: \($0)\n  built:  \($1)" } ?? ""
        preconditionFailure("mismatch (\(context)): rows \(folded.messages.count)/\(built.messages.count)\(diff)")
    }
}

private struct FoldRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var m = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        m = (m ^ (m >> 27)) &* 0x94D0_49BB_1331_11EB
        return m ^ (m >> 31)
    }

    mutating func int(_ r: ClosedRange<Int>) -> Int {
        Int.random(in: r, using: &self)
    }

    mutating func chance(_ odds: Int) -> Bool {
        int(1 ... odds) == 1
    }

    mutating func id() -> UUID {
        withUnsafeBytes(of: (next(), next())) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
}

private struct FoldLog {
    var events: [TaskEvent] = [], messageIDs: [UUID] = []
    static func title(_ session: String) -> String? {
        session == "session-0" ? nil : "Chat \(session)"
    }

    static func make(count: Int, random: inout FoldRandom) -> FoldLog {
        var log = FoldLog(), seq: UInt64 = 0, calls = 0, time = Date(timeIntervalSince1970: 1_800_000_000)
        var openCalls: [String] = [], openApprovals: [String] = [], queued: [UUID] = []
        let tools = ["file_write", "file_read", "shell_run", "file_edit", "apelin_project_build", "apelin_notification_send", "apelin_project_create", "patch_file", "build"]
        func add(_ kind: String, _ payload: [String: JSONValue?] = [:]) {
            seq = random.chance(40) ? 1 : seq + 1
            let step = random.int(0 ... 9)
            time += step == 0 ? 0 : (step == 1 ? Double(random.int(2 ... 30)) : Double(random.int(1 ... 900)) / 1000)
            log.events.append(event(seq, kind, payload, at: time))
        }
        func files() -> JSONValue? {
            let n = log.events.count, i = random.int(0 ... 5)
            let specs = [#"[{"path":"Attachments/\#(n).png","name":"a.png","mimeType":"image/png"}]"#, #"[{"path":"Attachments/missing-\#(n).txt","name":"a.txt","mimeType":"text/plain"}]"#, #"[{"path":"broken"}]"#]
            return i < specs.count ? jsonValue(specs[i]) : nil
        }
        while log.events.count < count {
            let n = log.events.count
            switch random.int(0 ... 29) {
            case 0, 1:
                let id = random.id()
                log.messageIDs.append(id)
                add("prompt", ["text": .string("prompt \(n)"), "id": .string(id.uuidString), "attachments": files(), "from": random.chance(4) ? .string("session-\(random.int(0 ... 2))") : nil])
            case 2:
                if let id = queued.popLast(), random.chance(2) {
                    add("prompt", ["text": .string("taken"), "id": .string(id.uuidString)])
                } else {
                    add("steer", ["text": .string("steer \(n)")])
                }
            case 3:
                let id = random.id()
                queued.append(id); log.messageIDs.append(id)
                add("queued", ["text": .string("queued"), "id": .string(id.uuidString), "attachments": files()])
            case 4:
                let ids: [JSONValue] = queued.suffix(random.int(0 ... 2)).map { .string($0.uuidString) }
                add("queueDropped", ["ids": .array(random.chance(5) ? ids + [.string("bad")] : ids)])
            case 5, 6: add("messageStarted")
            case 7, 8, 9: add("thinking", ["text": .string(random.chance(3) ? " \n" : "thought \(n) ")])
            case 10: add("toolCallPreparing", ["id": .string("call-\(calls + 1)")])
            case 11, 12:
                calls += 1
                openCalls.append("call-\(calls)")
                let args = random.chance(6) ? "{not json" : #"{"path":"Sources/F\#(calls).swift","name":"Proj","reason":"because"}"#
                add("toolCall", ["tool": .string(tools.randomElement(using: &random)!), "arguments": .string(args), "id": random.chance(10) ? nil : .string("call-\(calls)")])
            case 13, 14:
                let id = random.chance(6) ? "call-unknown" : openCalls.popLast() ?? "call-none"
                add("toolResult", ["id": .string(id), "output": .string("Wrote F (3 lines, +2 -1)\nmore"), "attachments": files(), "isError": random.chance(5) ? .bool(true) : nil])
            case 15:
                let id = random.chance(8) ? openApprovals.last ?? "approval" : "approval-\(n)"
                openApprovals.append(id)
                add("approvalRequested", ["approvalID": .string(id), "tool": .string("shell_run"), "arguments": .string(#"{"command":"ls"}"#), "reason": .string("why"), "detail": random.chance(3) ? jsonValue(#"{"descriptionChanged":{"diff":"- a\n+ b"}}"#) : nil])
            case 16:
                add("approvalResolved", ["approvalID": .string(random.chance(6) ? "approval-unknown" : openApprovals.popLast() ?? "approval-none"), "decision": .string(random.chance(2) ? "approve" : "deny")])
            case 17, 18, 19: add("text", ["text": .string(random.chance(4) ? "" : "reply \(n) ")])
            case 20: add("message", ["text": .string(random.chance(5) ? "" : "whole reply \(n)")])
            case 21: add("error", ["message": .string("failed \(n)")])
            case 22: add("received", ["tokens": .number(Double(random.int(0 ... 5000)))])
            case 23: add("finished", ["reason": .string(random.chance(3) ? "failed" : "completed")])
            case 24:
                let outcome = ["compacted", "compacted", "tooShort", "failed"].randomElement(using: &random)!
                if random.chance(2) {
                    add("compactionStarted")
                } else {
                    add("compactionFinished", random.chance(6) ? [:] : ["outcome": .string(outcome), "summary": random.chance(2) ? .string("summary \(n)") : nil])
                }
            case 25: add(TaskEvent.stateKind, ["state": .string(["running", "succeeded", "failed", "cancelled", "interrupted", "waitingForApproval"].randomElement(using: &random)!)])
            case 26: add("messageDiscarded")
            case 27: add("reconnecting")
            default: add(random.chance(2) ? "title" : "conversationOpened", ["text": .string("t")])
            }
        }
        return log
    }

    func sending(_ random: inout FoldRandom) -> [ComposerDraft] {
        switch random.int(0 ... 5) {
        case 0: [ComposerDraft(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, text: "on its way")]
        case 1 where !messageIDs.isEmpty: [ComposerDraft(id: messageIDs.randomElement(using: &random)!, text: "echoed")]
        default: []
        }
    }

    func now(after count: Int, _ random: inout FoldRandom) -> Date? {
        guard count > 0, !random.chance(6) else { return nil }
        return events[count - 1].time.addingTimeInterval(ChatTranscript.quietInterval + [-1, -0.001, 0, 0.001, 1, 30].randomElement(using: &random)!)
    }
}
