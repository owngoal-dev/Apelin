import ApelinDiagnosticsCore
@testable import ApelinDiagnosticsWorker
import XCTest

private final class FixtureIcli: IcliSurface, @unchecked Sendable {
    private let responses: [String: [String: Any]]
    private let lock = NSLock()
    private(set) var calls: [String] = []
    var lockStateResponse: [String: Any]?
    var wakeResponse: [String: Any] = [:]
    var screenshotResponse: [String: Any] = [:]
    var crashText: [String: Any] = [:]
    var frontmostAnswers: [[String: Any]] = []
    var elementAnswers: [[String: Any]] = []
    var waitAnswer: [String: Any] = ["found": true]
    var appsRoot: URL?

    init() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "icli-responses", withExtension: "json", subdirectory: "Fixtures"))
        responses = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
    }

    private func answer(_ name: String, _ detail: String = "") -> [String: Any] {
        lock.withLock { calls.append(detail.isEmpty ? name : "\(name) \(detail)") }
        return responses[name] ?? [:]
    }

    private func next(_ answers: inout [[String: Any]]) -> [String: Any]? {
        lock.withLock {
            guard let first = answers.first else { return nil }
            if answers.count > 1 {
                answers.removeFirst()
            }
            return first
        }
    }

    func crashLogs(bundleID: String?) throws -> [String: Any] {
        answer("crashLogs", bundleID ?? "-")
    }

    func readCrashLog(_ path: String, maxBytes: Int) throws -> [String: Any] {
        _ = answer("readCrashLog", "\(path) \(maxBytes)"); return crashText
    }

    func takeScreenshot() throws -> [String: Any] {
        _ = answer("takeScreenshot"); return screenshotResponse
    }

    func uiElements(maxElements: Int, visibleOnly _: Bool, clickableOnly _: Bool) throws -> [String: Any] {
        let fixture = answer("uiElements", "max=\(maxElements)")
        return next(&elementAnswers) ?? fixture
    }

    func tap(x: Double, y: Double) throws -> [String: Any] {
        answer("tap", "\(x),\(y)")
    }

    func tapElement(text: String?, identifier: String?, role _: String?, match: String, index: Int) throws -> [String: Any] {
        answer("tapElement", "\(identifier ?? text ?? "-") \(match) \(index)")
    }

    func waitForElement(text: String?, identifier: String?, role _: String?, match: String, index: Int, appear: Bool, timeout: Double, interval: Double) throws -> [String: Any] {
        _ = answer("waitForElement", "\(identifier ?? text ?? "-") \(match) \(index) appear=\(appear) \(timeout)s every \(interval)s")
        return waitAnswer
    }

    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, seconds: Double) throws -> [String: Any] {
        answer("swipe", "\(x1),\(y1)->\(x2),\(y2) \(seconds)")
    }

    func typeText(_ text: String, delayMS _: Double) throws -> [String: Any] {
        answer("typeText", text)
    }

    func pressButton(_ name: String) throws -> [String: Any] {
        _ = answer("pressButton", name); return name == "wake" ? wakeResponse : ["button": name]
    }

    func frontmostApp() -> [String: Any] {
        let fixture = answer("frontmostApp"); return next(&frontmostAnswers) ?? fixture
    }

    func lockState() -> [String: Any] {
        lockStateResponse ?? answer("lockState")
    }

    func screenInfo() -> [String: Any] {
        answer("screenInfo")
    }

    func runningApps() throws -> [String: Any] {
        answer("runningApps")
    }

    func processes() throws -> [String: Any] {
        answer("processes")
    }

    func respring() throws -> [String: Any] {
        answer("respring")
    }

    func installedApps() throws -> [String: Any] {
        var raw = answer("installedApps")
        if let appsRoot, let apps = raw["apps"] as? [[String: Any]] {
            raw["apps"] = apps.map { app in
                var app = app
                if let path = app["bundle_path"] as? String {
                    app["bundle_path"] = appsRoot.appendingPathComponent((path as NSString).lastPathComponent).path
                }
                return app
            }
        }
        return raw
    }
}

final class DiagnosticsTests: XCTestCase {
    func testCrashListPathBoundsAndTextDecoding() throws {
        let icli = try FixtureIcli()
        let diagnostics = Diagnostics(icli: icli)
        XCTAssertEqual(try diagnostics.listCrashReports(CrashReportListRequest(processName: "springboard", limit: 1)).map(\.name), ["SpringBoard-2026-10-17-101500.ips"])
        XCTAssertEqual(try diagnostics.listCrashReports(CrashReportListRequest()).count, 3)
        XCTAssertThrowsError(try diagnostics.listCrashReports(CrashReportListRequest(limit: 0)))
        XCTAssertThrowsError(try diagnostics.listCrashReports(CrashReportListRequest(bundleIdentifier: "../x")))

        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).ips")
        try Data("{}".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        for bad in [outside.path, "/etc/passwd", "/var/mobile/Library/Logs/CrashReporter/../../../../etc/hosts", "a\0b.ips"] {
            XCTAssertThrowsError(try diagnostics.readCrashReport(path: bad)) {
                guard case DiagnosticsError.invalidParameter = $0 else { return XCTFail("\($0)") }
            }
        }
        XCTAssertThrowsError(try diagnostics.readCrashReport(path: outside.path, maxBytes: 0))

        let cut = Diagnostics.decodeCrashText(["path": "/x.ips", "content": "ab", "size": 8, "truncated": true])
        XCTAssertTrue((cut.text, cut.truncated, cut.size) == ("ab", true, 8))
        let whole = Diagnostics.decodeCrashText(["path": "/x.ips", "content": "ab😀cd", "size": 8, "truncated": false])
        XCTAssertTrue((whole.text, whole.truncated) == ("ab😀cd", false))
    }

    func testScreenshotAndUITreeDecode() throws {
        let icli = try FixtureIcli()
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
        icli.screenshotResponse = ["data": bytes.base64EncodedString(), "width": 390, "height": 844]
        let shot = try Diagnostics(icli: icli).screenshot()
        XCTAssertTrue((shot.jpeg, shot.width) == (bytes, 390))

        for bad in [["data": Data(count: Screenshot.maximumBytes + 1).base64EncodedString()], ["path": "/tmp/x.jpg"]] as [[String: Any]] {
            icli.screenshotResponse = bad
            XCTAssertThrowsError(try Diagnostics(icli: icli).screenshot())
        }

        let tree = try Diagnostics(icli: FixtureIcli()).uiTree()
        XCTAssertTrue((tree.pid, tree.truncated) == (800, true))
        XCTAssertEqual(tree.elements.map(\.label), ["Hello World", "OK", "Volume"])
        XCTAssertEqual(tree.elements[1].identifier, "hello.ok")
        XCTAssertEqual(tree.elements[1].tapPoint, UIPoint(x: 190, y: 382))
        XCTAssertEqual(tree.elements[1].frame, UIRect(x: 40, y: 360, width: 300, height: 44))
        XCTAssertEqual(tree.elements[2].value, "0.5")
    }

    func testActionsValidationWaitAndTypedReadback() throws {
        let icli = try FixtureIcli()
        var diagnostics = Diagnostics(icli: icli)
        diagnostics.settleInterval = 0
        try diagnostics.perform(.tap(UIPoint(x: 10, y: 20)))
        try diagnostics.perform(.tapElement(UIElementSelector(identifier: "hello.ok", match: .exact)))
        try diagnostics.perform(.swipe(from: UIPoint(x: 1, y: 2), to: UIPoint(x: 3, y: 4), seconds: 0.3))
        try diagnostics.perform(.type(text: "hi", delayMilliseconds: 30))
        XCTAssertNil(try diagnostics.perform(.press(.home)))
        try diagnostics.perform(.press(.lock))
        XCTAssertEqual(icli.calls.filter { !$0.hasPrefix("lockState") && $0 != "frontmostApp" }, [
            "tap 10.0,20.0", "waitForElement hello.ok exact 0 appear=true 3.0s every 0.3s",
            "tapElement hello.ok exact 0", "swipe 1.0,2.0->3.0,4.0 0.3",
            "uiElements max=2000", "typeText hi", "uiElements max=2000", "uiElements max=2000",
            "pressButton home", "pressButton power",
        ])

        for bad in [
            DeviceUIAction.tap(UIPoint(x: -1, y: 0)), .tap(UIPoint(x: .infinity, y: 0)),
            .tapElement(UIElementSelector()), .tapElement(UIElementSelector(text: "x", index: 101)),
            .swipe(from: UIPoint(x: 0, y: 0), to: UIPoint(x: 1, y: 1), seconds: 10),
            .type(text: "", delayMilliseconds: 0), .type(text: String(repeating: "a", count: 4097), delayMilliseconds: 0),
            .type(text: "a", delayMilliseconds: 501),
        ] {
            XCTAssertThrowsError(try diagnostics.perform(bad), "\(bad)")
        }

        icli.waitAnswer = ["found": false]
        XCTAssertThrowsError(try diagnostics.perform(.tapElement(UIElementSelector(text: "Rename")))) {
            XCTAssertEqual($0 as? DiagnosticsError, .failed("element \"Rename\" did not appear within 3 s; read the UI tree again"))
        }

        func tree(_ field: String, pid: Int = 800) -> [String: Any] {
            ["pid": pid, "elements": [["label": "Name", "value": field, "visible": true], ["label": "Vol", "value": 0.5, "visible": true]]]
        }
        icli.elementAnswers = [tree(""), tree("Hello wrd")]
        XCTAssertEqual(try diagnostics.perform(.type(text: "Hello world", delayMilliseconds: 30))?.typed, TypedText(matches: false, fieldValues: ["Hello wrd"]))
        icli.elementAnswers = [tree(""), tree("Hello wor"), tree("Hello world")]
        XCTAssertEqual(try diagnostics.perform(.type(text: "Hello world", delayMilliseconds: 30))?.typed?.matches, true)
        icli.elementAnswers = [tree(""), tree("Hello world", pid: 900)]
        XCTAssertNil(try diagnostics.perform(.type(text: "Hello world", delayMilliseconds: 30)))

        XCTAssertEqual(TypedText(typed: "b", before: ["x", "", "x", "0.5"], after: ["0.5", "x", "xb", "x"]), TypedText(matches: true, fieldValues: ["xb"]))
        XCTAssertEqual(TypedText(typed: "a", before: ["a"], after: ["a"]), TypedText(matches: false, fieldValues: []))
        let long = String(repeating: "a", count: TypedText.maximumValueCharacters + 5)
        let capped = TypedText(typed: "a", before: [], after: (0 ... TypedText.maximumValues).map { "\($0)\(long)" })
        XCTAssertTrue((capped.fieldValues.count, capped.fieldValues.first?.count) == (TypedText.maximumValues, TypedText.maximumValueCharacters))
    }

    func testForegroundSettleAndLockStateRules() throws {
        let icli = try FixtureIcli()
        let unverified: [String: Any] = ["bundle_id": "com.apple.springboard", "verified": false, "source": "unavailable"]
        let apelin: [String: Any] = ["bundle_id": "wiki.qaq.apelin", "verified": true, "source": "runningboard"]
        let fila: [String: Any] = ["bundle_id": "wiki.qaq.fila", "verified": true, "source": "runningboard"]
        icli.frontmostAnswers = [unverified, fila, unverified, apelin, apelin]
        var diagnostics = Diagnostics(icli: icli)
        diagnostics.settleInterval = 0
        XCTAssertEqual(try diagnostics.uiTree().pid, 800)
        XCTAssertEqual(icli.calls.filter { $0 == "frontmostApp" || $0.hasPrefix("uiElements") }, Array(repeating: "frontmostApp", count: 5) + ["uiElements max=250"])

        icli.frontmostAnswers = [apelin, apelin, fila, fila]
        XCTAssertEqual(diagnostics.settledForegroundApp(expecting: "wiki.qaq.fila").bundleIdentifier, "wiki.qaq.fila")
        icli.frontmostAnswers = [unverified]
        diagnostics.settleTimeout = 0.05
        diagnostics.settleInterval = 0.01
        XCTAssertThrowsError(try diagnostics.uiTree())
        XCTAssertFalse(diagnostics.settledForegroundApp().verified)

        for (state, expectedScreenOff) in [(["locked": true, "screen_off": false], false), (["locked": true, "screen_off": true], true), (["locked": false, "screen_off": true], true)] {
            icli.lockStateResponse = state
            XCTAssertThrowsError(try diagnostics.perform(.press(.home))) {
                XCTAssertEqual($0 as? DiagnosticsError, .locked(screenOff: expectedScreenOff))
            }
        }
        let dark = DiagnosticsError.locked(screenOff: true).localizedDescription
        let locked = DiagnosticsError.locked(screenOff: false).localizedDescription
        XCTAssertTrue(dark.hasPrefix("The screen is off.") && dark.contains("wake button") && dark.contains("the user unlocks it"))
        XCTAssertTrue(locked.hasPrefix("The device is locked.") && locked.contains("wake button") && locked.contains("the user unlocks it"))

        icli.lockStateResponse = ["locked": true, "screen_off": true]
        icli.wakeResponse = ["button": "wake", "locked": true, "screen_off": false]
        XCTAssertEqual(try diagnostics.perform(.press(.wake))?.lock, LockState(locked: true, screenOff: false))
    }

    func testAppsProcessesAndInstalledBundles() throws {
        let icli = try FixtureIcli()
        let diagnostics = Diagnostics(icli: icli)
        XCTAssertEqual(diagnostics.foregroundApp(), ForegroundApp(bundleIdentifier: "com.apple.springboard", verified: true, source: "runningboard"))
        XCTAssertEqual(Diagnostics.decodeForeground([:]).source, "unavailable")
        XCTAssertEqual(try diagnostics.runningApps().first?.bundleIdentifier, "wiki.qaq.apelin")
        XCTAssertEqual(try diagnostics.respring(), RespringResult(method: "frontboard_relaunch", previousPID: 800, pid: 1200))

        let rows = try diagnostics.processes()
        XCTAssertEqual(rows.map(\.pid), [800, 812, 901])
        XCTAssertEqual(rows.filter { $0.runs("springboard") }.map(\.pid), [800])
        XCTAssertTrue(rows.filter { $0.runs("Board") }.isEmpty)
        XCTAssertEqual(rows.filter { $0.runs("com.apple.WebKit.WebContent") }.map(\.pid), [901])
        XCTAssertTrue(rows.filter { $0.runs("com.apple.WebKi") }.isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-apps-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("Apelin.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue((["CFBundleIdentifier": "wiki.qaq.apelin", "CFBundleExecutable": "Apelin"] as NSDictionary).write(to: bundle.appendingPathComponent("Info.plist"), atomically: true))
        icli.appsRoot = root
        XCTAssertEqual(try diagnostics.installedAppExecutable(bundleIdentifier: "wiki.qaq.apelin"), "Apelin")
        XCTAssertNil(try diagnostics.installedAppExecutable(bundleIdentifier: "com.example.missing"))
    }
}
