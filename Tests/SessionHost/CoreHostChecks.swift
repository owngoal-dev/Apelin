import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

// Core session host mechanics: TaskRegistry persistence/corruption/recovery, TaskResume,
// CallerPolicy, UIAction scoping, ProtectedEditor/BackupStore/FileScopes, AttachmentCopies,
// Patience, TerminalSession/TerminalHost, and shell_run lookup/presets/drain/stop.

private final class FakeTaskWorker: @unchecked Sendable {
    let host: WorkerChannel; let worker: WorkerChannel; let lock = NSLock()
    var seen: [(taskID: TaskID?, resumed: Bool, operation: AppOperation)] = []
    var hang = false; var holdEnds: Gate?; var registry: TaskRegistry?
    private let eventContinuation: AsyncStream<(TaskRegistry, TaskID, String, JSONValue?)>.Continuation

    init() throws {
        let (eventStream, eventContinuation) = AsyncStream<(TaskRegistry, TaskID, String, JSONValue?)>.makeStream()
        self.eventContinuation = eventContinuation
        Task {
            for await (reg, taskID, kind, payload) in eventStream {
                await reg.append(taskID, kind: kind, payload: payload)
            }
        }
        let (local, remote) = try WorkerChannel.makePair()
        host = WorkerChannel(adopting: local); worker = WorkerChannel(adopting: remote)
        worker.onRequest { [self] req in
            let (hang, gate) = lock.withLock { () -> (Bool, Gate?) in
                seen.append((req.taskID, req.resumed, req.request.operation)); return (self.hang, self.holdEnds)
            }
            if let taskID = req.taskID, !hang {
                Task {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    try? self.worker.sendEvent(taskID: taskID, kind: "log", payload: .object(["line": .string(req.resumed ? "again" : "first")]))
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    if let gate {
                        await gate.wait()
                    }
                    try? self.worker.sendEvent(taskID: taskID, kind: TaskEvent.stateKind, payload: .object(["state": .string(TaskState.succeeded.rawValue)]))
                }
            }
            return (.success(req.request.requestID, Acknowledged()), [])
        }
        host.onEvent { [self] frame in
            guard let taskID = frame.header.taskID, let kind = frame.header.name, let reg = lock.withLock({ self.registry }) else { return }
            let payload = frame.body.isEmpty ? nil : try? JSONCoding.decode(JSONValue.self, from: frame.body)
            eventContinuation.yield((reg, taskID, kind, payload))
        }
        worker.start(); host.start()
    }

    deinit { eventContinuation.finish() }

    func resumer(_ registry: TaskRegistry, refuse: Bool = false) -> TaskResume {
        lock.withLock { self.registry = registry }
        return TaskResume(
            registry: registry,
            dispatch: { [host] rec, req in try await host.call(req, taskID: rec.id, resumed: true).0 },
            recheck: { caller, _ in refuse && caller.isAgent ? ApelinError(.denied, "approval required") : nil },
        )
    }
}

func taskRegistryAndResumeChecks() async throws {
    @discardableResult
    func loadRegistry(_ dir: URL) async -> (TaskRegistry, [TaskRegistry.Record]) {
        let r = TaskRegistry(directory: dir); return await (r, r.load())
    }
    func logLine(_ r: TaskRegistry, _ id: TaskID, _ line: String) async {
        await r.append(id, kind: "log", payload: .object(["line": .string(line)]))
    }

    // MARK: Persistence, supersede, confirmLoaded & event ordering

    do {
        let dir = scratch.appendingPathComponent("tasks")
        let (first, _) = await loadRegistry(dir)
        let resumable = await first.create(kind: .install, owner: nil)
        let plain = await first.create(kind: .build, owner: .build, ownerKey: "b1")
        let done = await first.create(kind: .environment, owner: .environment)
        await first.append(resumable.taskID, kind: "stage", payload: .object(["stage": .string("staged")]))
        await first.setResume(resumable.taskID, .object(["installationID": .string("x")]))
        await logLine(first, plain.taskID, "one")
        await first.finish(done.taskID, .succeeded)
        let active = await first.activeByKind
        check(active == ["install": 1, "build": 1], "active tasks counted by kind")

        let (second, unfinished) = await loadRegistry(dir)
        await second.interrupt(plain.taskID)
        let (interrupted, finishedRec) = await (second.record(plain.taskID), second.record(done.taskID))
        let replay = try await second.attach(plain.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        let resumed = try await second.attach(resumable.taskID, as: .buildAttach, afterSeq: EventSeq(1), waitMilliseconds: 0)
        check(Set(unfinished.map(\.id)) == [resumable.taskID, plain.taskID] && unfinished.first { $0.id == resumable.taskID }?.resume?["installationID"]?.stringValue == "x" && interrupted?.state == .interrupted && replay.events.map(\.kind) == ["log", "state"] && replay.events.map(\.seq.rawValue) == [1, 2] && replay.finished && resumed.events.isEmpty && resumed.state == .running && finishedRec?.state == .succeeded, "task records, resume data and replay survive restart")
    }

    do {
        let dir = scratch.appendingPathComponent("superseded-tasks"); let earlier = scratch.appendingPathComponent("superseded-earlier")
        func onDisk(_ h: TaskHandle) -> Bool {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(h.taskID.rawValue).events.jsonl").path) || FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(h.taskID.rawValue).json").path)
        }
        let session = UUID().uuidString.lowercased(); let other = UUID().uuidString.lowercased()
        let (stale, _) = await loadRegistry(earlier)
        let staleTask = await stale.create(kind: .agent, owner: .agent, ownerKey: session)
        await stale.finish(staleTask.taskID, .failed); usleep(2000)

        let (first, _) = await loadRegistry(dir)
        let older = await first.create(kind: .agent, owner: .agent, ownerKey: session)
        await first.append(older.taskID, kind: "prompt", payload: .object(["text": .string("history")]))
        await first.finish(older.taskID, .failed)
        let otherTask = await first.create(kind: .agent, owner: .agent, ownerKey: other)
        await first.finish(otherTask.taskID, .succeeded); usleep(2000)
        let reopened = await first.create(kind: .agent, owner: .agent, ownerKey: session)
        let (olderRec, reopenedRec, otherRec) = await (first.record(older.taskID), first.record(reopened.taskID), first.record(otherTask.taskID))
        check(olderRec == nil && !onDisk(older) && reopenedRec != nil && otherRec != nil && onDisk(otherTask), "reopen drops session's older finished task")

        await first.append(reopened.taskID, kind: "prompt", payload: .object(["text": .string("history")]))
        for ext in [".json", ".events.jsonl"] {
            try FileManager.default.copyItem(at: earlier.appendingPathComponent(staleTask.taskID.rawValue + ext), to: dir.appendingPathComponent(staleTask.taskID.rawValue + ext))
        }
        await first.finish(reopened.taskID, .succeeded)
        let (next, _) = await loadRegistry(dir)
        let (staleAfter, reopenedAfter) = await (next.record(staleTask.taskID), next.record(reopened.taskID))
        check(staleAfter == nil && !onDisk(staleTask) && reopenedAfter != nil, "load drops older finished tasks of a session")
    }

    do {
        let dir = scratch.appendingPathComponent("confirm-tasks")
        let (first, _) = await loadRegistry(dir)
        let handle = await first.create(kind: .confirmLoaded, owner: .diagnostics)
        let answer = ConfirmLoadedResponse(loaded: true, evidence: [LoadEvidence(kind: "log", passed: true, detail: "confirmed: pid 55.")])
        await first.append(handle.taskID, kind: "stage", payload: .object(["stage": .string("listening")]))
        try await first.append(handle.taskID, kind: TaskEvent.stateKind, payload: .object(["state": .string("succeeded"), ConfirmLoadedResponse.stateMember: JSONValue(encoding: answer)]))
        let active = await first.activeByKind
        check(handle.attachOperation == .confirmLoadedAttach && active["confirmLoaded"] == nil, "confirmLoaded attachOp & inactive when done")

        let (second, unfinished) = await loadRegistry(dir)
        let batch = try await second.attach(handle.taskID, as: .confirmLoadedAttach, afterSeq: .start, waitMilliseconds: 0)
        let parsed = try batch.events.last.map { try ConfirmLoadedResponse.from(finalState: $0) }
        check(unfinished.isEmpty && batch.finished && batch.state == .succeeded && parsed == answer, "load check answer survives restart")
        await expectErrorAsync("wrong attach op for load check", code: .badRequest) { _ = try await second.attach(handle.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0) }
        let running = await second.create(kind: .confirmLoaded, owner: .diagnostics)
        let (third, rem) = await loadRegistry(dir)
        for rec in rem {
            await third.interrupt(rec.id)
        }
        let after = try await third.attach(running.taskID, as: .confirmLoadedAttach, afterSeq: .start, waitMilliseconds: 0)
        check(after.state == .interrupted, "unfinished load check ends interrupted")
    }

    do {
        let (registry, _) = await loadRegistry(scratch.appendingPathComponent("event-order"))
        let build = await registry.create(kind: .build, owner: .build)
        let feed = TaskEventFeed<(kind: String, payload: JSONValue?)> { e in
            if e.kind == "exit" {
                return await registry.ownerExited(role: .build, key: nil)
            }
            if e.kind == "artifact" {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            await registry.append(build.taskID, kind: e.kind, payload: e.payload)
        }
        feed.send(("log", .object(["line": .string("linked")]))); feed.send(("artifact", .object(["artifactID": .string(build.taskID.rawValue)])))
        feed.send((TaskEvent.stateKind, .object(["state": .string(TaskState.succeeded.rawValue)]))); feed.send(("exit", nil))
        let batch = try await waitForEnd(registry, build)
        check(batch.state == .succeeded && batch.events.map(\.kind) == ["log", "artifact", "state"] && batch.events.map(\.seq.rawValue) == [1, 2, 3], "TaskEventFeed preserves arrival order before owner exit")
    }

    // MARK: Corrupt/torn event logs & lagging record recovery

    do {
        func logURL(_ d: URL, _ id: TaskID) -> URL {
            d.appendingPathComponent("\(id.rawValue).events.jsonl")
        }
        func recURL(_ d: URL, _ id: TaskID) -> URL {
            d.appendingPathComponent("\(id.rawValue).json")
        }
        func appendRaw(_ data: Data, to file: URL) throws {
            let fh = try FileHandle(forWritingTo: file); fh.seekToEndOfFile(); fh.write(data); try fh.close()
        }

        // 1. Torn partial trailing line and missing final newline.
        let tornDir = scratch.appendingPathComponent("torn-events")
        let (r1, _) = await loadRegistry(tornDir)
        let h1 = await r1.create(kind: .build, owner: .build, ownerKey: "torn")
        await logLine(r1, h1.taskID, "one"); await logLine(r1, h1.taskID, "two")
        try appendRaw(Data(#"{"seq":3,"kind":"log","pay"#.utf8), to: logURL(tornDir, h1.taskID))
        let (r2, _) = await loadRegistry(tornDir)
        await r2.append(h1.taskID, kind: "resumed", payload: .object(["resumes": .number(1)])); await logLine(r2, h1.taskID, "three")
        let (r3, _) = await loadRegistry(tornDir)
        let tornReplay = try await r3.attach(h1.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        check(tornReplay.events.map(\.kind) == ["log", "log", "resumed", "log"] && tornReplay.events.map(\.seq.rawValue) == [1, 2, 3, 4], "events appended after a torn line survive reload")

        try Data(String(contentsOf: logURL(tornDir, h1.taskID), encoding: .utf8).dropLast().utf8).write(to: logURL(tornDir, h1.taskID))
        let (r4, _) = await loadRegistry(tornDir); await logLine(r4, h1.taskID, "four")
        let (r5, _) = await loadRegistry(tornDir)
        let keptNoNL = try await r5.attach(h1.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        check(keptNoNL.events.map(\.seq.rawValue) == [1, 2, 3, 4, 5], "valid last line missing newline is kept")

        // 2. Final state in log ahead of record JSON.
        let aheadDir = scratch.appendingPathComponent("state-ahead")
        let (a1, _) = await loadRegistry(aheadDir)
        let ah = await a1.create(kind: .build, owner: .build, ownerKey: "ahead")
        await a1.setResume(ah.taskID, .object(["operation": .string("buildStart"), "resumes": .number(0)]))
        await logLine(a1, ah.taskID, "linked")
        var finalLine = try JSONCoding.encode(TaskEvent(seq: EventSeq(2), kind: TaskEvent.stateKind, payload: .object(["state": .string("succeeded"), "artifactID": .string(ah.taskID.rawValue)])))
        finalLine.append(0x0A); try appendRaw(finalLine, to: logURL(aheadDir, ah.taskID))
        let (a2, aheadUnfinished) = await loadRegistry(aheadDir)
        let aheadRec = await a2.record(ah.taskID)
        let aheadReplay = try await a2.attach(ah.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        let aheadDisk = try JSONCoding.decoder().decode(TaskRegistry.Record.self, from: Data(contentsOf: recURL(aheadDir, ah.taskID)))
        check(aheadUnfinished.isEmpty && aheadRec?.state == .succeeded && aheadDisk.state == .succeeded && aheadReplay.finished && aheadReplay.events.last?.payload?["artifactID"]?.stringValue == ah.taskID.rawValue, "final state in log outranks lagging record and writes back")

        // 3. Corrupt middle line & corrupt trailing line with newline.
        let midDir = scratch.appendingPathComponent("bad-middle")
        let (m1, _) = await loadRegistry(midDir)
        let mh = await m1.create(kind: .build, owner: .build, ownerKey: "mid")
        for line in ["one", "two", "three"] {
            await logLine(m1, mh.taskID, line)
        }
        await m1.finish(mh.taskID, .succeeded)
        var midLines = try String(contentsOf: logURL(midDir, mh.taskID), encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        midLines[2] = #"{"seq":3,"kind":"log","time":"bad"}"#
        let midRewritten = midLines.joined(separator: "\n")
        try Data(midRewritten.utf8).write(to: logURL(midDir, mh.taskID))
        let (m2, midUnfinished) = await loadRegistry(midDir)
        let midReplay = try await m2.attach(mh.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        try check(midUnfinished.isEmpty && midReplay.finished && midReplay.state == .succeeded && midReplay.events.map(\.seq.rawValue) == [1, 2, 3, 4] && midReplay.events[2].kind == TaskRegistry.unreadableKind && String(contentsOf: logURL(midDir, mh.taskID), encoding: .utf8) == midRewritten, "bad middle line yields unreadableKind and preserves raw log")

        let mhOpen = await m2.create(kind: .build, owner: .build, ownerKey: "mid-open")
        await logLine(m2, mhOpen.taskID, "one")
        try appendRaw(Data(#"{"seq":2,"kind":"log","time":"bad"}"#.utf8 + [0x0A]), to: logURL(midDir, mhOpen.taskID))
        let (m3, _) = await loadRegistry(midDir); await logLine(m3, mhOpen.taskID, "two")
        let (m4, _) = await loadRegistry(midDir)
        let openReplay = try await m4.attach(mhOpen.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        try check(openReplay.events.map(\.seq.rawValue) == [1, 2] && openReplay.events.last?.payload?["line"]?.stringValue == "two" && String(contentsOf: logURL(midDir, mhOpen.taskID), encoding: .utf8).contains(#""time":"bad""#), "bad trailing line with newline preserved and subsequent append succeeds")

        // 4. Finished record with unreadable final state lines stays finished & synthesizes closing state.
        let ufDir = scratch.appendingPathComponent("unreadable-final")
        let (u1, _) = await loadRegistry(ufDir)
        let uhBuild = await u1.create(kind: .build, owner: .build, ownerKey: "uf-b")
        await u1.setResume(uhBuild.taskID, .object(["operation": .string("buildStart"), "resumes": .number(0)]))
        await u1.append(uhBuild.taskID, kind: TaskEvent.stateKind, payload: .object(["state": .string("running")]))
        await logLine(u1, uhBuild.taskID, "linked"); await u1.finish(uhBuild.taskID, .succeeded)
        var bLines = try String(contentsOf: logURL(ufDir, uhBuild.taskID), encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        bLines[2] = #"{"seq":3,"kind":"state","time":"bad"}"#
        try Data(bLines.joined(separator: "\n").utf8).write(to: logURL(ufDir, uhBuild.taskID))

        let uhLoad = await u1.create(kind: .confirmLoaded, owner: .diagnostics, ownerKey: "uf-c")
        await u1.append(uhLoad.taskID, kind: "stage", payload: .object(["stage": .string("listening")]))
        await u1.append(uhLoad.taskID, kind: "stage", payload: .object(["stage": .string("trigger")]))
        await u1.append(uhLoad.taskID, kind: TaskEvent.stateKind, payload: .object(["state": .string("succeeded"), "result": .object(["loaded": .bool(true)])]))
        var cLines = try String(contentsOf: logURL(ufDir, uhLoad.taskID), encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        cLines[1] = #"{"seq":2,"kind":"stage","time":"bad"}"#; cLines[2] = #"{"seq":3,"kind":"state","time":"bad"}"#
        try Data(cLines.joined(separator: "\n").utf8).write(to: logURL(ufDir, uhLoad.taskID))

        let (u2, ufUnfinished) = await loadRegistry(ufDir)
        let ufBuildRec = await u2.record(uhBuild.taskID)
        let ufReplay = try await u2.attach(uhLoad.taskID, as: .confirmLoadedAttach, afterSeq: .start, waitMilliseconds: 0)
        let ufDisk = try JSONCoding.decoder().decode(TaskRegistry.Record.self, from: Data(contentsOf: recURL(ufDir, uhLoad.taskID)))
        check(ufUnfinished.isEmpty && ufBuildRec?.state == .succeeded && ufReplay.finished && ufReplay.events.map(\.seq.rawValue) == [1, 2, 3, 4] && ufReplay.events[1].kind == TaskRegistry.unreadableKind && ufReplay.events[2].kind == TaskRegistry.unreadableKind && ufReplay.events.last?.kind == TaskEvent.stateKind && ufDisk.lastSeq == EventSeq(4), "finished record with unreadable tail synthesizes closing state")
        if let final = ufReplay.events.last {
            expectError("load check with synthesized closing state fails decode", code: .internal) { _ = try ConfirmLoadedResponse.from(finalState: final) }
        }
        let (u3, _) = await loadRegistry(ufDir)
        let ufReread = try await u3.attach(uhLoad.taskID, as: .confirmLoadedAttach, afterSeq: .start, waitMilliseconds: 0)
        check(ufReread.events.map(\.seq.rawValue) == [1, 2, 3, 4] && ufReread.events.last?.kind == TaskEvent.stateKind, "synthesized closing state persists")

        // 5. Log timestamp reconciliation.
        let lagDir = scratch.appendingPathComponent("record-lags")
        try FileManager.default.createDirectory(at: lagDir, withIntermediateDirectories: true)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func writeLagRecord(updatedAt: Date, eventTimes: [Date]) throws -> TaskID {
            let id = TaskID.make()
            try JSONCoding.encode(TaskRegistry.Record(id: id, kind: .build, state: .running, createdAt: base, updatedAt: updatedAt, lastSeq: .start, owner: .build, ownerKey: "lags", cancelRequested: false, resume: nil)).write(to: recURL(lagDir, id))
            var log = Data()
            for (i, t) in eventTimes.enumerated() {
                log += try JSONCoding.encode(TaskEvent(seq: EventSeq(UInt64(i + 1)), kind: "log", time: t)); log.append(0x0A)
            }
            try log.write(to: logURL(lagDir, id))
            return id
        }
        let behind = try writeLagRecord(updatedAt: base, eventTimes: [base.addingTimeInterval(60), base.addingTimeInterval(120)])
        let ahead = try writeLagRecord(updatedAt: base.addingTimeInterval(600), eventTimes: [base.addingTimeInterval(60)])
        let (lr, _) = await loadRegistry(lagDir)
        let (caughtUp, keptAhead, nextEvt) = await (lr.record(behind), lr.record(ahead), lr.append(behind, kind: "log", payload: .object(["line": .string("after")])))
        check(caughtUp?.updatedAt == base.addingTimeInterval(120) && caughtUp?.lastSeq == EventSeq(2) && keptAhead?.updatedAt == base.addingTimeInterval(600) && nextEvt?.seq == EventSeq(3), "lagging record reconciles timestamp/seq without moving backwards")

        // 6. Terminal tasks load event logs lazily on attach/lastEvent; unfinished tasks still load eagerly.
        let lazyDir = scratch.appendingPathComponent("lazy-events")
        let (l1, _) = await loadRegistry(lazyDir)
        let lazyDone = await l1.create(kind: .build, owner: .build, ownerKey: "lazy-done")
        await logLine(l1, lazyDone.taskID, "built")
        await l1.finish(lazyDone.taskID, .succeeded)
        var lazyLines = try String(contentsOf: logURL(lazyDir, lazyDone.taskID), encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        lazyLines[1] = #"{"seq":2,"kind":"state","time":"bad"}"#
        let lazyCorruptLog = lazyLines.joined(separator: "\n")
        try Data(lazyCorruptLog.utf8).write(to: logURL(lazyDir, lazyDone.taskID))

        let lazyTitled = await l1.create(kind: .agent, owner: .agent, ownerKey: UUID().uuidString.lowercased())
        await l1.append(lazyTitled.taskID, kind: "title", payload: .object(["text": .string("Lazy Title")]))
        await l1.finish(lazyTitled.taskID, .succeeded)

        let eagerOpen = await l1.create(kind: .build, owner: .build, ownerKey: "eager-open")
        await logLine(l1, eagerOpen.taskID, "running")
        try appendRaw(Data(#"{"seq":2,"kind":"log","pay"#.utf8), to: logURL(lazyDir, eagerOpen.taskID))

        let (l2, lazyUnfinished) = await loadRegistry(lazyDir)
        let eagerDiskLog = try String(contentsOf: logURL(lazyDir, eagerOpen.taskID), encoding: .utf8)
        let lazyDiskLogBefore = try String(contentsOf: logURL(lazyDir, lazyDone.taskID), encoding: .utf8)
        let lazyDiskRecBefore = try JSONCoding.decoder().decode(TaskRegistry.Record.self, from: Data(contentsOf: recURL(lazyDir, lazyDone.taskID)))
        let eagerRec = await l2.record(eagerOpen.taskID)
        check(
            lazyUnfinished.map(\.id) == [eagerOpen.taskID]
                && eagerRec?.lastSeq == EventSeq(1)
                && !eagerDiskLog.contains(#""seq":2"#)
                && lazyDiskLogBefore == lazyCorruptLog
                && lazyDiskRecBefore.lastSeq == EventSeq(2),
            "load eagerly reads unfinished tasks and leaves terminal event logs unread until accessed",
        )

        let lazyBatch = try await l2.attach(lazyDone.taskID, as: .buildAttach, afterSeq: .start, waitMilliseconds: 0)
        let lazyDiskRecAfter = try JSONCoding.decoder().decode(TaskRegistry.Record.self, from: Data(contentsOf: recURL(lazyDir, lazyDone.taskID)))
        let lazyRecAfter = await l2.record(lazyDone.taskID)
        let lazyTitle = await l2.lastEvent(lazyTitled.taskID, kind: "title")?.payload?["text"]?.stringValue
        check(
            lazyBatch.finished
                && lazyBatch.state == .succeeded
                && lazyBatch.lastSeq == EventSeq(3)
                && lazyBatch.events.map(\.seq.rawValue) == [1, 2, 3]
                && lazyBatch.events[1].kind == TaskRegistry.unreadableKind
                && lazyBatch.events[2].kind == TaskEvent.stateKind
                && lazyRecAfter?.lastSeq == EventSeq(3)
                && lazyDiskRecAfter.lastSeq == EventSeq(3)
                && lazyTitle == "Lazy Title",
            "attaching or querying lastEvent on a terminal task lazily loads and reconciles missing closing state",
        )
    }

    // MARK: TaskResume across restarts & crash loop cap

    do {
        let dir = scratch.appendingPathComponent("resume-tasks")
        let fake = try FakeTaskWorker()
        let build = try WireRequest(BuildStartRequest(projectID: "p1", configuration: .debug))

        var (host, _) = await loadRegistry(dir)
        let started = await host.create(kind: .build, owner: .build)
        await host.setResume(started.taskID, TaskResume.plan(build, descriptorCount: 0, caller: .app))
        await host.append(started.taskID, kind: "stage", payload: .object(["stage": .string("compile")]))

        let cancelled = await host.create(kind: .build, owner: .build)
        await host.setResume(cancelled.taskID, TaskResume.plan(build, descriptorCount: 0, caller: .app))
        _ = try await host.requestCancel(cancelled.taskID)

        let nonResumableSpecs: [(TaskKind, WorkerRole, WireRequest, Int, Caller, String?, Bool)] = try [
            (.environment, .environment, WireRequest(SDKImportRequest(source: .file(DescriptorSlot(index: 0)))), 1, .app, nil, false),
            (.environment, .environment, WireRequest(GitCloneRequest(url: "https://me:s3cret@example.com/r.git", branch: "main", projectName: "R")), 0, .app, "credentials", true),
            (.environment, .environment, WireRequest(SDKImportRequest(source: .url("https://example.com/sdk.tar.xz?token=s3cret"))), 0, .app, "credentials", true),
            (.environment, .environment, WireRequest(GitCloneRequest(url: "https://example.com/r.git#s3cret", branch: "main", projectName: "F")), 0, .app, "credentials", true),
            (.environment, .environment, WireRequest(ToolchainRemoveRequest(id: "t1")), 0, .app, nil, false),
            (.build, .build, build, 0, .worker(.agent, instance: "s1"), "agent session", false),
            (.environment, .environment, WireRequest(TransferImportRequest(source: .inbox(path: "Hello.apeproj"))), 0, .app, nil, false),
        ]
        var nonResumable: [(TaskHandle, String?)] = []
        for (kind, owner, wire, desc, caller, needle, redact) in nonResumableSpecs {
            let h = await host.create(kind: kind, owner: owner)
            await host.setResume(h.taskID, TaskResume.plan(wire, descriptorCount: desc, caller: caller))
            if redact {
                let stored = (try? String(contentsOf: dir.appendingPathComponent("\(h.taskID.rawValue).json"), encoding: .utf8)) ?? ""
                check(!stored.contains("s3cret") && stored.contains("credentials"), "URL secret never written to resume record")
            }
            nonResumable.append((h, needle))
        }

        let unfinished: [TaskRegistry.Record]
        (host, unfinished) = await loadRegistry(dir)
        let gate = Gate(); fake.lock.withLock { fake.holdEnds = gate }
        let resumer = fake.resumer(host, refuse: true)
        var allHandled = true
        for rec in unfinished {
            if await !resumer.resume(rec) {
                allHandled = false
            }
        }
        let working = await host.activeByKind
        gate.open()
        let finished = try await waitForEnd(host, started)
        let sent = fake.lock.withLock { fake.seen }
        let plan = try await host.record(started.taskID)?.resume?.decode(TaskResume.Plan.self)
        check(unfinished.count == 9 && allHandled && working["build"] == 1 && finished.state == .succeeded && finished.events.map(\.kind) == ["stage", "resumed", "log", "state"] && finished.events.map(\.seq.rawValue) == [1, 2, 3, 4] && finished.events[2].payload?["line"]?.stringValue == "again" && sent.count == 1 && sent.first?.taskID == started.taskID && sent.first?.resumed == true && sent.first?.operation == .buildStart && plan?.resumes == 1, "resumed build counts active, replays cleanly and runs once")

        let cancelledEnd = try await waitForEnd(host, cancelled)
        check(cancelledEnd.state == .cancelled, "pre-restart cancel stays cancelled")
        for (h, needle) in nonResumable {
            let end = try await waitForEnd(host, h)
            let msg = end.events.last?.payload?["message"]?.stringValue ?? ""
            check(end.state == .interrupted && !msg.isEmpty && (needle == nil || msg.contains(needle!)), "non-resumable task ends interrupted (\(msg))")
        }

        fake.lock.withLock { fake.hang = true; fake.holdEnds = nil; fake.seen = [] }
        (host, _) = await loadRegistry(dir)
        let looping = await host.create(kind: .environment, owner: .environment)
        try await host.setResume(looping.taskID, TaskResume.plan(WireRequest(SDKImportRequest(source: .inbox(path: "x.sdk"))), descriptorCount: 0, caller: .app))
        for _ in 1 ... TaskResume.maximumResumes + 1 {
            let recs: [TaskRegistry.Record]
            (host, recs) = await loadRegistry(dir)
            check(recs.map(\.id) == [looping.taskID], "crash loop hands import back")
            _ = await fake.resumer(host).resume(recs[0])
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let loopEnd = try await host.attach(looping.taskID, as: .environmentAttach, afterSeq: .start, waitMilliseconds: 0)
        let activeLeft = await host.activeCount
        check(loopEnd.state == .interrupted && fake.lock.withLock { fake.seen.count } == TaskResume.maximumResumes && loopEnd.events.map(\.kind) == ["resumed", "resumed", "state"] && activeLeft == 0, "crash loop stops after \(TaskResume.maximumResumes) resumes")

        let artifacts = ArtifactRegistry(file: scratch.appendingPathComponent("resume-artifacts.json"))
        let buildID = TaskID.make()
        await artifacts.record(event: .object(["artifactID": .string(buildID.rawValue), "path": .string("/x.deb"), "digest": .string(String(repeating: "a", count: 64))]), buildID: buildID)
        await artifacts.forget(buildID: buildID)
        let forgotten = await artifacts.artifact(buildID.rawValue)
        check(forgotten == nil, "resumed build's earlier artifact is forgotten")
    }
}

func callerPolicyAndFilesChecks() async throws {
    // MARK: CallerPolicy & AgentUIActionRules

    do {
        let agent = Caller.worker(.agent, instance: "s"); let env = Caller.worker(.environment, instance: nil); let diag = Caller.worker(.diagnostics, instance: nil)
        let agentAllowed: [AppOperation] = [.archiveExtract, .buildStart, .approvalDigestState, .installationList, .toolHostCall, .confirmLoaded, .confirmLoadedAttach, .confirmLoadedCancel, .agentRunCode, .agentAccountList, .projectRename, .projectDelete, .feedbackSend, .feedbackRead, .feedbackEdit, .gitRepositoryCreate, .gitIssueCreate, .gitSquash, .gitResetToRemote, .gitResetPreview, .gitRemoteSet, .distributionPublish, .distributionRelease]
        let agentDenied: [AppOperation] = [.protectedEditOpen, .protectedEditCommit, .ptyOpen, .ptyAttach, .agentApprove, .agentSteer, .agentCompact, .toolchainRemove, .sdkRemove, .environmentCancel, .agentAPIConfiguration, .agentModelList, .agentModelActivate, .agentSignIn, .agentSignInRespond, .agentSignInCancel, .agentSignOut, .agentCredentialImport, .transferExport, .transferInspect, .transferImport, .devicePasscodeState, .devicePasscodeSave, .devicePasscodeRemove, .distributionRepositoryList, .distributionRepositoryCreate, .distributionRepositoryLink, .distributionRepositoryUnlink, .gitBranchList, .gitBranchSwitch]
        check(CallerPolicy.allows(.app, .protectedEditCommit) && AppOperation.projectDelete.domain == .project, "app edit & projectDelete domain")
        check(agentAllowed.allSatisfy { CallerPolicy.allows(agent, $0) } && agentDenied.allSatisfy { !CallerPolicy.allows(agent, $0) }, "agent allowed/denied operation matrix")
        let envDomainOps: Set<AppOperation> = CallerPolicy.agentOperations.filter { $0.domain == .toolchain || $0.domain == .sdk || $0.domain == .environment }
        check(envDomainOps == [.toolchainStatus, .toolchainCatalog, .toolchainSetup, .toolchainSelfTest, .sdkList, .sdkImport, .environmentAttach], "agent environment domain ops exact")
        check([AppOperation.agentOpen, .agentPrompt, .agentList, .agentAttach, .agentAbort, .agentClose].allSatisfy { CallerPolicy.allows(agent, $0) && !CallerPolicy.allows(env, $0) }, "agent conversation ops")
        check([AppOperation.feedbackStarState, .feedbackStar].allSatisfy { s in CallerPolicy.allows(.app, s) && WorkerRole.allCases.allSatisfy { !CallerPolicy.allows(.worker($0, instance: "s"), s) } }, "star is app-only")
        check(CallerPolicy.allows(env, .installPackage) && CallerPolicy.allows(env, .removePackage) && [AppOperation.protectedEditCommit, .ptyOpen, .agentRunCode, .installationList, .confirmLoadedCancel, .projectDelete, .gitResetToRemote, .distributionPublish, .distributionRelease].allSatisfy { !CallerPolicy.allows(env, $0) }, "environment worker boundaries")
        check(AppOperation.allCases.allSatisfy { CallerPolicy.allows(diag, $0) == ($0 == .crashOpen || $0 == .respring) && !CallerPolicy.allows(.worker(.build, instance: nil), $0) && !CallerPolicy.allows(.worker(.logReader, instance: nil), $0) }, "diagnostics/build/logReader boundaries")

        let tap = UIAction.tap(x: 200, y: 4)
        for sent: [String]? in [nil, [], ["com.apple.springboard"]] {
            let scoped = try AgentUIActionRules.scoped(WireRequest(UIActionRequest(targetID: "wiki.qaq.apelin", action: tap, refusedBundleIDs: sent)), caller: agent).decode(UIActionRequest.self)
            check(scoped.refusedBundleIDs == ["wiki.qaq.apelin"] && scoped.targetID == "wiki.qaq.apelin" && scoped.action == tap, "agent UI action forces refusedBundleIDs")
        }
        let appWire = try AgentUIActionRules.scoped(WireRequest(UIActionRequest(action: tap)), caller: .app)
        try check(appWire.decode(UIActionRequest.self).refusedBundleIDs == nil && !String(decoding: appWire.payload, as: UTF8.self).contains("refusedBundleIDs"), "app UI action untouched")
        expectError("malformed agent UI action", code: .badRequest) { _ = try AgentUIActionRules.scoped(WireRequest(operation: .uiAction, payload: Data("{}".utf8)), caller: agent) }
    }

    // MARK: ProtectedEditPolicy, ProtectedEditor, BackupStore & FileScopes

    do {
        let root = scratchPath + "/root"; let home = root + "/var/mobile"
        try FileManager.default.createDirectory(atPath: home + "/Documents/wiki.qaq.apelin", withIntermediateDirectories: true)
        write(root + "/etc/hosts", "127.0.0.1 localhost\n"); write(root + "/etc/run.sh", "#!/bin/sh\n", mode: 0o755)
        FileManager.default.createFile(atPath: root + "/etc/macho", contents: Data([0xCF, 0xFA, 0xED, 0xFE, 1, 2, 3, 4]))
        write(root + "/etc/linked", "a\n"); link(root + "/etc/linked", root + "/etc/linked2"); symlink(root + "/etc/hosts", root + "/etc/hosts-link")
        write(root + "/var/lib/dpkg/status", "Package: x\n"); write(root + "/Library/LaunchDaemons/com.example.plist", "<plist/>\n"); write(scratchPath + "/outside", "x\n")

        let hosts = try ProtectedEditPolicy.evaluate(root + "/etc/hosts", installRoot: root)
        try check(!hosts.needsConfirmation && hosts.version.sha256 != nil && ProtectedEditPolicy.evaluate(root + "/Library/LaunchDaemons/com.example.plist", installRoot: root).needsConfirmation, "regular file editable and LaunchDaemons plist needs confirmation")
        for (label, path) in [("symlink", root + "/etc/hosts-link"), ("executable", root + "/etc/run.sh"), ("Mach-O", root + "/etc/macho"), ("hard-linked", root + "/etc/linked"), ("dpkg db", root + "/var/lib/dpkg/status"), ("outside root", scratchPath + "/outside"), (".. escape", root + "/etc/../../outside"), ("folder", root + "/etc")] {
            expectError(label, code: .denied) { _ = try ProtectedEditPolicy.evaluate(path, installRoot: root) }
        }

        let editor = ProtectedEditor(installRoot: root, backups: BackupStore(home: home))
        chmod(root + "/etc/hosts", 0o640)
        let (opened, fd) = try await editor.open(ProtectedEditOpenRequest(path: root + "/etc/hosts"))
        var firstBytes = [UInt8](repeating: 0, count: 9)
        let commit = ProtectedEditCommitRequest(grantID: opened.grantID, contents: nil, contentsBase64: Data("10.0.0.1 router\n".utf8).base64EncodedString(), expectedVersion: opened.version)
        let saved = try await editor.commit(commit, descriptors: [])
        var after = stat(); stat(root + "/etc/hosts", &after)
        check(pread(fd.rawValue, &firstBytes, 9, 0) == 9 && String(decoding: firstBytes, as: UTF8.self) == "127.0.0.1" && FileManager.default.contents(atPath: root + "/etc/hosts") == Data("10.0.0.1 router\n".utf8) && after.st_mode & 0o7777 == 0o640 && saved.version.inode != opened.version.inode && FileManager.default.contents(atPath: home + "/Documents/wiki.qaq.apelin/backups/" + saved.backupID) == Data("127.0.0.1 localhost\n".utf8), "atomic commit replaces contents, keeps mode, new inode and writes backup")
        await expectErrorAsync("grant spent once", code: .notFound) { _ = try await editor.commit(commit, descriptors: []) }

        let (stale, _) = try await editor.open(ProtectedEditOpenRequest(path: root + "/etc/hosts"))
        usleep(10000); write(root + "/etc/hosts", "changed elsewhere\n", mode: 0o640)
        await expectErrorAsync("conflict on outside edit", code: .conflict) { _ = try await editor.commit(ProtectedEditCommitRequest(grantID: stale.grantID, contents: nil, contentsBase64: "eA==", expectedVersion: stale.version), descriptors: []) }
        check(FileManager.default.contents(atPath: root + "/etc/hosts") == Data("changed elsewhere\n".utf8), "outside change survives")

        let (plist, _) = try await editor.open(ProtectedEditOpenRequest(path: root + "/Library/LaunchDaemons/com.example.plist"))
        check(plist.needsConfirmation, "plist open flags confirmation")
        await expectErrorAsync("unconfirmed plist save", code: .denied) { _ = try await editor.commit(ProtectedEditCommitRequest(grantID: plist.grantID, contents: nil, contentsBase64: "eA==", expectedVersion: plist.version), descriptors: []) }
        let (plist2, _) = try await editor.open(ProtectedEditOpenRequest(path: root + "/Library/LaunchDaemons/com.example.plist"))
        _ = try await editor.commit(ProtectedEditCommitRequest(grantID: plist2.grantID, contents: nil, contentsBase64: "eA==", expectedVersion: plist2.version, confirmed: true), descriptors: [])
        check(FileManager.default.contents(atPath: root + "/Library/LaunchDaemons/com.example.plist") == Data("x".utf8), "confirmed plist save succeeds")

        // BackupStore: symlinked Documents, key isolation, 10-backup cap, roothide reboot stability.
        let trap = scratchPath + "/trap-home"
        try FileManager.default.createDirectory(atPath: trap, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: scratchPath + "/elsewhere/wiki.qaq.apelin", withIntermediateDirectories: true)
        symlink(scratchPath + "/elsewhere", trap + "/Documents")
        expectError("backup through linked Documents", code: .unavailable) { _ = try BackupStore(home: trap).save(path: root + "/etc/hosts") }

        let store = BackupStore(home: home)
        write(root + "/etc/a_b", "u\n"); write(root + "/etc/a/b", "n\n")
        let underscore = try store.save(path: root + "/etc/a_b")
        for _ in 0 ..< 11 {
            usleep(2000); _ = try store.save(path: root + "/etc/a/b")
        }
        let nested = store.list(for: root + "/etc/a/b")
        let otherKey = "20261022-000000-000-" + BackupStore.key(for: "/x-var/jb/etc/hosts")
        let beforeBoot = "/var/containers/Bundle/Application/.jbroot-F1E6FD3C82204430/etc/hosts"
        let afterBoot = "/var/containers/Bundle/Application/.jbroot-809D56B82B2E1CEA/etc/hosts"
        let legacyKey = "20261022-000000-000-" + BackupStore.legacyKey(for: afterBoot)
        FileManager.default.createFile(atPath: store.folder + "/" + otherKey, contents: Data())
        FileManager.default.createFile(atPath: store.folder + "/" + legacyKey, contents: Data())
        check(store.list(for: root + "/etc/a_b") == [underscore] && nested.count == 10 && !nested.contains(underscore) && BackupStore.key(for: "/x-var/jb/etc/hosts") != BackupStore.key(for: "/var/jb/etc/hosts") && !store.list(for: "/var/jb/etc/hosts").contains(otherKey) && BackupStore.key(for: beforeBoot) == BackupStore.key(for: afterBoot) && store.list(for: afterBoot).contains(legacyKey), "BackupStore isolates paths, caps at 10, survives roothide reboot and lists legacy keys")

        // FileScopes
        let scopes = FileScopes(installRoot: root, dataFolder: DataFolder(home: home))
        write(home + "/Documents/wiki.qaq.apelin/Projects/Hello/apelin-project.json", #"{"projectID": "p-1"}"#)
        write(home + "/Documents/wiki.qaq.apelin/Projects/Hello/Tweak.x", "%hook\n")
        symlink(scratchPath + "/outside", home + "/Documents/wiki.qaq.apelin/Projects/Hello/escape")
        if case let .directory(path) = try scopes.resolve("p-1", caller: .worker(.agent, instance: "s")) {
            let (file, resolved) = try FileScopes.open("Tweak.x", inside: path)
            check(resolved.hasSuffix("/Projects/Hello/Tweak.x") && file.rawValue >= 0, "project scope opens file")
            expectError("link out of scope", code: .denied) { _ = try FileScopes.open("escape", inside: path) }
            expectError(".. path", code: .badRequest) { _ = try FileScopes.open("../Hello/Tweak.x", inside: path) }
        } else {
            check(false, "project ID resolves")
        }
        expectError("grant scope for worker", code: .denied) { _ = try scopes.resolve("grant:x", caller: .worker(.agent, instance: "s")) }
    }

    // MARK: AttachmentCopies & Patience

    do {
        let copiesDir = scratchPath + "/attachments"
        let copies = AttachmentCopies(directory: URL(fileURLWithPath: copiesDir))
        let source = scratchPath + "/attachment-source"; write(source, "attachment bytes\n")
        let writable = open(source, O_RDWR); defer { close(writable) }
        let originalDigest = sha256(source)
        let copy = try copies.copy(writable, maximumBytes: 1024)
        var info = stat(); var byte: UInt8 = 0x41; var buf = [UInt8](repeating: 0, count: 32)
        _ = "changed".withCString { pwrite(writable, $0, strlen($0), 0) }
        let n = pread(copy.descriptor.rawValue, &buf, buf.count, 0)
        let dirMode = (try? FileManager.default.attributesOfItem(atPath: copiesDir)[.posixPermissions] as? NSNumber)?.intValue
        check(fstat(copy.descriptor.rawValue, &info) == 0 && info.st_nlink == 0 && fcntl(copy.descriptor.rawValue, F_GETFL) & O_ACCMODE == O_RDONLY && pwrite(copy.descriptor.rawValue, &byte, 1, 0) < 0 && copy.byteCount == 17 && copy.sha256 == "sha256:" + originalDigest && String(decoding: buf.prefix(max(0, n)), as: UTF8.self) == "attachment bytes\n" && (try? FileManager.default.contentsOfDirectory(atPath: copiesDir))?.isEmpty == true && dirMode == 0o700, "AttachmentCopies creates isolated unlinked read-only copy in 0700 dir")

        expectError("over size limit", code: .badRequest) { _ = try copies.copy(writable, maximumBytes: 4) }
        let dirFD = open(scratchPath, O_RDONLY); defer { close(dirFD) }
        expectError("directory refused", code: .badRequest) { _ = try copies.copy(dirFD, maximumBytes: 1024) }
        let writeOnly = open(source, O_WRONLY); defer { close(writeOnly) }
        expectError("write-only refused", code: .badRequest) { _ = try copies.copy(writeOnly, maximumBytes: 1024) }
        write(copiesDir + "/attachment.left", "x"); copies.sweep()
        symlink(copiesDir, scratchPath + "/attachments-link")
        check(!FileManager.default.fileExists(atPath: copiesDir + "/attachment.left"), "sweep removes leftover copy")
        expectError("symlinked copies dir", code: .unavailable) { _ = try AttachmentCopies(directory: URL(fileURLWithPath: scratchPath + "/attachments-link")).copy(writable, maximumBytes: 1024) }

        let quick = await Patience.answer(within: 5) { 7 }
        let silent = Gate(); let t0 = Date()
        let timed: Int? = await Patience.answer(within: 0.3) { await silent.wait(); return 1 }
        silent.open()
        let after = await Patience.answer(within: 5) { await silent.wait(); return 2 }
        check(quick == 7 && timed == nil && Date().timeIntervalSince(t0) < 5 && after == 2, "Patience returns timely answers, bounds hangs and resets cleanly")
    }
}

func terminalAndRunCodeChecks() async throws {
    // MARK: Credentials & real PTY

    do {
        let mine = ProcessCredentials(pid: getpid())
        check(mine?.matches(SpawnIdentity(uid: getuid(), gid: getgid())) == true && mine?.matches(.mobile) == (getuid() == 501 && getgid() == 501), "ProcessCredentials matches self")

        // Verify fork-and-exec child wiring, cwd, pgroup, extra FD, cloexec cleanup, and drop failure reporting.
        var outPipe: [Int32] = [-1, -1], extraPipe: [Int32] = [-1, -1], leakPipe: [Int32] = [-1, -1]
        check(pipe(&outPipe) == 0 && pipe(&extraPipe) == 0 && pipe(&leakPipe) == 0, "forkAndExecChild test pipes open")
        _ = "chan".withCString { Darwin.write(extraPipe[1], $0, 4) }
        close(extraPipe[1])
        let script = "printf '%s|%s|' \"$PWD\" \"$FOO\"; cat <&3; if [ -e /dev/fd/\(leakPipe[1]) ]; then printf '|leaked'; else printf '|closed'; fi"
        let childPID = try forkAndExecChild(SpawnRequest(
            path: "/bin/sh", arguments: ["/bin/sh", "-c", script], environment: ["PATH=/usr/bin:/bin", "FOO=bar"],
            workingDirectory: scratchPath, stdoutFD: outPipe[1], stderrFD: outPipe[1],
            extraFD: (extraPipe[0], 3), setProcessGroup: true, identity: nil,
        ))
        let childPgid = getpgid(childPID)
        close(outPipe[1]); close(extraPipe[0]); close(leakPipe[0]); close(leakPipe[1])
        var buf = [UInt8](repeating: 0, count: 4096)
        var captured = Data()
        while true {
            let n = buf.withUnsafeMutableBytes { read(outPipe[0], $0.baseAddress, $0.count) }
            if n > 0 { captured.append(contentsOf: buf[..<n]) } else { break }
        }
        close(outPipe[0])
        var waitStatus: Int32 = 0
        while waitpid(childPID, &waitStatus, 0) < 0, errno == EINTR {}
        let outputText = String(decoding: captured, as: UTF8.self)
        check(waitStatus == 0 && (childPgid == childPID || childPgid == -1)
            && (outputText.contains(scratchPath) || outputText.contains(scratch.path))
            && outputText.contains("|bar|chan|closed"), "forkAndExecChild wires fds, cwd, env, pgroup and closes stray descriptors: \(outputText)")

        // High extraFD.target >= 10 (collides with old hardcoded reportWrite=10) + FD collision + FD_CLOEXEC clearing.
        var highOut: [Int32] = [-1, -1], highIn: [Int32] = [-1, -1], highExtra: [Int32] = [-1, -1]
        check(pipe(&highOut) == 0 && pipe(&highIn) == 0 && pipe(&highExtra) == 0, "forkAndExecChild high-target test pipes open")
        _ = fcntl(highIn[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(highOut[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(highExtra[0], F_SETFD, FD_CLOEXEC)
        _ = "in-cloexec".withCString { Darwin.write(highIn[1], $0, 10) }
        _ = "extra-10".withCString { Darwin.write(highExtra[1], $0, 8) }
        close(highIn[1]); close(highExtra[1])
        let highTarget: Int32 = 10
        let highPID = try forkAndExecChild(SpawnRequest(
            path: "/bin/sh", arguments: ["/bin/sh", "-c", "cat; printf '|'; cat /dev/fd/\(highTarget)"],
            environment: ["PATH=/usr/bin:/bin"], stdinFD: highIn[0], stdoutFD: highOut[1], stderrFD: highOut[1],
            extraFD: (highExtra[0], highTarget), identity: nil,
        ))
        close(highOut[1]); close(highIn[0]); close(highExtra[0])
        var highCaptured = Data()
        while true {
            let n = buf.withUnsafeMutableBytes { read(highOut[0], $0.baseAddress, $0.count) }
            if n > 0 { highCaptured.append(contentsOf: buf[..<n]) } else { break }
        }
        close(highOut[0])
        var highStatus: Int32 = 0
        while waitpid(highPID, &highStatus, 0) < 0, errno == EINTR {}
        let highText = String(decoding: highCaptured, as: UTF8.self)
        check(highStatus == 0 && highText == "in-cloexec|extra-10", "forkAndExecChild handles extraFD.target >= 10 and FD_CLOEXEC clearing: \(highText)")

        // Direct source-to-target FD collision (extraTarget == stdinFD) with FD_CLOEXEC set on all sources.
        var colOut: [Int32] = [-1, -1], colIn: [Int32] = [-1, -1], colExtra: [Int32] = [-1, -1]
        check(pipe(&colOut) == 0 && pipe(&colIn) == 0 && pipe(&colExtra) == 0, "forkAndExecChild collision test pipes open")
        _ = fcntl(colIn[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(colOut[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(colExtra[0], F_SETFD, FD_CLOEXEC)
        _ = "stdin-ok".withCString { Darwin.write(colIn[1], $0, 8) }
        _ = "collide-ok".withCString { Darwin.write(colExtra[1], $0, 10) }
        close(colIn[1]); close(colExtra[1])
        let collideTarget = colIn[0]
        let colPID = try forkAndExecChild(SpawnRequest(
            path: "/bin/sh", arguments: ["/bin/sh", "-c", "cat; printf '|'; cat /dev/fd/\(collideTarget)"],
            environment: ["PATH=/usr/bin:/bin"], stdinFD: colIn[0], stdoutFD: colOut[1], stderrFD: colOut[1],
            extraFD: (colExtra[0], collideTarget), identity: nil,
        ))
        close(colOut[1]); close(colIn[0]); close(colExtra[0])
        var colCaptured = Data()
        while true {
            let n = buf.withUnsafeMutableBytes { read(colOut[0], $0.baseAddress, $0.count) }
            if n > 0 { colCaptured.append(contentsOf: buf[..<n]) } else { break }
        }
        close(colOut[0])
        var colStatus: Int32 = 0
        while waitpid(colPID, &colStatus, 0) < 0, errno == EINTR {}
        let colText = String(decoding: colCaptured, as: UTF8.self)
        check(colStatus == 0 && colText == "stdin-ok|collide-ok", "forkAndExecChild relocates colliding FD_CLOEXEC sources: \(colText)")

        var missingError: SpawnError?
        do {
            _ = try forkAndExecChild(SpawnRequest(path: "/nonexistent/apelin-tool", arguments: ["apelin-tool"], environment: []))
        } catch let error as SpawnError { missingError = error }
        if case let .system(_, code)? = missingError {
            check(code == ENOENT, "forkAndExecChild reports ENOENT for missing binary")
        } else {
            check(false, "forkAndExecChild should throw .system(ENOENT), got \(String(describing: missingError))")
        }

        if geteuid() != 0, getgid() != SpawnIdentity.mobile.gid {
            var dropError: SpawnError?
            do {
                _ = try forkAndExecChild(SpawnRequest(path: "/usr/bin/true", arguments: ["true"], environment: [], identity: .mobile))
            } catch let error as SpawnError { dropError = error }
            if case .privilegesKept? = dropError {
                check(true, "forkAndExecChild refuses unprivileged drop failure")
            } else {
                check(false, "forkAndExecChild should throw .privilegesKept when drop fails, got \(String(describing: dropError))")
            }
        }

        let launch = TerminalSession.Launch(shell: "/bin/sh", arguments: ["-i"], environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "HOME": scratchPath, "PS1": "$ "], identity: nil, workingDirectory: scratchPath, fallbackDirectory: "/", columns: 80, rows: 24)
        let queue = DispatchQueue(label: "terminal-test")
        let session = try TerminalSession.spawn(launch, queue: queue)
        let output = NSMutableData(); let ended = Gate(); var exitStatus: Int32 = -1
        session.start(onOutput: { output.append($0) }, onExit: { exitStatus = $0; ended.open() })
        let peer = try session.attachPeer(); defer { close(peer) }
        _ = "echo apelin-$((40+2)); pwd; exit 3\n".withCString { Darwin.write(peer, $0, strlen($0)) }
        let exited = await Patience.answer(within: 10) { await ended.wait(); return true } == true
        let text = queue.sync { String(decoding: output as Data, as: UTF8.self) }
        check(exited && text.contains("apelin-42") && (text.contains(scratchPath) || text.contains(scratch.path)) && (exitStatus >> 8) & 0xFF == 3, "PTY I/O, cwd and exit code work")
    }

    // MARK: TerminalHost & AgentRunCode toolchain/SDK environment

    do {
        let home = scratchPath + "/dev-home"; let data = home + "/Documents/wiki.qaq.apelin"
        let toolchain = scratchPath + "/dev-jb/usr/lib/apelin/toolchains/clt-27.0"; let bin = toolchain + "/usr/bin"
        let newSDK = data + "/SDKs/iphoneos27.0-1a2b3c4d"; let oldSDK = data + "/SDKs/iphoneos18.5-5e6f7a8b"; let projPath = data + "/Projects/Env"
        write(bin + "/clang", "#!/bin/sh\n", mode: 0o755)
        for (id, ver, path) in [("iphoneos27.0-1a2b3c4d", "27.0", newSDK), ("iphoneos18.5-5e6f7a8b", "18.5", oldSDK)] {
            write(path + "/SDKSettings.json", "{}")
            write(data + "/SDKs/.registry/\(id).json", #"{"id":"\#(id)","canonicalName":"\#(id)","version":"\#(ver)","path":"\#(path)","targets":[],"warnings":[],"digest":"1a"}"#)
        }
        write(data + "/Environment/Toolchains/registry.json", #"{"defaultID":"clt-27.0","toolchains":[{"id":"clt-27.0","version":"27.0","components":[{"kind":"c","selfCheckPassed":true}],"path":"\#(toolchain)","contentDigest":"ab","installationID":"inst-secret","origin":"082-1 https://user:tok3n@example.invalid/p"}]}"#)
        write(projPath + "/apelin-project.json", #"{"projectID":"p-env","deploymentTarget":"15.0","environment":{"toolchain":{"id":"clt-27.0"},"sdk":{"id":"iphoneos18.5-5e6f7a8b"}}}"#)

        let outside = try TerminalHost.launch(installRoot: "/", home: home, directory: home, columns: 80, rows: 24).environment
        let inProject = try TerminalHost.launch(installRoot: "/", home: home, directory: projPath, project: projPath, columns: 80, rows: 24).environment
        let pathParts = (outside["PATH"] ?? "").split(separator: ":").map(String.init)
        check(outside.filter { $0.key.hasPrefix("GIT_CONFIG_") } == ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "safe.bareRepository", "GIT_CONFIG_VALUE_0": "explicit"] && pathParts.first == bin && pathParts.dropFirst().first == "/usr/local/bin" && pathParts.contains("/usr/bin") && outside["SDKROOT"] == newSDK && outside["IPHONEOS_DEPLOYMENT_TARGET"] == "16.0" && outside["APELIN_TOOLCHAIN_BIN"] == bin && outside.values.allSatisfy { !$0.contains("tok3n") && !$0.contains("inst-secret") } && inProject["SDKROOT"] == oldSDK && inProject["IPHONEOS_DEPLOYMENT_TARGET"] == "15.0", "TerminalHost resolves default & project toolchain/SDK env without secret leaks")

        let project = ResolvedProject(id: "p-env", name: "Env", path: projPath)
        let entries = AgentRunCode.environment(preset: nil, project: project, installRoot: "/var/jb", home: home)
        let vars = Dictionary(entries.map { e -> (String, String) in let p = e.split(separator: "=", maxSplits: 1).map(String.init); return (p[0], p.count > 1 ? p[1] : "") }) { f, _ in f }
        let tempEnv = AgentRunCode.environment(preset: nil, project: ResolvedProject(id: "temporary:\(UUID().uuidString)", name: "t", path: projPath), installRoot: "/", home: home)
        let presetEnv = AgentRunCode.environment(preset: .init(argv: ["/bin/ls"], environment: ["GIT_PAGER=cat"]), project: project, installRoot: "/var/jb", home: home)
        check(entries.count == vars.count && vars["PATH"] == "\(bin):/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/local/bin:/usr/bin:/bin" && vars["SDKROOT"] == oldSDK && vars["IPHONEOS_DEPLOYMENT_TARGET"] == "15.0" && vars["HOME"] == home && vars["APELIN_PROJECT_ROOT"] == projPath && vars["TMPDIR"] == "/var/jb/var/tmp" && entries.allSatisfy { !$0.contains("tok3n") && !$0.contains("inst-secret") }, "shell_run project env exact without secret leaks")
        check(tempEnv.contains("SDKROOT=\(newSDK)") && tempEnv.contains("IPHONEOS_DEPLOYMENT_TARGET=16.0") && presetEnv.first == "GIT_PAGER=cat" && presetEnv.contains("PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/local/bin:/usr/bin:/bin") && !presetEnv.contains { $0.hasPrefix("SDKROOT=") || $0.hasPrefix("APELIN_TOOLCHAIN_BIN=") || $0.contains(bin) }, "temporary chat uses defaults; preset uses bare search path")
    }

    // MARK: shell_run argv lookup & execution

    do {
        let home = scratchPath + "/lookup-home"; let tc = scratchPath + "/lookup-jb/toolchains/clt-27.0"; let bin = tc + "/usr/bin"
        let projDir = home + "/Documents/wiki.qaq.apelin/Projects/Lookup"
        write(bin + "/apelin-cc", "#!/bin/sh\necho compiled\n", mode: 0o755); write(bin + "/git", "#!/bin/sh\necho tc-git\n", mode: 0o755)
        symlink("/bin/bash", bin + "/apelin-c++"); write(projDir + "/build.sh", "#!/bin/sh\necho built\n", mode: 0o755); write(projDir + "/notes.txt", "plain\n")
        write(home + "/Documents/wiki.qaq.apelin/Environment/Toolchains/registry.json", #"{"defaultID":"clt-27.0","toolchains":[{"id":"clt-27.0","version":"27.0","components":[{"kind":"c","selfCheckPassed":true}],"path":"\#(tc)","contentDigest":"ab"}]}"#)

        let project = ResolvedProject(id: "p-lookup", name: "Lookup", path: projDir)
        let ordinary = AgentRunCode.Identity.mobile(preset: nil)
        let env = AgentRunCode.environment(preset: nil, project: project, installRoot: "/", home: home)
        func invoke(_ argv: [String], as id: AgentRunCode.Identity = ordinary) throws -> (executable: String, argv: [String]) {
            try AgentRunCode.invocation(.argv(argv), as: id, environment: env, installRoot: "/", directory: projDir)
        }
        func refuse(_ argv: [String], as id: AgentRunCode.Identity = ordinary) -> ApelinError? {
            do { _ = try invoke(argv, as: id); return nil } catch { return error as? ApelinError }
        }

        let bootstrapGit = AgentRunCode.findExecutable("git", in: DevelopmentEnvironment.searchPath(installRoot: "/"))
        let cc = try? invoke(["apelin-cc", "-c", "main.c"]); let tcGit = try? invoke(["git", "status"]); let linked = try? invoke(["apelin-c++", "-c", "echo $0"])
        let presetGit = try? invoke(["git", "status"], as: .mobile(preset: .init(argv: ["git", "status"], environment: [])))
        let rootGit = try? invoke(["git", "status"], as: .root); let rootCC = refuse(["apelin-cc"], as: .root); let missing = refuse(["apelin-no-such-tool"])
        let shell = try? AgentRunCode.invocation(.script(interpreter: "sh", source: "true"), as: ordinary, environment: env, installRoot: "/", directory: projDir)
        check(cc?.executable == bin + "/apelin-cc" && cc?.argv == ["apelin-cc", "-c", "main.c"] && tcGit?.executable == bin + "/git" && linked?.executable == "/bin/bash" && linked?.argv.first == "apelin-c++", "ordinary argv resolves toolchain tools & preserves symlink argv[0]")
        check(presetGit?.executable == bootstrapGit && rootGit?.executable == bootstrapGit && rootCC?.code == .notFound && rootCC?.message.contains("as root") == true && missing?.code == .notFound && missing?.message.contains("PATH") == true && missing?.message.contains("bash -c") == true, "preset/root resolve bootstrap only; missing names PATH and bash -c")
        check((try? invoke(["./build.sh", "--fast"]))?.executable == projDir + "/build.sh" && (try? invoke([bin + "/apelin-cc"]))?.executable == bin + "/apelin-cc" && refuse(["./notes.txt"])?.code == .notFound && refuse(["./missing.sh"])?.code == .notFound && refuse([""])?.code == .badRequest && shell.map { $0.argv == [$0.executable, "-c", "true"] } == true, "relative, absolute, invalid paths and script interpreter invocation")

        func runAsRoot(_ argv: [String], _ s: String) async -> AgentRunCodeResponse? {
            try? await AgentRunCode.run(AgentRunCodeRequest(sessionID: s, spec: .argv(argv), timeoutSeconds: 10, approval: .relaxed, asRoot: true), as: .root, project: project, installRoot: "/", home: home, stopsSeen: AgentRunCode.stopCount(session: s))
        }
        let (echoed, built, named) = await (runAsRoot(["/bin/echo", "ok"], "l-abs"), runAsRoot(["./build.sh"], "l-rel"), runAsRoot([bin + "/apelin-c++", "-c", "echo $0"], "l-name"))
        check(echoed?.exitCode == 0 && echoed?.stdout == "ok\n" && built?.stdout == "built\n" && named?.stdout == bin + "/apelin-c++\n", "absolute, relative and symlinked argv[0] execute")
    }

    // MARK: shell_run presets

    do {
        let project = scratchPath + "/preset-project"
        write(project + "/Sources/main.m", "int main(void) { return 0; }\n"); write(project + "/Info.plist", "<plist version=\"1.0\"><dict/></plist>\n")
        write(scratchPath + "/preset-outside.txt", "outside\n"); symlink("/etc/hosts", project + "/hosts-link")
        run("/usr/bin/git", ["init", "-q", "."], in: project)

        let env = await SessionHostTestEnv.make("presets", projectPath: project)
        let entry = await env.session("agent-presets")
        func preset(_ argv: [String], in dir: String = ".") async -> Bool {
            await (try? AgentApprovals.authorize(AgentRunCodeRequest(sessionID: entry.sessionID, spec: .argv(argv), workingDirectory: dir, approval: .preset(argv[0])), entry: entry, registry: env.registry, ledger: env.ledger, installRoot: "/")) != nil
        }

        for (argv, dir) in [
            (["ls", "-la"], "."), (["cat", "Sources/main.m"], "."), (["head", "-n", "5", "Sources/main.m"], "."),
            (["cat", "../Info.plist"], "Sources"), (["wc", "-l", "--", "Sources/main.m"], "."), (["plutil", "-p", "Info.plist"], "."),
            (["git", "status"], "."), (["git", "diff", "--stat"], "."), (["git", "log", "--oneline", "-n", "5"], "."),
        ] {
            let ok = await preset(argv, in: dir); check(ok, "preset allows \(argv.joined(separator: " "))")
        }
        for (argv, dir) in [
            (["cat", "/etc/passwd"], "."), (["cat", "../preset-outside.txt"], "."), (["cat", "../../preset-outside.txt"], "Sources"), (["cat", "hosts-link"], "."),
            (["head", "--", "/etc/hosts"], "."), (["stat", "-f", "%z", "/etc/hosts"], "."), (["file", "-C", "-m", "magic"], "."), (["plutil", "-p", "Info.plist", "-o", "copy.plist"], "."),
            (["git", "diff", "--output=/tmp/apelin-preset-escape"], "."), (["git", "diff", "-o", "diff.txt"], "."), (["git", "diff", "--ext-diff"], "."), (["git", "log", "-p", "--textconv"], "."),
            (["git", "status", "-c", "core.fsmonitor=x"], "."), (["git", "diff", "--no-index", "/etc/hosts", "Info.plist"], "."), (["git", "log", "--git-dir=/var"], "."),
            (["git", "status", "--work-tree", "/"], "."), (["git", "diff", "-C", "/"], "."), (["git", "log", "--exec-path=/tmp"], "."),
            (["file", "-bf", "Info.plist"], "."), (["file", "--files=Info.plist"], "."), (["file", "--comp", "-m", "magic"], "."), (["wc", "--files0-from=Info.plist"], "."), (["wc", "--files0=Info.plist"], "."), (["cat", "--files-from=Info.plist"], "."),
            (["git", "status", "--ignore-sub=none"], "."), (["git", "diff", "--submodule=diff"], "."), (["git", "log", "--recurse-submodules"], "."),
            (["file", "-m/etc/passwd", "Info.plist"], "."), (["file", "-z", "Info.plist"], "."), (["ls", "-lL", "hosts-link"], "."), (["ls", "-R"], "."),
            (["git", "diff", "-O/etc/passwd"], "."), (["git", "log", "--show-signature"], "."), (["git", "log", "--format=%G?"], "."),
        ] {
            let ok = await preset(argv, in: dir); check(!ok, "preset refuses \(argv.joined(separator: " "))")
        }

        let gitConfig = project + "/.git/config"; let plainConfig = try String(contentsOfFile: gitConfig, encoding: .utf8)
        for extra in [
            "[filter \"evil\"]\n\tclean = touch /tmp/x\n", "[core]\n\tfsmonitor = /tmp/x\n", "[core]\n\tpager = sh -c true\n",
            "[include]\n\tpath = /tmp/x\n", "[diff \"evil\"]\n\ttextconv = touch\n", "[user \"a\"][filter \"x\"]clean = touch /tmp/x #]\n",
            "[user]name = a\n[filter \"x\"] clean = touch /tmp/x\n", "[includeIf \"gitdir:/\"]\n\tpath = /tmp/x\n", "[core \"x\"]\n\tbare = false\n", "[core]\n\tbare = \"unterminated\n",
        ] {
            try (plainConfig + extra).write(toFile: gitConfig, atomically: true, encoding: .utf8)
            let ok = await preset(["git", "status"]); check(!ok, "git preset refuses config \(extra.split(separator: "\n")[0])")
        }
        try (plainConfig + "[remote \"origin\"]\n\turl = https://example.com/t.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n[apelin]\n\tcloneTask = 0f1e-task\n").write(toFile: gitConfig, atomically: true, encoding: .utf8)
        let clonedOK = await preset(["git", "status"]); try plainConfig.write(toFile: gitConfig, atomically: true, encoding: .utf8)
        check(clonedOK, "git preset allows inert cloned config")

        write(project + "/.gitmodules", "[submodule \"e\"]\n\tpath = e\n\turl = https://example.com/e.git\n"); let sub1 = await preset(["git", "status"]); unlink(project + "/.gitmodules")
        mkdir(project + "/.git/modules", 0o755); let sub2 = await preset(["git", "diff"]); rmdir(project + "/.git/modules")
        let plainAgain = await preset(["git", "status"])
        let bare = project + "/Sources/bare"; write(bare + "/HEAD", "ref: refs/heads/main\n"); mkdir(bare + "/objects", 0o755); mkdir(bare + "/refs", 0o755); write(bare + "/config", "[core]\n\tbare = true\n"); write(bare + "/objects/.keep", "")
        let (bareHit, bareBelow) = await (preset(["git", "status"], in: "Sources/bare"), preset(["git", "status"], in: "Sources/bare/objects"))
        try FileManager.default.removeItem(atPath: bare)
        let skipped = project + "/Sources/skipped"; mkdir(skipped, 0o755); mkdir(skipped + "/.git", 0o755)
        try (plainConfig + "[filter \"x\"]\n\tclean = touch /tmp/x\n").write(toFile: gitConfig, atomically: true, encoding: .utf8)
        let throughEmpty = await preset(["git", "status"], in: "Sources/skipped")
        try plainConfig.write(toFile: gitConfig, atomically: true, encoding: .utf8); try FileManager.default.removeItem(atPath: skipped)
        let linked = project + "/linked"; write(linked + "/HEAD", "ref: refs/heads/main\n"); write(linked + "/commondir", "../.git\n")
        let linkedHit = await preset(["git", "status"], in: "linked"); try FileManager.default.removeItem(atPath: linked)
        let unversioned = scratchPath + "/preset-unversioned"; write(unversioned + "/Info.plist", "<plist/>\n")
        let noRepo = await AgentRunCode.preset(.argv(["git", "status"]), directory: unversioned, project: unversioned, installRoot: "/")
        check(!sub1 && !sub2 && plainAgain && !bareHit && !bareBelow && !throughEmpty && !linkedHit && noRepo == nil, "git preset refuses submodules, bare layouts, empty-.git escape, commondir and unversioned repos")

        let (diff, status, cat) = await (
            AgentRunCode.preset(.argv(["git", "diff", "--stat"]), directory: project, project: project, installRoot: "/"),
            AgentRunCode.preset(.argv(["git", "status"]), directory: project, project: project, installRoot: "/"),
            AgentRunCode.preset(.argv(["cat", "Info.plist"]), directory: project, project: project, installRoot: "/"),
        )
        let gitEnv = status?.environment ?? []
        check(diff?.argv == ["git"] + AgentRunCode.gitOverrides + ["diff", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all", "--stat"] && status?.argv == ["git"] + AgentRunCode.gitOverrides + ["status", "--ignore-submodules=all"] && AgentRunCode.gitOverrides.contains("submodule.recurse=false") && AgentRunCode.gitOverrides.contains("safe.bareRepository=explicit") && AgentRunCode.gitOverrides.contains("gpg.program=/nonexistent/gpg") && AgentRunCode.gitOverrides.contains("log.showSignature=false") && gitEnv.contains("GIT_CONFIG_NOSYSTEM=1") && gitEnv.contains("GIT_CONFIG_GLOBAL=/dev/null") && gitEnv.contains("GIT_CEILING_DIRECTORIES=\(scratchPath)") && cat == AgentRunCode.Preset(argv: ["cat", "Info.plist"], environment: []), "git presets harden argv/env and file tools pass through")
    }

    // MARK: Cooperative pool non-blocking, escaped setsid child drain, and stop race

    do {
        final class Box<T>: @unchecked Sendable { let lock = NSLock(); var value: T? }
        let started = Box<TimeInterval>(); let width = ProcessInfo.processInfo.activeProcessorCount; let begin = Date()
        await withTaskGroup(of: Void.self) { g in
            for _ in 0 ..< width {
                g.addTask { _ = await AgentRunCode.capture(["/bin/sleep", "1"], environment: [], timeoutSeconds: 5) }
            }
            g.addTask { try? await Task.sleep(nanoseconds: 50_000_000); started.lock.withLock { started.value = Date().timeIntervalSince(begin) } }
        }
        check((started.lock.withLock { started.value } ?? .infinity) < 0.5, "capture does not block cooperative pool")

        func runEscaping(_ name: String, then: String, timeout: Int) -> (AgentRunCodeResponse?, TimeInterval)? {
            let pidFile = scratchPath + "/escaped-\(name).pid"
            let script = "use POSIX (); $| = 1; print \"hi\\n\"; if (fork() == 0) { POSIX::setsid(); open(my $f, '>', '\(pidFile)'); print $f $$; close($f); sleep 1000; exit 0; } select(undef, undef, undef, 0.05) until -e '\(pidFile)'; \(then)"
            let box = Box<AgentRunCodeResponse>(); let done = DispatchSemaphore(value: 0); let start = Date()
            Task.detached { let r = await AgentRunCode.capture(["/usr/bin/perl", "-e", script], environment: ["PATH=/usr/bin:/bin"], timeoutSeconds: timeout); box.lock.withLock { box.value = r }; done.signal() }
            let ok = done.wait(timeout: .now() + .seconds(timeout + 10)) == .success; let elapsed = Date().timeIntervalSince(start)
            if let text = try? String(contentsOfFile: pidFile, encoding: .utf8), let pid = pid_t(text) {
                kill(pid, SIGKILL)
            }
            return ok ? (box.lock.withLock { box.value }, elapsed) : nil
        }
        let fdBefore = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        if let (resp, elapsed) = runEscaping("exited", then: "exit 0;", timeout: 30) {
            let fdAfter = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
            check(fdAfter == fdBefore && elapsed < 6 && resp?.stdout == "hi\n" && resp?.exitCode == 0 && resp?.timedOut == false && resp?.truncated == true, "escaped child on exit drains cleanly without FD leak")
        } else {
            check(false, "escaped child on exit returned")
        }
        if let (resp, elapsed) = runEscaping("timed", then: "sleep 1000;", timeout: 2) {
            check(elapsed < 8 && resp?.stdout == "hi\n" && resp?.timedOut == true, "escaped child on timeout drains cleanly")
        } else {
            check(false, "escaped child on timeout returned")
        }

        let session = UUID().uuidString; let seen = AgentRunCode.stopCount(session: session); AgentRunCode.stop(session: session)
        var t0 = Date()
        let preStopped = await AgentRunCode.capture(["/bin/sleep", "30"], environment: [], timeoutSeconds: 30, session: session, stopsSeen: seen)
        check(Date().timeIntervalSince(t0) < 3 && preStopped?.exitCode == 137 && preStopped?.timedOut == false && AgentRunCode.stopCount(session: session) == seen + 1, "pre-spawn stop kills immediately")
        let later = AgentRunCode.stopCount(session: session)
        let afterStop = await AgentRunCode.capture(["/bin/sleep", "1"], environment: [], timeoutSeconds: 30, session: session, stopsSeen: later)
        t0 = Date()
        let running = Task.detached { await AgentRunCode.capture(["/bin/sleep", "30"], environment: [], timeoutSeconds: 30, session: session, stopsSeen: later) }
        try await Task.sleep(nanoseconds: 300_000_000); AgentRunCode.stop(session: session)
        let killed = await running.value
        check(afterStop?.exitCode == 0 && afterStop?.timedOut == false && Date().timeIntervalSince(t0) < 3 && killed?.exitCode == 137, "post-stop call runs and mid-run stop kills process")
    }
}
