import ApelinCore
import ApelinProtocol
import Foundation

func checkChatStore() async throws {
    let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent("apelin-chat-store-\(UUID())")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let storage = ChatStore(folder: DataFolder(root: root)), record = makeRecord("Deletion regression"), unsaved = makeRecord("Unsaved")
    try await storage.save(record, revision: 1)
    try await check(storage.load().records.count == 1)
    try await storage.remove(record.summary.id)
    try await storage.save(record, revision: 2)
    try await storage.remove(unsaved.summary.id)
    try await storage.save(unsaved, revision: 3)
    try await check(storage.load().records.isEmpty)

    let retryURL = root.appendingPathComponent("retry"), obstruction = retryURL.appendingPathComponent("Chats")
    try fm.createDirectory(at: retryURL, withIntermediateDirectories: false)
    try Data().write(to: obstruction)
    let retryStore = ChatStore(folder: DataFolder(root: retryURL))
    do { try await retryStore.save(record, revision: 1); preconditionFailure("must fail") } catch {}
    try fm.removeItem(at: obstruction)
    try await retryStore.save(record, revision: 1)
    try await check(retryStore.load().records.count == 1)

    // Issue #33: unreadable chat quarantined, others load, restores when readable
    let mixedURL = root.appendingPathComponent("mixed"), mixedStore = ChatStore(folder: DataFolder(root: mixedURL)), broken = UUID()
    try fm.createDirectory(at: mixedURL, withIntermediateDirectories: false)
    try await mixedStore.save(record, revision: 1)
    try Data("{\"summary\":".utf8).write(to: mixedURL.appendingPathComponent("Chats/\(broken).json"))
    let mixed = try await mixedStore.load(), unreadableDir = mixedURL.appendingPathComponent("Chats/Unreadable")
    let aside = try fm.contentsOfDirectory(atPath: unreadableDir.path)
    check(mixed.records.map(\.summary.id) == [record.summary.id] && mixed.unreadable.map(\.name) == ["\(broken).json"] && aside.count == 1 && aside[0].hasPrefix(broken.uuidString))
    try await check(mixedStore.load().unreadable.isEmpty)
    try JSONEncoder().encode(ChatRecord(summary: ChatSummary(id: broken, title: "Back", lastInteraction: Date()))).write(to: unreadableDir.appendingPathComponent(aside[0]))
    try await check(Set(mixedStore.load().records.map(\.summary.id)) == [record.summary.id, broken])

    // Issue #121: launch index defers inactive chats, preserves search preview/widget state, and recovers from corrupt index
    let launchURL = root.appendingPathComponent("launch"), launchStore = ChatStore(folder: DataFolder(root: launchURL))
    try fm.createDirectory(at: launchURL, withIntermediateDirectories: false)
    let activeRec = makeRecord("Active", project: "Clock", events: [prompt(1, "Optimize startup latency"), textEvent(2, "message", "Caching projects and skills.")])
    let idleRec = makeRecord("Idle", project: "Weather", events: [prompt(1, "Fix screen consent"), event(2, "finished", ["reason": .string("failed")])])
    try await launchStore.save(activeRec, revision: 1)
    try await launchStore.save(idleRec, revision: 1)
    let launch1 = try await launchStore.loadForLaunch(selected: activeRec.summary.id)
    check(launch1.records.count == 2 && launch1.deferredIDs == [idleRec.summary.id])
    check(launch1.records.first { $0.summary.id == activeRec.summary.id }?.events.count == 2)
    check(launch1.records.first { $0.summary.id == idleRec.summary.id }?.events.isEmpty == true)
    check(launch1.indexEntries[idleRec.summary.id]?.previewText.contains("Fix screen consent") == true)
    check(launch1.indexEntries[idleRec.summary.id]?.widgetFailed == true)
    let hydrated = try await launchStore.loadRecord(idleRec.summary.id)
    check(hydrated?.events.count == 2)
    // Corrupt index.json falls back cleanly to decoding all chat files
    try Data("{broken".utf8).write(to: launchURL.appendingPathComponent("Chats/index.json"))
    let launch2 = try await launchStore.loadForLaunch(selected: activeRec.summary.id)
    check(launch2.records.count == 2 && launch2.deferredIDs.isEmpty)
    print("ok: chat store deletion, retry, launch index and unreadable-file quarantine")
}

func checkChatAdoption() {
    let openerSession = UUID().uuidString.lowercased(), childSession = UUID().uuidString.lowercased()
    let opener = makeRecord("Plan", project: "Clock", sessionID: openerSession, task: agentTask("opener-task")), general = makeRecord("General", sessionID: openerSession)
    var openerWithModel = opener
    openerWithModel.summary.modelProvider = .anthropic
    openerWithModel.summary.modelName = "claude-opus-4-6"
    let opened = jsonValue(#"{"sessionID":"\#(childSession)","task":{"taskID":"child-task","kind":"agent"},"title":"Docs","prompt":"Write the README\nand the changelog","provider":"openAICodex","model":"gpt-5.4"}"#)
    let adopted = ChatAdoption.record(opened: opened, parent: openerWithModel, records: [openerWithModel], now: Date(timeIntervalSince1970: 7))
    check(adopted?.sessionID == childSession && adopted?.task == agentTask("child-task") && adopted?.summary.projectName == "Clock" && adopted?.summary.title == "Docs" && adopted?.summary.isWorking == true && adopted?.summary.lastInteraction == Date(timeIntervalSince1970: 7) && adopted?.summary.modelProvider == .openAICodex && adopted?.summary.modelName == "gpt-5.4" && adopted?.events.isEmpty == true)
    check(ChatAdoption.record(opened: opened, parent: openerWithModel, records: [openerWithModel, adopted!]) == nil)
    let untitled = jsonValue(#"{"sessionID":"\#(childSession)","task":{"taskID":"child-task","kind":"agent"},"prompt":"Write the README\nand the changelog"}"#)
    let inheritedModel = ChatAdoption.record(opened: untitled, parent: openerWithModel, records: [openerWithModel])
    check(inheritedModel?.summary.title == "Write the README" && inheritedModel?.summary.modelProvider == .anthropic && inheritedModel?.summary.modelName == "claude-opus-4-6")
    let elsewhere = jsonValue(#"{"sessionID":"\#(childSession)","task":{"taskID":"child-task","kind":"agent"},"title":"Docs","prompt":"p","projectID":"6f1c5b0e-0000-4000-8000-00000000f00d","projectName":"Far"}"#)
    check(ChatAdoption.record(opened: .object(["sessionID": .string("not-a-uuid")]), parent: opener, records: [opener]) == nil && ChatAdoption.record(opened: opened, parent: general, records: [general]) == nil && ChatAdoption.title(" ", prompt: nil).isEmpty)
    check(ChatAdoption.record(opened: elsewhere, parent: general, records: [general])?.summary.projectName == "Far" && ChatAdoption.record(opened: elsewhere, parent: opener, records: [opener])?.summary.projectName == "Far")

    func listed(_ state: TaskState, parent: String?, project: String? = nil, provider: AgentProvider? = nil, model: String? = nil) -> AgentSessionSummary {
        var s = AgentSessionSummary(sessionID: childSession, task: agentTask("child-task"), title: "Docs", state: state, updatedAt: Date(timeIntervalSince1970: 9), parentSessionID: parent, provider: provider, model: model)
        s.projectName = project
        return s
    }
    let missed = ChatAdoption.record(session: listed(.running, parent: openerSession, provider: .openAICodex, model: "gpt-5.4"), records: [openerWithModel])
    check(missed?.summary.projectName == "Clock" && missed?.summary.title == "Docs" && missed?.sessionID == childSession && missed?.summary.modelProvider == .openAICodex && missed?.summary.modelName == "gpt-5.4" && ChatAdoption.record(session: listed(.running, parent: openerSession), records: [openerWithModel, missed!]) == nil)
    check(ChatAdoption.record(session: listed(.succeeded, parent: openerSession), records: [opener]) == nil && ChatAdoption.record(session: listed(.running, parent: nil), records: [opener]) == nil && ChatAdoption.record(session: listed(.running, parent: "unknown"), records: [opener]) == nil)
    check(ChatAdoption.record(session: listed(.running, parent: openerSession, project: "Far"), records: [general])?.summary.projectName == "Far")

    let suite = "model-sync-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["claude-opus-4-6", "hidden-model"], forKey: "enabledModels.anthropic")
    defaults.set(["hidden-model"], forKey: "hiddenModels.anthropic")
    let limits = AgentModelLimits(contextWindow: 100_000, maxOutputTokens: 8192, reasoning: true)
    ModelLimitsStore.save(limits, for: .anthropic, model: "claude-opus-4-6", in: defaults)
    LiveModelLevels.save(["claude-opus-4-6": [.low, .high]], for: .anthropic, in: defaults)
    let syncRoot = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-sync-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: syncRoot) }
    EnabledModels.syncToDisk(in: defaults, dataRoot: syncRoot)
    let synced = try? ModelCatalogPreferences.loadState(in: syncRoot)
    check(synced?.entry(for: .anthropic)?.enabledModels == ["claude-opus-4-6"] && synced?.entry(for: .anthropic)?.limits?["claude-opus-4-6"] == limits && synced?.entry(for: .anthropic)?.reasoningEfforts?["claude-opus-4-6"] == [.low, .high])
    let perChat = ComposerModelSelection.selection(provider: .anthropic, model: "claude-opus-4-6", in: nil, defaults: defaults)
    check(perChat.provider == .anthropic && perChat.model == "claude-opus-4-6" && perChat.supportedEfforts == [.low, .high])
    print("ok: agent conversation adoption")
}

func checkSendingAndReclaim() throws {
    let file = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes")
    let sent = ComposerDraft(text: "Build it", attachments: [file]), second = ComposerDraft(text: "And test it"), sentEcho = prompt(1, "Build it", id: sent.id)
    func rec(_ sending: [ComposerDraft] = [sent], events: [TaskEvent] = [], draft: ComposerDraft? = nil) -> ChatRecord {
        var r = makeRecord(events: events)
        r.sending = sending
        if let draft {
            r.draft = draft
        }
        return r
    }

    var sending = rec([sent, second])
    check(sending.takeEchoed(by: [sentEcho]).map(\.draft.id) == [sent.id] && sending.sending?.map(\.id) == [second.id])
    _ = sending.takeEchoed(by: [event(2, "queued", ["id": .string(second.id.uuidString), "text": .string("And test it")])])
    check(sending.sending == nil)

    var failed = rec(), typedSince = rec(draft: ComposerDraft(text: "Next")), recordedFirst = rec(events: [sentEcho])
    check(failed.takeBack(sent) && failed.sending == nil && failed.draft.id == sent.id && failed.draft.text == "Build it" && failed.draft.attachments == [file] && transcript(failed.events, sending: failed.sending ?? []).messages.isEmpty)
    check(!typedSince.takeBack(sent) && typedSince.draft.text == "Next" && typedSince.sending == nil && !recordedFirst.takeBack(sent) && recordedFirst.draft.text.isEmpty)

    var killed = rec(), edited = rec(), merged = rec(draft: ComposerDraft(text: "Typed after")), settled = rec(events: [sentEcho])
    killed.reclaimUnsent()
    check(killed.sending == nil && killed.draft.id == sent.id && killed.draft.attachments == [file] && killed.takeEchoed(by: [sentEcho]).isEmpty && killed.draft.text.isEmpty)
    edited.reclaimUnsent()
    edited.draft.text = "Build it twice"
    _ = edited.takeEchoed(by: [sentEcho])
    merged.reclaimUnsent()
    settled.reclaimUnsent()
    check(edited.draft.text == "Build it twice" && merged.draft.text == "Build it\n\nTyped after" && merged.draft.attachments == [file] && settled.sending == nil && settled.draft.text.isEmpty)

    let stored = try JSONEncoder().encode(killed), reread = try JSONDecoder().decode(ChatRecord.self, from: stored)
    var pending = killed
    pending.sending = [sent]
    try check(!String(decoding: stored, as: UTF8.self).contains("\"sending\"") && reread.sending == nil && reread.draft.text.isEmpty && roundTrip(pending).sending?.first?.attachments == [file])
    print("ok: echo settlement, failed-send takeback, relaunch reclaim and codable compatibility")
}

func checkReopenAndReplay() throws {
    let firstID = UUID(), sent = ComposerDraft(text: "Build it")
    let history = [
        prompt(1, "Tell me a story", id: firstID), event(2, "messageStarted"), textEvent(3, "thinking", "A short one"),
        textEvent(4, "text", "Once"), textEvent(5, "text", " upon"), textEvent(6, "text", " a"), textEvent(7, "text", " time"),
        event(8, "finished"), textEvent(9, "steer", "From another chat"), event(10, "messageStarted"), textEvent(11, "message", "Noted."), event(12, "finished"),
    ]
    var reopened = makeRecord("Story", events: history, task: agentTask())
    let before = transcript(reopened.events, sending: [sent]).messages
    reopened.reopen(as: agentTask())
    check(reopened.events == history && reopened.cursor == .start && reopened.take([prompt(1, "Tell me a story", id: firstID), event(2, "messageStarted"), textEvent(3, "thinking", "A short one")]).isEmpty)
    check(reopened.events == history && reopened.cursor == EventSeq(3) && transcript(reopened.events, sending: [sent]).messages == before)

    let rest = [
        textEvent(4, "text", "Once upon a time"), event(5, "finished"), textEvent(6, "steer", "From another chat"), event(7, "messageStarted"),
        textEvent(8, "message", "Noted."), event(9, "finished"), prompt(10, "Build it", id: sent.id), textEvent(11, "text", "Done"),
    ]
    var relaunched = try roundTrip(reopened)
    check(relaunched.cursor == EventSeq(3) && relaunched.take(rest).map(\.seq) == [EventSeq(10), EventSeq(11)])
    check(reopened.take(rest).map(\.seq) == [EventSeq(10), EventSeq(11)] && reopened.events.count == history.count + 2 && reopened.cursor == EventSeq(11))
    let after = transcript(reopened.events).messages
    check(Array(after.prefix(before.count - 2)) == Array(before.prefix(before.count - 2)) && after[before.count - 2].id == before[before.count - 2].id && Set(after.map(\.id)).count == after.count && after.last { $0.role == .user }?.id == sent.id && after.last?.text == "Done")
    check(reopened.take([textEvent(12, "text", " now")]).count == 1)

    var unknownHistory = makeRecord("Lost", events: history), firstTask = makeRecord("New"), sameTask = reopened
    unknownHistory.reopen(as: agentTask())
    firstTask.reopen(as: agentTask())
    sameTask.reopen(as: reopened.task!)
    check(unknownHistory.take([prompt(1, "Build it", id: sent.id)]).count == 1 && firstTask.take([event(1, "error", ["message": .string("Sign in first")])]).count == 1 && sameTask.events == reopened.events && sameTask.cursor == EventSeq(12))

    let compactionReplay = history + [event(13, "compactionStarted"), event(14, "compactionFinished", ["outcome": .string("compacted")])]
    var compacted = makeRecord("Long", events: compactionReplay, task: agentTask())
    compacted.reopen(as: agentTask())
    check(compacted.take(compactionReplay).isEmpty && compacted.take([event(15, "compactionStarted"), event(16, "compactionFinished", ["outcome": .string("tooShort")])]).map(\.kind) == ["compactionStarted", "compactionFinished"])
    print("ok: reopened session replay skips history and preserves row identities")
}

func checkReplayEnd() {
    let history = [prompt(1, "Build it", id: UUID()), event(2, "messageStarted"), textEvent(3, "thinking", "Reading the project"), approvalReq(4, "a1"), stateEvent(5, .waitingForApproval), approvalRes(6, "a1", "approve"), stateEvent(7, .running), textEvent(8, "text", "Building")]
    let shown = transcript(history)
    check(shown.isWorking)
    func reopened() -> ChatRecord {
        var r = makeRecord("Build", events: history, task: agentTask(), isWorking: true); r.reopen(as: agentTask()); return r
    }
    func end(_ seq: Int, _ state: TaskState) -> TaskEvent {
        stateEvent(UInt64(seq), state, message: "The background process for this task stopped.")
    }
    func batch(_ r: ChatRecord, _ state: TaskState, at end: TaskEvent, events: [TaskEvent] = []) -> TaskEventBatch {
        TaskEventBatch(taskID: r.task!.taskID, events: events, state: state, lastSeq: end.seq, finished: true)
    }

    for (state, replayed, oneBatch) in [(TaskState.failed, 0, true), (.interrupted, 3, true), (.interrupted, 5, false), (.failed, history.count, false), (.cancelled, history.count, true), (.cancelled, 7, false)] {
        var record = reopened()
        let ending = end(replayed + 1, state), read = Array(history.prefix(replayed))
        let taken = oneBatch ? record.take(read + [ending]) : record.take(read) + record.take([ending])
        let ended = transcript(record.events)
        check(taken == [ending] && record.events == history + [ending] && record.replay == nil && record.cursor == ending.seq)
        check(!ended.isWorking && !ended.isCompacting && ended.messages.map(\.id) == shown.messages.map(\.id) && record.missedEnd(of: batch(record, state, at: ending, events: [ending]), isWorking: ended.isWorking) == nil)
    }

    var replayed = reopened()
    let next = prompt(UInt64(history.count + 1), "And test it", id: UUID())
    check(replayed.take(Array(history.prefix(5))).isEmpty && replayed.take(Array(history.dropFirst(5))).isEmpty && replayed.events == history && replayed.cursor == history.last?.seq)
    check(replayed.take([next]) == [next] && replayed.replay == nil && Array(transcript(replayed.events).messages.prefix(shown.messages.count)).map(\.id) == shown.messages.map(\.id))

    var swallowed = reopened(), cache = ChatTranscriptCache()
    let lost = end(history.count + 1, .interrupted)
    check(swallowed.take(history).isEmpty)
    swallowed.replay?.cursor = lost.seq
    let atEnd = batch(swallowed, .interrupted, at: lost)
    func cached(_ r: ChatRecord) -> ChatTranscript {
        cache.transcript(of: r, now: Date(), isFollowed: { _ in true }, conversationTitle: { _ in nil }) { _ in nil }
    }
    let stuck = cached(swallowed)
    check(swallowed.take(atEnd.events).isEmpty && stuck.isWorking && stuck.messages.count == shown.messages.count + 1 && stuck.messages.last?.role.isThinking == true && swallowed.missedEnd(of: atEnd, isWorking: stuck.isWorking) == lost.seq)
    check(swallowed.missedEnd(of: TaskEventBatch(taskID: atEnd.taskID, events: [], state: .running, lastSeq: lost.seq, finished: false), isWorking: true) == nil)
    check(swallowed.missedEnd(of: TaskEventBatch(taskID: atEnd.taskID, events: [], state: .failed, lastSeq: .start, finished: true), isWorking: true) == nil && swallowed.missedEnd(of: batch(swallowed, .interrupted, at: end(history.count + 2, .interrupted)), isWorking: true) == nil)

    var refused = swallowed
    check(!refused.takeMissedEnd(stateEvent(lost.seq.rawValue, .running), at: lost.seq) && !refused.takeMissedEnd(end(history.count, .interrupted), at: lost.seq) && !refused.takeMissedEnd(nil, at: lost.seq) && refused.events == history && refused.replay != nil && !refused.summary.isWorking)
    check(swallowed.takeMissedEnd(lost, at: lost.seq) && swallowed.events == history + [lost] && swallowed.replay == nil && swallowed.cursor == lost.seq)
    let converged = cached(swallowed)
    check(!converged.isWorking && !swallowed.summary.isWorking && converged.messages.map(\.id) == shown.messages.map(\.id) && converged.messages == transcript(swallowed.events).messages)
    check(swallowed.take(atEnd.events).isEmpty && swallowed.missedEnd(of: atEnd, isWorking: converged.isWorking) == nil && !swallowed.takeMissedEnd(lost, at: lost.seq) && swallowed.events.count == history.count + 1)
    print("ok: replay ending and missed-end recovery")
}

func checkAbandonedApproval() {
    let prefix = [prompt(1, "Run it", id: UUID()), event(2, "messageStarted"), toolCall(3, "t1", "shell_run"), approvalReq(4, "a1"), stateEvent(5, .waitingForApproval)]
    let history = prefix + [stateEvent(6, .interrupted)], replay = prefix + [approvalRes(6, "a1", "deny"), stateEvent(7, .running)]
    let next = [prompt(8, "Try it again", id: UUID()), event(9, "messageStarted"), toolCall(10, "t2", "shell_run"), approvalReq(11, "a2"), stateEvent(12, .waitingForApproval)]
    func reopened(_ events: [TaskEvent]) -> ChatRecord {
        var r = makeRecord("Run", events: events, task: agentTask()); r.reopen(as: agentTask()); return r
    }
    func pending(_ r: ChatRecord) -> [String] {
        let t = transcript(r.events); return t.messages.filter(\.role.needsApproval).compactMap { t.approvalIDs[$0.id] }
    }

    for size in [replay.count + next.count, 3, 1] {
        var record = reopened(history), taken: [TaskEvent] = []
        let all = replay + next
        for start in stride(from: 0, to: all.count, by: size) {
            taken += record.take(Array(all[start ..< min(start + size, all.count)]))
        }
        let t = transcript(record.events)
        check(taken == [replay[5]] + next && record.events == history + [replay[5]] + next && record.replay == nil && pending(record) == ["a2"])
        check(t.messages.flatMap(\.trace).first { t.approvalIDs[$0.id] == "a1" }?.role == .approval(.deny))
    }

    var quiet = reopened(history), settled = reopened(replay), stuck = reopened(history + next)
    let again = replay + next + [approvalRes(13, "a2", "deny"), stateEvent(14, .running)]
    check(quiet.take(replay) == [replay[5]] && quiet.replay != nil && pending(quiet).isEmpty && quiet.take([next[0]]) == [next[0]] && quiet.replay == nil)
    check(settled.take(replay).isEmpty && settled.events == replay && stuck.take(again) == [replay[5], again[12]] && pending(stuck).isEmpty && stuck.replay != nil)
    print("ok: abandoned approval resolution during replay")
}

func checkDroppedMessages() {
    func queued(_ seq: UInt64, _ id: UUID, _ text: String, files: [String] = []) -> TaskEvent {
        event(seq, "queued", ["id": .string(id.uuidString), "text": .string(text), "attachments": .array(files.map { .object(["path": .string($0), "name": .string($0), "mimeType": .string("text/plain")]) })])
    }
    let notes = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes"), log = ComposerAttachment(name: "build.log", data: Data("log".utf8), text: "log")
    let files = ["Attachments/notes": notes, "Attachments/log": log], read: (AgentAttachment) -> ComposerAttachment? = { files[$0.path] }
    let first = UUID(), second = UUID(), taken = UUID()
    let events = [queued(1, first, "Build it", files: ["Attachments/notes"]), queued(2, taken, "Taken by the run"), prompt(3, "Taken by the run", id: taken), queued(4, second, "And test it", files: ["Attachments/log"])]
    let empty = ComposerDraft(), typed = ComposerDraft(text: "Typed later", attachments: [ComposerAttachment(name: "shot.png", data: Data([1]), isImage: true)])
    let both = DroppedMessages.returning([second, first], from: events, to: empty, attachment: read)
    let merged = DroppedMessages.returning([first], from: events, to: typed, attachment: read)
    let intoFiles = DroppedMessages.returning([second], from: events, to: ComposerDraft(attachments: [notes]), attachment: read)
    let gone = DroppedMessages.returning([first, second], from: events, to: empty) { $0.path == "Attachments/log" ? nil : read($0) }
    check(both?.draft.text == "Build it\n\nAnd test it" && both?.draft.attachments == [notes, log] && both?.draft.id == empty.id && both?.messages == 2 && both?.attachmentsLeftOut == 0)
    check(merged?.draft.text == "Build it\n\nTyped later" && merged?.draft.attachments == [notes] + typed.attachments && merged?.draft.id == typed.id)
    check(intoFiles?.draft.text == "And test it" && intoFiles?.draft.attachments == [log, notes] && gone?.draft.text == "Build it\n\nAnd test it" && gone?.draft.attachments == [notes] && gone?.attachmentsLeftOut == 1)
    check(DroppedMessages.returning([first], from: events + [queued(5, first, "Build it", files: ["Attachments/notes"])], to: empty, attachment: read)?.draft.text == "Build it" && DroppedMessages.returning([UUID()], from: events, to: typed, attachment: read) == nil)
    print("ok: dropped queued messages return to composer")
}

func checkVideoAttachments() {
    check(VideoFramePlan.times(duration: nil) == [0] && VideoFramePlan.times(duration: .infinity) == [0] && VideoFramePlan.times(duration: 0) == [0] && VideoFramePlan.times(duration: -3) == [0])
    check(VideoFramePlan.times(duration: 0.1) == [0.05] && VideoFramePlan.times(duration: 2) == [0.25, 0.75, 1.25, 1.75] && VideoFramePlan.times(duration: 1e300).count == AgentVideoPart.maximumFrames)
    let hour = VideoFramePlan.times(duration: 3600)
    check(hour.count == 8 && hour.first == 225 && hour.last == 3375 && VideoFramePlan.tolerance(duration: 3600, count: 8) == 112.5 && VideoFramePlan.tolerance(duration: nil, count: 1) == nil)
    check(AgentVideoPart.evenly(Array(0 ..< 8), keeping: 4) == [1, 3, 5, 7] && AgentVideoPart.evenly([1, 2], keeping: 5) == [1, 2] && AgentVideoPart.evenly([1, 2, 3], keeping: 1) == [2] && AgentVideoPart.evenly([1], keeping: 0).isEmpty)
    check(VideoFramePlan.frameName(video: "My clip.mov", time: 63.46) == "My clip at 1m03.5s.jpg" && VideoFramePlan.timeText(59.96) == "1m00.0s" && VideoFramePlan.timeText(.nan) == "0m00.0s")
    check(VideoFramePlan.frameName(video: String(repeating: "长", count: 300) + ".mp4", time: 4).utf8.count <= 255)
    check(VideoFramePlan.isWorthExporting(estimatedBytes: 0, limit: 100) && VideoFramePlan.isWorthExporting(estimatedBytes: 110, limit: 100) && !VideoFramePlan.isWorthExporting(estimatedBytes: 111, limit: 100))

    func video(_ name: String, frames: Int = 8, file: Bool = true) -> ComposerAttachment {
        ComposerAttachment(name: name, data: Data((file ? name : "").utf8), video: ComposerVideo(duration: 8, frames: (0 ..< frames).map { .init(time: Double($0) + 0.5, data: Data([UInt8($0)])) }))
    }
    func sent(_ attachments: [ComposerAttachment]) -> (saved: [AgentAttachment], files: [String: ComposerAttachment]) {
        var files: [String: ComposerAttachment] = [:]
        let saved = ComposerAttachment.wireParts(of: attachments).enumerated().map { index, part in
            files["Attachments/\(index)"] = part.file
            return AgentAttachment(path: "Attachments/\(index)", name: part.file.name, mimeType: part.file.isImage ? "image/jpeg" : "video/mp4", video: part.video)
        }
        return (saved, files)
    }
    let notes = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes"), clip = video("clip.mov"), long = video("long.mov", frames: 3, file: false)
    let mixed = [notes, clip, long, clip], wire = sent(mixed)
    let fromWire: (AgentAttachment) -> ComposerAttachment? = { wire.files[$0.path] }
    check(wire.saved.count == 1 + 9 + 3 + 9 && AgentPromptRequest.attachmentCount(wire.saved.map(\.video)) == 4)
    check(ComposerAttachment.merging(wire.saved, read: fromWire) == mixed)
    check(ComposerAttachment.merging(wire.saved) { $0.path == "Attachments/1" ? nil : fromWire($0) }[1].video?.frames.count == 8)

    let events = [event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("Look"), "attachments": JSONValue.array(wire.saved.map { jsonValue(String(decoding: try! JSONEncoder().encode($0), as: UTF8.self)) })]), event(2, "finished")]
    check(transcript(events, attachment: fromWire).messages.first { $0.role == .user }?.attachments == mixed)

    let full = (0 ..< 8).map { video("\($0).mov") }, crowded = sent(full)
    let request = AgentPromptRequest(sessionID: "s", text: "t", attachments: crowded.saved.enumerated().map { AgentInputAttachment(descriptor: DescriptorSlot(index: $0), name: $1.name, mimeType: $1.mimeType, video: $1.video) })
    check(crowded.saved.count == 64 && request.isWithinAttachmentLimits && ComposerAttachment.merging(crowded.saved) { crowded.files[$0.path] }.allSatisfy { $0.video?.frames.count == 7 && !$0.data.isEmpty })

    let old = try? JSONDecoder().decode(ComposerDraft.self, from: Data(#"{"id":"\#(UUID().uuidString)","text":"Hi","attachments":[{"id":"\#(UUID().uuidString)","name":"a.png","data":"AQ==","isImage":true}]}"#.utf8))
    check(old?.attachments.first?.name == "a.png" && old?.attachments.first?.video == nil)
    let draft = ComposerDraft(text: "Hi", attachments: [clip])
    check((try? JSONDecoder().decode(ComposerDraft.self, from: JSONEncoder().encode(draft)))?.attachments == draft.attachments)

    let id = UUID(), queued = [event(1, "queued", ["id": .string(id.uuidString), "text": .string("Look"), "attachments": events[0].payload!["attachments"]!])]
    let back = DroppedMessages.returning([id], from: queued, to: ComposerDraft(), attachment: fromWire)
    let lost = DroppedMessages.returning([id], from: queued, to: ComposerDraft()) { $0.video == nil ? nil : fromWire($0) }
    check(back?.draft.attachments == mixed && back?.attachmentsLeftOut == 0 && lost?.draft.attachments == Array(mixed.dropFirst()) && lost?.attachmentsLeftOut == 1)
    print("ok: video attachments travel as frames and come back as one")
}

func checkDeletedProjects() {
    let weather = ChatSummary(title: "Rain", lastInteraction: Date(), projectName: "Weather"), weatherToo = ChatSummary(title: "Wind", lastInteraction: Date(), projectName: "Weather")
    let clock = ChatSummary(title: "Alarm", lastInteraction: Date(), projectName: "Clock"), general = ChatSummary(title: "Hello", lastInteraction: Date(), projectName: nil)
    let chats = [weather, clock, general, weatherToo], seenBoth: Set = ["Clock", "Weather"]

    let gone = DeletedProjects.gone(from: chats, listed: ["Clock", ".Weather.creating-1a2b3c4d"], seen: seenBoth)
    check(gone.projects == ["Weather"] && gone.conversations == [weather.id, weatherToo.id] && DeletedProjects.gone(from: chats, listed: ["Clock", "Weather"], seen: seenBoth) == .init() && DeletedProjects.gone(from: chats, listed: [], seen: []) == .init())
    check(DeletedProjects.gone(from: chats, listed: [], seen: ["Clock"]).projects == ["Clock"] && DeletedProjects.gone(from: [general], listed: [], seen: seenBoth).conversations.isEmpty)
    check(DeletedProjects.gone(from: [ChatSummary(title: "Menu", lastInteraction: Date(), projectName: "Caf\u{E9}")], listed: ["Cafe\u{301}"], seen: ["Caf\u{E9}"]).conversations.isEmpty)

    let fm = FileManager.default, base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("apelin-deleted-projects-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? fm.removeItem(at: base) }
    let folder = DataFolder(home: base.appendingPathComponent("mobile").path), other = DataFolder(home: base.appendingPathComponent("container").path)
    func mkdir(_ url: URL) {
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
    mkdir(folder.root)
    check(DeletedProjects.gone(from: chats, in: folder) == .init() && !fm.fileExists(atPath: DeletedProjects.seenFile(in: folder).path))
    for name in ["Clock", "Weather"] {
        mkdir(folder.projects.appendingPathComponent(name))
    }
    check(DeletedProjects.gone(from: chats, in: folder) == .init() && DeletedProjects.gone(from: chats, in: folder) == .init())

    try? fm.removeItem(at: folder.projects.appendingPathComponent("Weather"))
    let removed = DeletedProjects.gone(from: chats, in: folder), left = [clock, general]
    check(removed.projects == ["Weather"] && removed.conversations == [weather.id, weatherToo.id] && DeletedProjects.gone(from: chats, in: folder) == removed)
    check(DeletedProjects.gone(from: left, in: folder) == .init() && DeletedProjects.gone(from: left + [ChatSummary(title: "Fog", lastInteraction: Date(), projectName: "Weather")], in: folder) == .init())
    try? fm.removeItem(at: folder.projects.appendingPathComponent("Clock"))
    check(DeletedProjects.gone(from: [general], in: folder) == .init())

    let alarm = ChatSummary(title: "Snooze", lastInteraction: Date(), projectName: "Alarm")
    mkdir(folder.projects.appendingPathComponent("Alarm"))
    check(DeletedProjects.gone(from: [alarm], in: folder) == .init())
    try? fm.removeItem(at: folder.projects)
    check(DeletedProjects.gone(from: [alarm], in: folder) == .init())
    mkdir(folder.projects)
    check(DeletedProjects.gone(from: [alarm], in: folder) == .init())

    mkdir(other.projects)
    check(DeletedProjects.gone(from: chats, in: other) == .init() && DeletedProjects.gone(from: chats, in: other) == .init())

    mkdir(folder.projects.appendingPathComponent("Alarm"))
    check(DeletedProjects.gone(from: [alarm], in: folder) == .init())
    try? Data("{".utf8).write(to: DeletedProjects.seenFile(in: folder))
    try? fm.removeItem(at: folder.projects.appendingPathComponent("Alarm"))
    check(DeletedProjects.gone(from: [alarm], in: folder) == .init())

    let elsewhere = base.appendingPathComponent("Elsewhere", isDirectory: true)
    try? fm.moveItem(at: folder.projects, to: elsewhere)
    try? fm.createSymbolicLink(at: folder.projects, withDestinationURL: elsewhere)
    check(DeletedProjects.reading(in: folder) == nil)
    print("ok: deleted project detection and seen-list safety")
}

func checkContainerDataFolder() {
    let fm = FileManager.default, base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("apelin-container-data-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? fm.removeItem(at: base) }
    let mobile = base.appendingPathComponent("var/mobile", isDirectory: true), outside = base.appendingPathComponent("outside", isDirectory: true)
    let folder = DataFolder(home: mobile.path), stray = DataFolder(home: mobile.appendingPathComponent("Containers/Data/Application/0F1E2D3C-0000-4000-8000-000000000000").path)
    let only = "\(UUID()).json", newer = "\(UUID()).json", older = "\(UUID()).json", temporary = "\(UUID())"
    let earlier = Date(timeIntervalSince1970: 1_790_000_000), later = earlier.addingTimeInterval(60)
    func write(_ text: String, _ path: String, in root: URL, at date: Date? = nil) {
        let url = root.appendingPathComponent(path)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
        _ = date.map { try? fm.setAttributes([.modificationDate: $0], ofItemAtPath: url.path) }
    }
    func text(_ path: String, in root: URL) -> String? {
        (try? Data(contentsOf: root.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }
    func exists(_ path: String, in root: URL) -> Bool {
        var info = stat(); return lstat(root.appendingPathComponent(path).path, &info) == 0
    }

    for (content, path, date) in [
        ("only", "Chats/\(only)", nil as Date?), ("container's, later", "Chats/\(newer)", later), ("container's, earlier", "Chats/\(older)", earlier),
        ("{", "Chats/Unreadable/\(only)", nil), ("upload", "Chats/Uploads/0001/photo.jpg", nil), ("launch", "Journal/Dog_2026-11-01_10-00-00_abcdefgh.log", nil),
        ("mine", "skills/mine/SKILL.md", nil), ("notes", "Temporary/\(temporary)/notes.txt", nil), ("result", "console/out/run.jsonl", nil),
        ("{}", "console/running/script.json", nil), ("into a link", "inbox/archive.tar", nil),
    ] {
        write(content, path, in: stray.root, at: date)
    }
    write("secret", "secret.txt", in: outside)
    try? fm.createDirectory(at: stray.projects, withIntermediateDirectories: true)
    try? fm.createSymbolicLink(at: stray.root.appendingPathComponent("Chats/link.json"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
    try? fm.createSymbolicLink(at: stray.root.appendingPathComponent("Linked"), withDestinationURL: outside)
    check(ContainerDataFolder.recover(from: stray, into: folder) == nil && exists("Chats/\(only)", in: stray.root))

    write("mobile's, earlier", "Chats/\(newer)", in: folder.root, at: earlier)
    write("mobile's, later", "Chats/\(older)", in: folder.root, at: later)
    write("agent", "Journal/Agent/session.log", in: folder.root)
    try? fm.createSymbolicLink(at: folder.root.appendingPathComponent("inbox"), withDestinationURL: outside)
    let kept = MemoryRecord(title: "Kept", body: "The agent saved this."), added = MemoryRecord(title: "Added", body: "The reader typed this in Settings.")
    _ = try? MemoryStore(root: folder.root).save(kept, revision: "empty")
    _ = try? MemoryStore(root: stray.root).save(added, revision: "empty")
    _ = (try? MemoryStore(root: stray.root).read()).map { try? MemoryStore(root: stray.root).save(MemoryRecord(id: kept.id, title: "Kept", body: "Another text under the same ID."), revision: $0.revision) }

    let linked = DataFolder(home: base.appendingPathComponent("linked").path)
    try? fm.createDirectory(at: linked.root.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? fm.createSymbolicLink(at: linked.root, withDestinationURL: stray.root)
    check(ContainerDataFolder.recover(from: folder, into: folder) == nil && ContainerDataFolder.recover(from: linked, into: folder) == nil)

    let recovery = ContainerDataFolder.recover(from: stray, into: folder, now: later)!, aside = stray.root.deletingLastPathComponent().appendingPathComponent("wiki.qaq.apelin.migrated")
    check(Set(recovery.moved) == ["Chats/\(only)", "Chats/Unreadable/\(only)", "Chats/Uploads/0001/photo.jpg", "Journal/Dog_2026-11-01_10-00-00_abcdefgh.log", "Temporary/\(temporary)/notes.txt", "console/out/run.jsonl", "skills/mine/SKILL.md"])
    check(text("Chats/\(only)", in: folder.root) == "only" && text("Chats/Uploads/0001/photo.jpg", in: folder.root) == "upload" && text("skills/mine/SKILL.md", in: folder.root) == "mine" && text("Journal/Agent/session.log", in: folder.root) == "agent")
    check(recovery.replaced == ["Chats/\(newer)"] && text("Chats/\(newer)", in: folder.root) == "container's, later" && recovery.kept == ["Chats/\(older)"] && text("Chats/\(older)", in: folder.root) == "mobile's, later")
    check(Set(recovery.left) == ["Chats/link.json", "Linked", "console/running", "inbox"] && !exists("Chats/link.json", in: folder.root) && !exists("Linked", in: folder.root) && !exists("console/running", in: folder.root) && !exists("Projects", in: folder.root))
    check((try? fm.contentsOfDirectory(atPath: outside.path)) == ["secret.txt"] && recovery.memories == 1 && recovery.memoriesLeft == 1 && ((try? MemoryStore(root: folder.root).read().records) ?? []) == [kept, added])
    check(recovery.setAside == "wiki.qaq.apelin.migrated" && !fm.fileExists(atPath: stray.root.path) && ContainerDataFolder.recover(from: stray, into: folder) == nil)
    check(text("Chats/\(newer)", in: aside) == "mobile's, earlier" && text("Chats/\(older)", in: aside) == "container's, earlier" && text("console/running/script.json", in: aside) == "{}" && text("inbox/archive.tar", in: aside) == "into a link")

    write("again", "Chats/\(UUID()).json", in: stray.root)
    let second = ContainerDataFolder.recover(from: stray, into: folder, now: later)
    check(second?.moved.count == 1 && second?.setAside == "wiki.qaq.apelin.migrated-20260921-141420")
    print("ok: container data folder migration (#37)")
}

func checkChatSummaryNaming() throws {
    var renamed = ChatSummary.untitled(lastInteraction: Date(), projectName: nil)
    renamed.suggestTitle("Opening words")
    check(renamed.title == "Opening words" && renamed.isNamedByReader == nil && !renamed.rename(to: " \n\t ") && renamed.title == "Opening words" && renamed.isNamedByReader == nil)
    check(renamed.rename(to: "  Release checklist  ") && renamed.title == "Release checklist" && renamed.isNamedByReader == true)
    renamed.suggestTitle("Agent title after the rename")
    var relaunched = try roundTrip(ChatRecord(summary: renamed)).summary
    relaunched.suggestTitle("Title replayed from the start of the task")
    check(renamed.title == "Release checklist" && relaunched.title == "Release checklist" && relaunched.isNamedByReader == true && relaunched.rename(to: "Second name") && relaunched.title == "Second name")

    func savedSummary(_ title: String, namedByReader: Bool? = nil) throws -> ChatSummary {
        let named = namedByReader.map { ",\"isNamedByReader\":\($0)" } ?? ""
        return try JSONDecoder().decode(ChatSummary.self, from: Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"\#(title)","updated":0,"isPinned":false,"isWorking":false\#(named)}"#.utf8))
    }
    try check(savedSummary("Old").isNamedByReader == nil)

    var fresh = ChatSummary.untitled(lastInteraction: Date(), projectName: "Clock")
    let freshSaved = try roundTrip(ChatRecord(summary: fresh)).summary
    check(fresh.isUntitled && fresh.displayTitle == String(localized: "New Chat") && freshSaved.isUntitled && freshSaved.title.isEmpty)
    fresh.nameAfterFirstMessage(text: "Hook the lock screen", attachmentName: "notes.txt")
    fresh.nameAfterFirstMessage(text: "Then the home screen", attachmentName: nil)
    check(!fresh.isUntitled && fresh.title == "Hook the lock screen")
    fresh.suggestTitle("Lock screen tweak")
    check(fresh.displayTitle == "Lock screen tweak")

    var attached = ChatSummary.untitled(lastInteraction: Date(), projectName: nil), empty = attached, longOpening = attached
    attached.nameAfterFirstMessage(text: "", attachmentName: "crash.ips")
    empty.nameAfterFirstMessage(text: "", attachmentName: nil)
    longOpening.nameAfterFirstMessage(text: String(repeating: "a", count: 200), attachmentName: nil)
    var savedUntitled = try savedSummary("New Chat")
    check(attached.title == "crash.ips" && empty.isUntitled && longOpening.title.count == 80 && savedUntitled.isUntitled && savedUntitled.displayTitle == String(localized: "New Chat"))
    savedUntitled.nameAfterFirstMessage(text: "Make a tweak", attachmentName: nil)
    try check(savedUntitled.title == "Make a tweak" && savedSummary("New Chat", namedByReader: true).title == "New Chat" && savedSummary("Docs").title == "Docs")

    let languages = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-languages-\(UUID())")
    defer { try? FileManager.default.removeItem(at: languages) }
    for (lang, translation) in [("ja", "新規チャット"), ("fr", "Nouvelle discussion"), ("ar", "محادثة جديدة")] {
        let folder = languages.appendingPathComponent("\(lang).lproj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("\"New Chat\" = \"\(translation)\";\n\"Send\" = \"-\";\n".utf8).write(to: folder.appendingPathComponent("Localizable.strings"))
    }
    check(ChatSummary.placeholderTitles(in: Bundle(path: languages.path)!) == ["New Chat", "新規チャット", "Nouvelle discussion", "محادثة جديدة"])
    print("ok: conversation naming, reader renames and untitled placeholders")
}
