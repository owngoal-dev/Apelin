@testable import ApelinConsole
import ApelinCore
import ApelinProtocol
import Foundation
import XCTest

final class ConsoleRunnerTests: XCTestCase {
    private var folder: DataFolder!
    private var fake: FakeTransport!
    private var runner: ConsoleRunner!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-console-\(UUID().uuidString)", isDirectory: true)
        folder = DataFolder(root: base.appendingPathComponent(DataFolder.bundleIdentifier, isDirectory: true))
        try FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true)
        fake = FakeTransport()
        runner = makeRunner(fake)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent())
    }

    private func makeRunner(_ transport: FakeTransport, log: any ConsoleLogSink = RecordingLog(), respringPause: TimeInterval = 0) -> ConsoleRunner {
        ConsoleRunner(service: ApelinService(transport: transport), folder: folder, log: log, respringPause: respringPause)
    }

    // MARK: Steps & Guardrails

    func testReferencesAndSubstitution() async throws {
        fake.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
        fake.reply(.projectCreate, with: ProjectCreateResponse(projectID: "p1", name: "Hello", path: "/p"))
        fake.reply(.gitCommit, with: GitCommitResponse(commitID: "c1"))
        let runID = try await runInbox("""
        {"name": "refs", "steps": [
          {"op": "hello", "label": "hello"},
          {"op": "projectCreate", "label": "project", "request": {"templateID": "t", "name": "Hello", "values": {}}},
          {"op": "gitCommit", "request": {"projectID": "${project.response.projectID}", "message": "at ${hello.response.installRoot}, v${hello.response.protocolVersion}"}},
          {"op": "ptyResize", "request": {"sessionID": "s", "columns": "${hello.response.protocolVersion}", "rows": 24}},
          {"op": "expect", "request": {"step": "project", "path": "response.name", "equals": "Hello"}}
        ]}
        """)
        let lines = output(runID)
        XCTAssertEqual(types(lines), ["run.start", "run.name", "step.start", "step.result", "step.start", "step.result",
                                      "step.start", "step.result", "step.start", "step.result", "step.start", "step.result", "run.end"])
        XCTAssertEqual(lines.last?["ok"], .bool(true))
        let commit = try XCTUnwrap(fake.calls.first { $0.operation == .gitCommit })
        XCTAssertEqual(commit.payload["projectID"], .string("p1"))
        XCTAssertEqual(commit.payload["message"], .string("at /var/jb, v2"))
        XCTAssertEqual(fake.calls.first { $0.operation == .ptyResize }?.payload["columns"], .number(2))

        let results = ["a": ConsoleStepResult(ok: true, response: .object(["x": .number(1)]))]
        XCTAssertEqual(try ConsoleSubstitution.apply(.string("${a.response.x}"), results: results), .number(1))
        XCTAssertEqual(try ConsoleSubstitution.apply(.array([.string("n=${a.response.x}")]), results: results), .array([.string("n=1")]))
        XCTAssertEqual(try ConsoleSubstitution.apply(.string("${a.ok}"), results: results), .bool(true))
        for bad in ["${b.response}", "${a.response.y}", "x ${a.ok"] {
            XCTAssertThrowsError(try ConsoleSubstitution.apply(.string(bad), results: results), bad)
        }
        XCTAssertTrue(ConsoleSubstitution.hasReference(.object(["k": .array([.string("${a}")])])))
        XCTAssertFalse(ConsoleSubstitution.hasReference(.object(["k": .string("$a")])))
    }

    func testExpectAndErrorHandling() async throws {
        fake.fail(.sdkRemove, ApelinError(.notFound, "no such SDK"))
        let run1 = try await runInbox("""
        [
          {"op": "sdkRemove", "label": "remove", "request": {"id": "x"}, "allowError": true},
          {"op": "expect", "request": {"errorCode": "notFound"}},
          {"op": "expect", "request": {"step": "remove", "ok": false}},
          {"op": "expect", "request": {"step": "remove", "errorCode": "denied"}},
          {"op": "hello"}
        ]
        """)
        let lines1 = output(run1)
        let results = lines1.filter { $0["type"] == .string("step.result") }
        XCTAssertEqual(results.map { $0["ok"] }, [.bool(false), .bool(true), .bool(true), .bool(false)])
        XCTAssertEqual(results[3]["error"]?["code"], .string("expectationFailed"))
        XCTAssertEqual(lines1.last?["failedStep"], .number(3))
        XCTAssertEqual(fake.operations, [.sdkRemove])

        let next = relaunch()
        next.fail(.toolchainStatus, ApelinError(.unavailable, "no worker"))
        let run2 = try await runInbox(#"[{"op": "toolchainStatus"}, {"op": "hello"}]"#)
        XCTAssertEqual(firstResult(run2)?["error"]?["code"], .string("unavailable"))
        XCTAssertEqual(output(run2).last?["failedStep"], .number(0))
        XCTAssertEqual(next.operations, [.toolchainStatus])

        let clean = relaunch()
        let run3 = try await runInbox("""
        [{"op": "format", "allowError": true}, {"op": "expect", "request": {"errorCode": "unknownOperation"}},
         {"op": "sdkRemove", "request": {}, "allowError": true}, {"op": "expect", "request": {"errorCode": "badRequest"}}]
        """)
        XCTAssertEqual(output(run3).last?["ok"], .bool(true))
        XCTAssertEqual(clean.operations, [])
    }

    func testDeniedOperationsNeverLeaveTheConsole() async throws {
        let secret = "test-secret-must-not-leak"
        let deniedCases: [(script: String, leak: String?)] = [
            (#"[{"op": "agentAPIConfiguration", "request": {"provider": "anthropic"}}]"#, secret),
            (#"[{"op": "gitCredentialSet", "request": {"host": "github.com", "token": "ghp_secret"}}]"#, "ghp_secret"),
            (#"[{"op": "devicePasscodeSave", "request": {"passcode": "147258-not-sent"}}]"#, "147258-not-sent"),
            (#"[{"op": "feedbackStar"}]"#, nil),
            (#"[{"op": "agentOpen", "request": {"projectName": "Demo", "approvalMode": "full", "prompt": "x"}}]"#, nil),
            (#"[{"op": "agentPrompt", "request": {"sessionID": "s", "text": "x", "approvalMode": "full"}}]"#, nil),
            (#"[{"op": "agentApprove", "request": {"sessionID": "s", "approvalID": "a", "decision": "approve", "ownerVerified": true}}]"#, nil),
            (#"[{"op": "agentApprove", "request": {"sessionID": "s", "approvalID": "a", "decision": "approve", "ownerVerified": false}}]"#, nil),
        ]
        for (script, leak) in deniedCases {
            let transport = FakeTransport()
            transport.reply(.agentAPIConfiguration, with: AgentAPIConfigurationResponse(values: ["apiKey": secret]))
            let log = RecordingLog()
            runner = makeRunner(transport, log: log)
            let runID = try await runInbox(script)
            let lines = output(runID)
            XCTAssertEqual(firstResult(runID)?["error"]?["code"], .string("denied"), script)
            XCTAssertEqual(transport.operations, [], script)
            if let leak {
                XCTAssertFalse(String(describing: lines).contains(leak), script)
                XCTAssertFalse(log.lines.joined().contains(leak), script)
            }
        }
    }

    func testAllowedCounterpartsGoOut() async throws {
        fake.reply(.devicePasscodeState, with: DevicePasscodeState(saved: false, device: .passcode))
        fake.reply(.feedbackStarState, with: FeedbackStarResponse(repository: FeedbackRules.repository, starred: false))
        fake.reply(.agentOpen, with: AgentOpenResponse(sessionID: "11111111-2222-4333-8444-555555555555", task: TaskHandle(taskID: TaskID("t1"), kind: .agent)))
        let runID = try await runInbox("""
        [
          {"op": "devicePasscodeState", "label": "p"},
          {"op": "expect", "request": {"step": "p", "path": "response.saved", "equals": false}},
          {"op": "feedbackStarState", "label": "s"},
          {"op": "expect", "request": {"step": "s", "path": "response.starred", "equals": false}},
          {"op": "agentApprove", "request": {"sessionID": "s", "approvalID": "a", "decision": "approve"}},
          {"op": "agentOpen", "follow": false, "request": {"projectName": "Demo", "approvalMode": "confirm", "prompt": "x"}},
          {"op": "agentOpen", "follow": false, "request": {"projectName": "Demo", "approvalMode": "relaxed", "prompt": "x"}}
        ]
        """)
        XCTAssertEqual(output(runID).last?["ok"], .bool(true))
        XCTAssertEqual(fake.operations, [.devicePasscodeState, .feedbackStarState, .agentApprove, .agentOpen, .agentOpen])
        XCTAssertNil(fake.calls.first { $0.operation == .agentApprove }?.payload["ownerVerified"])
    }

    // MARK: Following Tasks

    func testTaskFollowSuccessFailureAndNestedHandles() async throws {
        fake.reply(.buildStart, with: TaskHandle(taskID: TaskID("b1"), kind: .build))
        fake.task("b1", events: [.log(1, "compile"), .log(2, "sign"), .state(3, .succeeded)], state: .succeeded)
        let okRun = try await runInbox("""
        [
          {"op": "buildStart", "label": "build", "request": {"projectID": "p", "configuration": "debug"}},
          {"op": "expect", "request": {"step": "build", "state": "succeeded"}},
          {"op": "expect", "request": {"step": "build", "path": "events.1.payload.line", "equals": "sign"}},
          {"op": "expect", "request": {"step": "build", "path": "lastEvent.payload.state", "equals": "succeeded"}},
          {"op": "expect", "request": {"step": "build", "path": "response.taskID", "equals": "b1"}}
        ]
        """)
        let okLines = output(okRun)
        XCTAssertEqual(okLines.last?["ok"], .bool(true))
        let task = try XCTUnwrap(okLines.first { $0["type"] == .string("step.task") })
        XCTAssertEqual(task["taskID"], .string("b1"))
        XCTAssertEqual(task["kind"], .string("build"))
        XCTAssertEqual(stepEvents(okRun).compactMap { $0["event"]?["seq"] }, [.number(1), .number(2), .number(3)])
        XCTAssertEqual(fake.operations, [.buildStart, .buildAttach])
        XCTAssertLessThan(try XCTUnwrap(types(okLines).firstIndex(of: "step.task")), try XCTUnwrap(types(okLines).firstIndex(of: "step.event")))

        let failT = relaunch()
        failT.reply(.sdkImport, with: TaskHandle(taskID: TaskID("e1"), kind: .environment))
        failT.task("e1", events: [.state(1, .failed)], state: .failed)
        let failRun = try await runInbox(#"[{"op": "sdkImport", "request": {"source": {"inbox": {"path": "x"}}}}, {"op": "hello"}]"#)
        XCTAssertEqual(firstResult(failRun)?["state"], .string("failed"))
        XCTAssertEqual(firstResult(failRun)?["error"]?["code"], .string("taskEnded"))
        XCTAssertEqual(output(failRun).last?["failedStep"], .number(0))
        XCTAssertEqual(failT.operations, [.sdkImport, .environmentAttach])

        let nestT = relaunch()
        nestT.reply(.buildStart, with: TaskHandle(taskID: TaskID("b1"), kind: .build))
        nestT.reply(.ptyOpen, with: PtyOpenResponse(sessionID: "s1", task: TaskHandle(taskID: TaskID("t1"), kind: .terminal)))
        nestT.reply(.agentOpen, with: AgentOpenResponse(sessionID: "a1", task: TaskHandle(taskID: TaskID("a1"), kind: .agent)))
        nestT.task("t1", events: [.log(1, "$ "), .state(2, .succeeded)], state: .succeeded)
        let nestRun = try await runInbox("""
        [{"op": "buildStart", "request": {"projectID": "p", "configuration": "debug"}, "follow": false},
         {"op": "agentOpen", "request": {"approvalMode": "relaxed"}},
         {"op": "ptyOpen", "label": "pty", "request": {}, "follow": true},
         {"op": "expect", "request": {"step": "pty", "path": "events.0.seq", "equals": 1}}]
        """)
        XCTAssertEqual(output(nestRun).last?["ok"], .bool(true))
        XCTAssertEqual(nestT.operations, [.buildStart, .agentOpen, .ptyOpen, .ptyAttach])
        XCTAssertEqual(output(nestRun).filter { $0["type"] == .string("step.task") }.map { $0["index"] }, [.number(2)])
    }

    func testAttachFollowingBatchesAndFinishedBatches() async throws {
        let cases: [(op: AppOperation, id: String, kind: String, first: Int, events: [TaskEvent])] = [
            (.buildAttach, "b1", "build", 2, [.log(1, "compile"), .log(2, "sign"), .log(3, "package"), .state(4, .succeeded)]),
            (.confirmLoadedAttach, "c1", "confirmLoaded", 1, [.log(1, "listening"), .log(2, "trigger"), .state(3, .succeeded)]),
        ]
        for c in cases {
            let t = relaunch()
            t.task(c.id, events: c.events, state: .succeeded, firstBatch: c.first)
            let runID = try await runInbox("""
            [{"op": "\(c.op.rawValue)", "label": "read", "request": {"taskID": "\(c.id)", "afterSeq": 0, "waitMilliseconds": 1000}},
             {"op": "expect", "request": {"step": "read", "state": "succeeded"}},
             {"op": "expect", "request": {"step": "read", "path": "events.\(c.events.count - 1).kind", "equals": "state"}},
             {"op": "expect", "request": {"step": "read", "path": "response.lastSeq", "equals": \(c.first)}}]
            """)
            let lines = output(runID)
            XCTAssertEqual(lines.last?["ok"], .bool(true), c.id)
            XCTAssertEqual(t.operations, [c.op, c.op])
            XCTAssertEqual(t.calls.last?.payload["afterSeq"], .number(Double(c.first)))
            XCTAssertEqual(lines.first { $0["type"] == .string("step.task") }?["kind"], .string(c.kind))
            XCTAssertEqual(stepEvents(runID).count, c.events.count)
        }

        let finT = relaunch()
        finT.task("e1", events: [.log(1, "fetch"), .state(2, .failed)], state: .failed)
        let finRun = try await runInbox("""
        [{"op": "environmentAttach", "label": "read", "allowError": true, "request": {"taskID": "e1", "afterSeq": 0, "waitMilliseconds": 0}},
         {"op": "expect", "request": {"step": "read", "state": "failed"}},
         {"op": "expect", "request": {"step": "read", "errorCode": "taskEnded"}},
         {"op": "environmentAttach", "label": "plain", "follow": false, "request": {"taskID": "e1", "afterSeq": 0, "waitMilliseconds": 0}},
         {"op": "expect", "request": {"step": "plain", "path": "events", "equals": []}},
         {"op": "expect", "request": {"step": "plain", "path": "response.state", "equals": "failed"}}]
        """)
        let finLines = output(finRun)
        XCTAssertEqual(finLines.last?["ok"], .bool(true))
        XCTAssertEqual(finT.operations, [.environmentAttach, .environmentAttach])
        XCTAssertNil(finLines.first { $0["type"] == .string("step.task") })
        XCTAssertEqual(stepEvents(finRun).count, 2)
    }

    func testFollowTimeoutAndNoFalseTimeoutOnCompletion() async throws {
        fake.reply(.buildStart, with: TaskHandle(taskID: TaskID("b1"), kind: .build))
        fake.task("b1", events: [.log(1, "compile")], state: .running)
        let timedOut = try await runInbox(#"[{"op": "buildStart", "request": {"projectID": "p", "configuration": "debug"}, "timeoutSeconds": 0.2}]"#)
        XCTAssertEqual(firstResult(timedOut)?["error"]?["code"], .string("timeout"))

        let t = relaunch()
        t.reply(.buildStart, with: TaskHandle(taskID: TaskID("b1"), kind: .build))
        t.task("b1", events: [.log(1, "compile"), .state(2, .succeeded)], state: .succeeded)
        let step = #"{"op": "buildStart", "request": {"projectID": "p", "configuration": "debug"}, "timeoutSeconds": 60}"#
        let okRun = try await runInbox("[" + Array(repeating: step, count: 200).joined(separator: ",") + "]")
        let results = output(okRun).filter { $0["type"] == .string("step.result") }
        XCTAssertEqual(results.count, 200)
        XCTAssertEqual(results.filter { $0["ok"] != .bool(true) }.map { $0["error"] }, [])
    }

    // MARK: Inbox & Launch

    func testInboxOrderAndLaunchArgument() async throws {
        try drop(#"[{"op": "hello"}]"#, as: "b.json")
        try drop(#"[{"op": "toolchainStatus"}]"#, as: "a.json")
        try drop(#"[{"op": "sdkList"}]"#, as: ".c.json")
        try drop("not json", as: "d.json")
        fake.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
        fake.reply(.toolchainStatus, with: ToolchainStatusResponse())
        await runner.drainInbox()

        XCTAssertEqual(fake.operations, [.toolchainStatus, .hello])
        XCTAssertEqual(try names(folder.consoleInbox), [".c.json"])
        XCTAssertEqual(try names(folder.consoleRunning), [])
        let done = try names(folder.consoleDone)
        XCTAssertEqual(Set(done.map { String($0.dropFirst(23)) }), ["a.json", "b.json", "d.json"])
        let invalid = try output(String(XCTUnwrap(done.first { $0.hasSuffix("d.json") }).prefix(22)))
        XCTAssertEqual(types(invalid), ["run.start", "run.invalid", "run.end"])
        XCTAssertEqual(invalid.last?["ok"], .bool(false))
        XCTAssertNil(invalid.last?["failedStep"])

        let t = relaunch()
        let script = folder.console.appendingPathComponent("launch.json")
        try Data(#"[{"op": "hello"}]"#.utf8).write(to: script)
        t.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
        await runner.runLaunchScript(arguments: ["Apelin", ConsoleRunner.launchArgument, "launch.json"])
        XCTAssertEqual(t.operations, [.hello])
        XCTAssertTrue(FileManager.default.fileExists(atPath: script.path))
    }

    // MARK: Respring & Resuming

    func testRespringPauseSurviveCancelAndFailedRespring() async throws {
        // Cancelled during respring pause -> stays in running/, resumes at step 2.
        fake.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
        runner = makeRunner(fake, respringPause: 60)
        try drop("""
        [{"op": "hello", "label": "hello"}, {"op": "respring", "label": "respring"},
         {"op": "gitStatus", "request": {"projectID": "${hello.response.installRoot}"}},
         {"op": "expect", "request": {"step": "respring", "ok": true}}]
        """, as: "script.json")
        let killedRunner = try XCTUnwrap(runner)
        let killedTask = Task { await killedRunner.drainInbox() }
        let killedID = try await waitForLine(Self.isRespringResult)
        killedTask.cancel()
        await killedTask.value
        XCTAssertTrue(try Self.isRespringResult(XCTUnwrap(output(killedID).last)))
        XCTAssertEqual(try names(folder.consoleRunning).count, 1)

        let next = relaunch()
        next.reply(.gitStatus, with: GitStatusResponse())
        await runner.resumeInterrupted()
        let resumed = output(killedID)
        XCTAssertEqual(resumed.first { $0["type"] == .string("run.resumed") }?["fromStep"], .number(2))
        XCTAssertEqual(next.operations, [.gitStatus])
        XCTAssertEqual(next.calls.first?.payload["projectID"], .string("/var/jb"))
        XCTAssertEqual(resumed.last?["ok"], .bool(true))
        XCTAssertEqual(try names(folder.consoleRunning), [])

        // App survives pause -> writes respringSurvived step.note and continues.
        let survT = FakeTransport()
        survT.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
        runner = makeRunner(survT, respringPause: 0.4)
        try drop(#"[{"op": "respring"}, {"op": "hello"}]"#, as: "survive.json")
        let survRunner = try XCTUnwrap(runner)
        let survTask = Task { await survRunner.drainInbox() }
        let survID = try await waitForLine { Self.isRespringResult($0) && $0["runID"] != .string(killedID) }
        let answered = Date()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(try Self.isRespringResult(XCTUnwrap(output(survID).last)))
        await survTask.value
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(answered), 0.3)
        let survLines = output(survID)
        XCTAssertEqual(Array(types(survLines).drop { $0 != "step.result" }), ["step.result", "step.note", "step.start", "step.result", "run.end"])
        XCTAssertEqual(survLines.first { $0["type"] == .string("step.note") }?["note"], .string("respringSurvived"))
        XCTAssertEqual(survT.operations, [.respring, .hello])

        // Failed respring does not wait.
        let failT = FakeTransport()
        failT.fail(.respring, ApelinError(.unavailable, "no irisind"))
        failT.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
        runner = makeRunner(failT, respringPause: 30)
        let started = Date()
        let failID = try await runInbox(#"[{"op": "respring", "allowError": true}, {"op": "hello"}, {"op": "respring"}, {"op": "hello"}]"#)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertFalse(types(output(failID)).contains("step.note"))
        XCTAssertEqual(failT.operations, [.respring, .hello, .respring])
        XCTAssertEqual(output(failID).last?["failedStep"], .number(2))
    }

    func testResumeMidFollowAttachAndAfterRespring() async throws {
        // Mid-follow buildStart reattaches after last written seq and preserves earlier events.
        let events: [TaskEvent] = [.log(1, "compile"), .log(2, "sign"), .log(3, "package"), .state(4, .succeeded)]
        fake.reply(.buildStart, with: TaskHandle(taskID: TaskID("b1"), kind: .build))
        fake.task("b1", events: events, state: .succeeded)
        var seen = 0
        let buildID = try await runThenCut("""
        [{"op": "buildStart", "label": "build", "request": {"projectID": "p", "configuration": "debug"}},
         {"op": "expect", "request": {"step": "build", "path": "events.3.kind", "equals": "state"}},
         {"op": "projectCheck", "request": {"projectID": "${build.events.0.payload.line}"}},
         {"op": "expect", "request": {"path": "response.passed", "equals": true}}]
        """) { guard $0["type"] == .string("step.event") else { return false }; seen += 1; return seen == 2 }
        let t1 = relaunch()
        t1.task("b1", events: events, state: .succeeded)
        t1.reply(.projectCheck, with: ProjectCheckResponse(passed: true))
        await runner.resumeInterrupted()
        XCTAssertEqual(t1.operations, [.buildAttach, .projectCheck])
        XCTAssertEqual(t1.calls.first?.payload["afterSeq"], .number(2))
        XCTAssertEqual(t1.calls.last?.payload["projectID"], .string("compile"))
        XCTAssertEqual(stepEvents(buildID).compactMap { $0["event"]?["seq"] }, [.number(1), .number(2), .number(3), .number(4)])
        XCTAssertEqual(output(buildID).last?["ok"], .bool(true))

        // Mid-follow attach resumes too.
        let t2 = relaunch()
        t2.task("a1", events: events, state: .succeeded, firstBatch: 1)
        seen = 0
        let attachID = try await runThenCut(#"[{"op": "agentAttach", "label": "read", "request": {"taskID": "a1", "afterSeq": 0, "waitMilliseconds": 1000}}]"#) {
            guard $0["type"] == .string("step.event") else { return false }; seen += 1; return seen == 3
        }
        let t2Next = relaunch()
        t2Next.task("a1", events: events, state: .succeeded)
        await runner.resumeInterrupted()
        XCTAssertEqual(t2Next.operations, [.agentAttach])
        XCTAssertEqual(t2Next.calls.first?.payload["afterSeq"], .number(3))
        XCTAssertEqual(output(attachID).last?["ok"], .bool(true))

        // Follow after respring resumes mid-follow from seq 0.
        let t3 = relaunch()
        t3.reply(.agentOpen, with: AgentOpenResponse(sessionID: "a1", task: TaskHandle(taskID: TaskID("a1"), kind: .agent)))
        let agentEvents: [TaskEvent] = [.log(1, "thinking"), .state(2, .succeeded)]
        t3.task("a1", events: agentEvents, state: .succeeded)
        let afterID = try await runThenCut(#"[{"op": "respring"}, {"op": "agentOpen", "label": "agent", "request": {"approvalMode": "relaxed"}, "follow": true}]"#) {
            $0["type"] == .string("step.task")
        }
        let t3Next = relaunch()
        t3Next.task("a1", events: agentEvents, state: .succeeded)
        await runner.resumeInterrupted()
        XCTAssertEqual(t3Next.operations, [.agentAttach])
        XCTAssertEqual(t3Next.calls.first?.payload["afterSeq"], .number(0))
        XCTAssertEqual(output(afterID).last?["ok"], .bool(true))
    }

    func testInterruptedRunsAndRespringResumeLimits() async throws {
        // 1. Step after respring started -> interrupted (no infinite loop).
        // 2. Non-respring step died mid-step -> interrupted.
        let cutCases: [(script: String, lastStep: Double)] = [
            (#"[{"op": "respring"}, {"op": "hello"}, {"op": "hello"}]"#, 1),
            (#"[{"op": "hello"}, {"op": "sdkList"}, {"op": "hello"}]"#, 1),
        ]
        for c in cutCases {
            let t = relaunch()
            t.reply(.hello, with: HelloResponse(installRoot: "/var/jb"))
            t.reply(.sdkList, with: SDKListResponse())
            let runID = try await runThenCut(c.script) { $0["type"] == .string("step.start") && $0["index"] == .number(c.lastStep) }
            let next = relaunch()
            await runner.resumeInterrupted()
            XCTAssertEqual(next.operations, [])
            let lines = output(runID)
            XCTAssertEqual(Array(types(lines).suffix(2)), ["run.interrupted", "run.end"])
            XCTAssertEqual(lines.first { $0["type"] == .string("run.interrupted") }?["lastStep"], .number(c.lastStep))
            XCTAssertEqual(lines.last?["failedStep"], .number(c.lastStep))
            XCTAssertEqual(try names(folder.consoleRunning), [])
        }

        // 3. Respring resume tried at most once.
        _ = relaunch()
        let onceID = try await runThenCut(#"[{"op": "respring"}, {"op": "hello"}]"#, cut: Self.isRespringResult)
        let outURL = folder.consoleOut.appendingPathComponent("\(onceID).jsonl")
        let handle = try FileHandle(forWritingTo: outURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"run.resumed\",\"runID\":\"\(onceID)\",\"fromStep\":1}\n".utf8))
        try handle.close()
        let nextOnce = relaunch()
        await runner.resumeInterrupted()
        XCTAssertEqual(nextOnce.operations, [])
        XCTAssertEqual(Array(types(output(onceID)).suffix(2)), ["run.interrupted", "run.end"])

        // 4. Already-finished run left in running/ is only moved to done/.
        _ = relaunch()
        let doneID = try await runInbox(#"[{"op": "hello"}]"#)
        let name = try XCTUnwrap(try names(folder.consoleDone).first { $0.hasPrefix(doneID) })
        try FileManager.default.moveItem(at: folder.consoleDone.appendingPathComponent(name), to: folder.consoleRunning.appendingPathComponent(name))
        let countBefore = output(doneID).count
        let nextDone = relaunch()
        await runner.resumeInterrupted()
        XCTAssertEqual(output(doneID).count, countBefore)
        XCTAssertEqual(nextDone.operations, [])
        XCTAssertTrue(try names(folder.consoleDone).contains(name))
    }

    // MARK: Helpers

    private func relaunch() -> FakeTransport {
        let next = FakeTransport()
        runner = makeRunner(next)
        return next
    }

    private func drop(_ script: String, as name: String) throws {
        try FileManager.default.createDirectory(at: folder.consoleInbox, withIntermediateDirectories: true)
        try Data(script.utf8).write(to: folder.consoleInbox.appendingPathComponent(name))
    }

    private func runInbox(_ script: String) async throws -> String {
        let before = Set((try? names(folder.consoleDone)) ?? [])
        try drop(script, as: "script.json")
        await runner.drainInbox()
        let added = try XCTUnwrap(try names(folder.consoleDone).first { !before.contains($0) && $0.hasSuffix("-script.json") })
        return String(added.prefix(22))
    }

    private func runThenCut(_ script: String, cut: (JSONValue) -> Bool) async throws -> String {
        let runID = try await runInbox(script)
        let name = try XCTUnwrap(try names(folder.consoleDone).first { $0.hasPrefix(runID) })
        try FileManager.default.moveItem(at: folder.consoleDone.appendingPathComponent(name), to: folder.consoleRunning.appendingPathComponent(name))
        let url = folder.consoleOut.appendingPathComponent("\(runID).jsonl")
        let raw = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let end = try XCTUnwrap(raw.firstIndex { cut((try? JSONCoding.decode(JSONValue.self, from: Data($0.utf8))) ?? .null) })
        try (raw[...end].joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return runID
    }

    private func waitForLine(timeout: TimeInterval = 5, _ matches: (JSONValue) -> Bool) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for file in (try? names(folder.consoleOut)) ?? [] where file.hasSuffix(".jsonl") {
                let runID = String(file.dropLast(".jsonl".count))
                if output(runID).contains(where: matches) {
                    return runID
                }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ConsoleFailure("no matching line in \(timeout) s")
    }

    private static func isRespringResult(_ line: JSONValue) -> Bool {
        line["type"] == .string("step.result") && line["op"] == .string("respring")
    }

    private func output(_ runID: String) -> [JSONValue] {
        guard let data = FileManager.default.contents(atPath: folder.consoleOut.appendingPathComponent("\(runID).jsonl").path) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? JSONCoding.decode(JSONValue.self, from: Data($0)) }
    }

    private func firstResult(_ runID: String) -> JSONValue? {
        output(runID).first { $0["type"] == .string("step.result") }
    }

    private func stepEvents(_ runID: String) -> [JSONValue] {
        output(runID).filter { $0["type"] == .string("step.event") }
    }

    private func types(_ lines: [JSONValue]) -> [String] {
        lines.compactMap { $0["type"]?.stringValue }
    }

    private func names(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }
}
