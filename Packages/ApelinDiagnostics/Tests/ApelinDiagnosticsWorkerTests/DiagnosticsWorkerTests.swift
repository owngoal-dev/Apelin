import ApelinCore
import ApelinDiagnosticsCore
@testable import ApelinDiagnosticsWorker
@testable import ApelinLogReaderWorker
import ApelinProtocol
import Foundation
import XCTest

private final class WorkerIcli: IcliSurface, @unchecked Sendable {
    let lock = NSLock()
    var batches: [[[String: Any]]] = []
    var crashes: [String] = []
    var front: [String: Any] = ["bundle_id": "com.apple.springboard", "verified": true, "source": "runningboard"]
    var fronts: [[String: Any]] = []
    var taps: [(Double, Double)] = []
    var elementTaps: [(String?, String?)] = []
    var lockAnswer: [String: Any] = ["locked": false, "screen_off": false]
    var wakeAnswer: [String: Any] = ["button": "wake", "locked": false, "screen_off": false]
    var presses: [String] = []
    var frontQueues: [String] = []
    var processAnswers: [[[String: Any]]] = [[processDict(55, "/System/Library/CoreServices/SpringBoard.app/SpringBoard")]]
    var processLooks = 0
    var installed: [[String: Any]] = []

    func openSyslogStream(filter _: IcliSyslogFilter, seconds: Double, handler: @escaping @Sendable (LogEntry) -> Bool, onEnd: @escaping @Sendable (String) -> Void) throws -> any IcliSyslogStream {
        let entries = lock.withLock { batches.flatMap(\.self) }.map { row in
            LogEntry(
                date: (row["date"] as? String).flatMap(ISO8601DateFormatter().date(from:)),
                process: row["process"] as? String ?? "",
                pid: Int32(row["pid"] as? Int ?? 0),
                subsystem: row["subsystem"] as? String ?? "",
                category: row["category"] as? String ?? "",
                level: LogLevel(icliName: row["level"] as? String ?? ""),
                message: row["message"] as? String ?? "",
            )
        }
        let stream = FakeSyslogStream(seconds: seconds, handler: handler, onEnd: onEnd)
        DispatchQueue.global().async { entries.forEach(stream.offer) }
        return stream
    }

    func crashLogs(bundleID _: String?) throws -> [String: Any] {
        ["crashes": crashes]
    }

    func takeScreenshot() throws -> [String: Any] {
        ["data": Data([0xFF, 0xD8, 0xFF]).base64EncodedString(), "width": 3, "height": 4]
    }

    func uiElements(maxElements _: Int, visibleOnly _: Bool, clickableOnly _: Bool) throws -> [String: Any] {
        ["pid": 42, "elements": [["label": "OK", "identifier": "ok", "role": "button", "frame": ["x": 1, "y": 2, "width": 3, "height": 4]]]]
    }

    func tap(x: Double, y: Double) throws -> [String: Any] {
        taps.append((x, y)); return [:]
    }

    func tapElement(text: String?, identifier: String?, role _: String?, match _: String, index _: Int) throws -> [String: Any] {
        elementTaps.append((text, identifier)); return [:]
    }

    func waitForElement(text _: String?, identifier _: String?, role _: String?, match _: String, index _: Int, appear: Bool, timeout _: Double, interval _: Double) throws -> [String: Any] {
        ["found": appear]
    }

    func swipe(x1 _: Double, y1 _: Double, x2 _: Double, y2 _: Double, seconds _: Double) throws -> [String: Any] {
        [:]
    }

    func typeText(_: String, delayMS _: Double) throws -> [String: Any] {
        [:]
    }

    func pressButton(_ name: String) throws -> [String: Any] {
        presses.append(name); return name == "wake" ? wakeAnswer : ["button": name]
    }

    func lockState() -> [String: Any] {
        lockAnswer
    }

    func screenInfo() -> [String: Any] {
        ["width": 430, "height": 932, "locked": lockAnswer["locked"] ?? false, "screen_off": lockAnswer["screen_off"] ?? false]
    }

    func runningApps() throws -> [String: Any] {
        ["apps": [["pid": 77, "name": "Preferences", "executable": "/Applications/Preferences.app/Preferences", "bundle_id": "com.apple.Preferences"]]]
    }

    func installedApps() throws -> [String: Any] {
        lock.withLock { ["apps": installed] }
    }

    func respring() throws -> [String: Any] {
        ["method": "frontboard_relaunch", "previous_pid": 1, "pid": 2]
    }

    func frontmostApp() -> [String: Any] {
        let queue = String(cString: __dispatch_queue_get_label(nil))
        return lock.withLock { frontQueues.append(queue); return fronts.isEmpty ? front : fronts.removeFirst() }
    }

    func processes() throws -> [String: Any] {
        lock.withLock {
            processLooks += 1
            return ["processes": processAnswers.count > 1 ? processAnswers.removeFirst() : processAnswers.first ?? []]
        }
    }
}

final class DiagnosticsWorkerTests: XCTestCase {
    private func line(_ message: String, process: String = "SpringBoard", subsystem: String = "wiki.qaq.hello") -> [String: Any] {
        ["date": "2026-10-17T10:00:00Z", "process": process, "pid": 55, "subsystem": subsystem, "category": "tweak", "level": "notice", "message": message]
    }

    private func makeProject() throws -> (home: URL, root: URL) {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("apelin-diag-\(UUID().uuidString)")
        let project = home.appendingPathComponent("Documents/wiki.qaq.apelin/Projects/Hello")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let root = home.appendingPathComponent("jb")
        try """
        {"projectID": "proj-1", "package": {"id": "wiki.qaq.hello",
          "layout": [{"path": "/Library/MobileSubstrate/DynamicLibraries/Hello.dylib", "product": "tweak"}],
          "tweakFilter": {"dylib": "tweak", "bundles": ["com.apple.springboard"]}}}
        """.write(to: project.appendingPathComponent("apelin-project.json"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return (home, root)
    }

    private func makeService(_ icli: any IcliSurface = WorkerIcli(), home: String = "/nonexistent", root: String = "/", host: any ApelinTransport = NoHost(), events: TaskEvents? = nil, settleTimeout: TimeInterval = 0.05) -> DiagnosticsService {
        var diagnostics = Diagnostics(icli: icli)
        diagnostics.settleTimeout = settleTimeout
        diagnostics.settleInterval = 0.01
        var service = DiagnosticsService(diagnostics: diagnostics, host: ApelinService(transport: host), home: home, installRoot: root, emit: { events?.emit($0, $1, $2) })
        service.processLookInterval = 0.05
        return service
    }

    func testLogStreamPumpFilteringLimitsRefusalAndBounds() throws {
        let icli = WorkerIcli()
        icli.batches = [[line("ApelinLoaded B-1"), line("other", subsystem: "com.apple.x")]]
        let events = Events()
        try LogStreamPump(source: Diagnostics(icli: icli)).start(
            LogStreamRequest(filter: ApelinProtocol.LogFilter(subsystem: "wiki.qaq.hello", windowSeconds: 1)),
            taskID: TaskID("t"),
            emit: { events.emit($0, $1) },
            finish: { events.finish($0, $1) },
        )
        XCTAssertEqual(events.done.wait(timeout: .now() + 10), .success)
        XCTAssertTrue((events.end?.0, events.messages) == (.succeeded, ["ApelinLoaded B-1"]))

        icli.batches = [[line("a"), line("b"), line("c")]]
        let capped = Events()
        try LogStreamPump(source: Diagnostics(icli: icli)).start(LogStreamRequest(filter: ApelinProtocol.LogFilter(limit: 2, windowSeconds: 30)), taskID: TaskID("t2"), emit: { capped.emit($0, $1) }, finish: { capped.finish($0, $1) })
        XCTAssertEqual(capped.done.wait(timeout: .now() + 10), .success)
        XCTAssertTrue((capped.messages.count, capped.items.last?.0) == (2, "truncated"))

        XCTAssertThrowsError(try LogStreamPump(source: Diagnostics(icli: UnavailableIcli())).start(LogStreamRequest(filter: ApelinProtocol.LogFilter(windowSeconds: 5)), taskID: TaskID("t3"), emit: { _, _ in }, finish: { _, _ in })) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .denied)
        }
        XCTAssertThrowsError(try LogStreamPump.window(ApelinProtocol.LogFilter(windowSeconds: 601)))
        XCTAssertThrowsError(try LogStreamPump.limit(ApelinProtocol.LogFilter(limit: 0)))
        XCTAssertThrowsError(try LogStreamPump.filter(ApelinProtocol.LogFilter(level: "loud"), duration: 1, maxEntries: 1))
        XCTAssertEqual(try LogStreamPump.filter(ApelinProtocol.LogFilter(level: "error"), duration: 1, maxEntries: 1).minimumLevel, .error)
    }

    func testLoadPlanAndConfirmLoadedTaskLifecycle() async throws {
        let (home, root) = try makeProject()
        let manifest = try ProjectFolders.manifest(projectID: "proj-1", home: home.path)
        let rootless = try LoadPlan.from(manifest: manifest, buildID: "B-1", installRoot: "/var/jb")
        XCTAssertTrue((rootless.marker, rootless.subsystem, rootless.dylibPath) == ("ApelinLoaded B-1", "wiki.qaq.hello", "/var/jb/Library/MobileSubstrate/DynamicLibraries/Hello.dylib"))
        XCTAssertEqual(try LoadPlan.from(manifest: manifest, buildID: "B-1", installRoot: "/").dylibPath, "/Library/MobileSubstrate/DynamicLibraries/Hello.dylib")

        // Image check and bad requests are rejected before any task event is emitted.
        let refusedEvents = TaskEvents()
        let service = makeService(home: home.path, root: root.path, events: refusedEvents)
        for bad in [
            ApelinProtocol.ConfirmLoadedRequest(buildID: "B-1", targetID: "SpringBoard", projectID: "proj-1", logWindowSeconds: 1, imageCheck: .regionPaths),
            ApelinProtocol.ConfirmLoadedRequest(buildID: "", targetID: "SpringBoard"),
            ApelinProtocol.ConfirmLoadedRequest(buildID: "B-1", targetID: "SpringBoard", logWindowSeconds: 0),
            ApelinProtocol.ConfirmLoadedRequest(buildID: "B-1", targetID: "../SpringBoard"),
            ApelinProtocol.ConfirmLoadedRequest(buildID: "B-1", targetID: "SpringBoard", logWindowSeconds: 601),
        ] {
            do {
                try await service.startConfirmLoaded(bad, taskID: TaskID("bad"))
                XCTFail("accepted \(bad)")
            } catch let error as ApelinError {
                XCTAssertEqual(error.code, .badRequest)
            }
        }
        XCTAssertTrue(refusedEvents.all.isEmpty)

        // Default windows: 15 s plain, 30 s respring, up to 600 s.
        let plainWin = try await service.prepareConfirmLoaded(.init(buildID: "B-1", targetID: "SpringBoard")).confirmation.logWindow
        let respringWin = try await service.prepareConfirmLoaded(.init(buildID: "B-1", targetID: "SpringBoard", trigger: .respring)).confirmation.logWindow
        XCTAssertEqual([plainWin, respringWin], [15, 30])

        // Full task: stage events, host respring, final state response, and early stop on marker hit.
        let icli = WorkerIcli()
        icli.batches = [[line("ApelinLoaded B-1 in SpringBoard")]]
        let host = RespringHost(), events = TaskEvents()
        let taskService = makeService(icli, home: home.path, root: root.path, host: host, events: events)
        let started = Date()
        try await taskService.startConfirmLoaded(.init(buildID: "B-1", targetID: "SpringBoard", projectID: "proj-1", trigger: .respring, logWindowSeconds: 600), taskID: TaskID("c1"))
        XCTAssertEqual(events.done.wait(timeout: .now() + 10), .success)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(host.operations, [.respring])
        XCTAssertEqual(events.all.filter { $0.1 == "stage" }.compactMap { $0.2?["stage"]?.stringValue }, ["listening", "trigger"])
        let final = try XCTUnwrap(events.all.last)
        let answer = try ApelinProtocol.ConfirmLoadedResponse.from(finalState: TaskEvent(seq: EventSeq(UInt64(events.all.count)), kind: final.1, payload: final.2))
        XCTAssertTrue(answer.loaded)
        XCTAssertEqual(answer.evidence.map(\.kind), ["log", "image", "filter", "process"])
        XCTAssertEqual(answer.process?.runningAtStart, [55])
    }

    func testConfirmLoadedProcessEvidenceCancellationAndTargetResolution() async throws {
        let (home, root) = try makeProject()
        let sb = processDict(55, "/System/Library/CoreServices/SpringBoard.app/SpringBoard")
        let daemon = processDict(812, "/usr/libexec/dtremotedisplayd")

        let starting = WorkerIcli()
        starting.processAnswers = [[sb], [sb], [sb, daemon]]
        let started = try await makeService(starting, home: home.path, root: root.path)
            .confirmLoaded(.init(buildID: "B-1", targetID: "dtremotedisplayd", projectID: "proj-1", logWindowSeconds: 2))
        XCTAssertTrue((started.loaded, started.process?.startedDuring, started.process?.ran) == (false, [812], true))

        let absent = try await makeService(WorkerIcli(), home: home.path, root: root.path)
            .confirmLoaded(.init(buildID: "B-1", targetID: "dtremotedisplayd", projectID: "proj-1", logWindowSeconds: 1))
        XCTAssertEqual(absent.process?.ran, false)

        let unavail = try await makeService(UnavailableIcli(), home: home.path, root: root.path)
            .confirmLoaded(.init(buildID: "B-1", targetID: "dtremotedisplayd", logWindowSeconds: 1))
        XCTAssertNil(unavail.process)

        // Cancel before trigger skips respring and ends cancelled.
        let host = RespringHost(), events = TaskEvents()
        let cancelService = makeService(WorkerIcli(), home: home.path, root: root.path, host: host, events: events)
        try await cancelService.startConfirmLoaded(.init(buildID: "B-1", targetID: "SpringBoard", trigger: .respring, logWindowSeconds: 600), taskID: TaskID("cancel"))
        cancelService.loadChecks.cancel(TaskID("cancel"))
        XCTAssertEqual(events.done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(events.all.last?.2?["state"]?.stringValue, "cancelled")
        XCTAssertEqual(host.operations, [])

        // Target resolution: running, installed, missing.
        let bundle = home.appendingPathComponent("Applications/Hello.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        XCTAssertTrue((["CFBundleIdentifier": "wiki.qaq.hello.app", "CFBundleExecutable": "HelloApp"] as NSDictionary).write(to: bundle.appendingPathComponent("Info.plist"), atomically: true))
        let icli = WorkerIcli()
        icli.installed = [["bundle_id": "wiki.qaq.hello.app", "name": "Hello", "bundle_path": bundle.path]]
        let resolve = makeService(icli, home: home.path, root: root.path)
        let running = try await resolve.resolveTarget("com.apple.Preferences")
        let installed = try await resolve.resolveTarget("wiki.qaq.hello.app")
        XCTAssertEqual([running.executable, installed.executable], ["Preferences", "HelloApp"])
        do { _ = try await resolve.resolveTarget("com.example.missing"); XCTFail("expected notFound") } catch let error as ApelinError { XCTAssertEqual(error.code, .notFound) }
    }

    func testUIActionsTargetBindingPoolRefusalAndCrashList() async throws {
        XCTAssertEqual(try DiagnosticsService.action(.type(text: "hi")), .type(text: "hi", delayMilliseconds: 30))
        XCTAssertEqual(try DiagnosticsService.action(.tapElement(text: "OK", identifier: nil)), .tapElement(UIElementSelector(text: "OK", match: .exact)))
        for bad in ["power", "volume_up", "Home", ""] {
            XCTAssertThrowsError(try DiagnosticsService.action(.press(button: bad)))
        }

        let icli = WorkerIcli()
        let apelin: [String: Any] = ["bundle_id": "wiki.qaq.apelin", "verified": true, "source": "runningboard"]
        let fila: [String: Any] = ["bundle_id": "wiki.qaq.fila", "verified": true, "source": "runningboard"]
        icli.fronts = [apelin, apelin]; icli.front = fila
        // A busy runner can take longer than the brief timeout over the few reads a switch settles in.
        let service = makeService(icli, settleTimeout: 10), brief = makeService(icli)
        XCTAssertEqual(try service.requireTarget("wiki.qaq.fila")?.bundleIdentifier, "wiki.qaq.fila")
        XCTAssertThrowsError(try brief.requireTarget("com.apple.Preferences"))

        // Settling runs once per targeted request and off the Swift cooperative pool.
        icli.front = ["bundle_id": "com.apple.springboard", "verified": true, "source": "runningboard"]
        for work in [
            { _ = try await service.readUITree(.init(targetID: "com.apple.springboard")) },
            { _ = try await service.uiAction(.init(targetID: "com.apple.springboard", action: .tapElement(text: "OK", identifier: nil))) },
        ] as [() async throws -> Void] {
            icli.lock.withLock { icli.frontQueues = [] }
            try await work()
            let queues = icli.lock.withLock { icli.frontQueues }
            XCTAssertEqual(queues.count, 2)
            XCTAssertFalse(queues.contains { $0.contains("cooperative") })
        }

        // Dark screen allows only wake.
        icli.lockAnswer = ["locked": true, "screen_off": true]
        icli.wakeAnswer = ["button": "wake", "locked": true, "screen_off": false]
        let woken = try await service.uiAction(.init(action: .press(button: "wake")))
        XCTAssertEqual(woken, ApelinProtocol.UIActionResponse(locked: true, screenOff: false))
        do { _ = try await service.uiAction(.init(action: .tap(x: 1, y: 2))); XCTFail("expected conflict") } catch let error as ApelinError {
            XCTAssertEqual(error.code, .conflict)
            XCTAssertTrue(error.message.hasPrefix("The screen is off."))
        }
        icli.lockAnswer = ["locked": false, "screen_off": false]
        let typed = try await service.uiAction(.init(action: .type(text: "Hello")))
        XCTAssertEqual(typed, ApelinProtocol.UIActionResponse(typedTextMatches: false, fieldValues: []))

        // Refused bundle IDs are never reached (as target, verified in front, or unverified in front).
        let refused = ["wiki.qaq.apelin"]
        icli.front = apelin
        for req in [
            ApelinProtocol.UIActionRequest(action: .tap(x: 1, y: 2), refusedBundleIDs: refused),
            ApelinProtocol.UIActionRequest(targetID: "wiki.qaq.apelin", action: .tap(x: 1, y: 2), refusedBundleIDs: refused),
        ] {
            do { _ = try await service.uiAction(req); XCTFail("expected denied") } catch let error as ApelinError { XCTAssertEqual(error.code, .denied) }
        }
        icli.front = ["bundle_id": "wiki.qaq.apelin", "verified": false, "source": "springboard_query"]
        do { _ = try await brief.uiAction(.init(action: .tap(x: 1, y: 2), refusedBundleIDs: refused)); XCTFail("expected denied") } catch let error as ApelinError { XCTAssertEqual(error.code, .denied) }
        XCTAssertTrue(icli.taps.isEmpty)
        _ = try await brief.uiAction(.init(action: .tap(x: 5, y: 6)))
        XCTAssertEqual(icli.taps.count, 1)

        // Crash list ID validation and DescriptorFile round-trip.
        icli.crashes = ["/var/mobile/Library/Logs/CrashReporter/SpringBoard-2026-10-17-100000.ips", "/var/mobile/Library/Logs/CrashReporter/../../etc/passwd"]
        XCTAssertEqual(try service.crashList(CrashListRequest()).reports.map(\.id), ["SpringBoard-2026-10-17-100000.ips"])
        XCTAssertFalse(DiagnosticsService.isValidReportID("../x.ips"))
        XCTAssertFalse(DiagnosticsService.isValidReportID("x.txt"))

        let descriptor = try DescriptorFile.holding(Data([1, 2, 3]))
        defer { descriptor.close() }
        XCTAssertEqual(FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: false).readDataToEndOfFile(), Data([1, 2, 3]))
    }
}
