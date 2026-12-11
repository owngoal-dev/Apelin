import ApelinDiagnosticsCore
@testable import ApelinDiagnosticsWorker
import XCTest

private struct FakeLogs: LiveLogSource {
    var entries: [LogEntry]
    var error: DiagnosticsError?
    var dropped = false

    func listen(_: LogFilter, until deadline: Date, deliver: @escaping @Sendable (LogEntry) -> Bool) throws -> LiveLogListener {
        if let error {
            throw error
        }
        let listener = LiveLogListener(deadline: deadline, deliver: deliver)
        for entry in entries where !listener.offer(entry) {
            break
        }
        if dropped {
            listener.markDropped()
            listener.finish()
        }
        return listener
    }
}

private final class FakeProcesses: ProcessListSource, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[ProcessRow]]
    private(set) var looks = 0
    var failure: DiagnosticsError?
    var answeredLooks = 0

    init(_ answers: [[ProcessRow]]) {
        self.answers = answers
    }

    func processes() throws -> [ProcessRow] {
        try lock.withLock {
            if let failure, looks >= answeredLooks {
                throw failure
            }
            looks += 1
            return answers.count > 1 ? answers.removeFirst() : answers.first ?? []
        }
    }
}

final class ConfirmLoadedTests: XCTestCase {
    private let springBoard = FilterTarget(bundleIdentifier: "com.apple.springboard", executableName: "SpringBoard")

    func testInjectionFilterMatrix() throws {
        let settings = FilterTarget(bundleIdentifier: "com.apple.Preferences", executableName: "Preferences")
        let backboardd = FilterTarget(bundleIdentifier: nil, executableName: "backboardd")
        let cases: [(String, FilterTarget, FilterMatch.Verdict)] = [
            (#"{ Filter = { Bundles = ( "com.apple.springboard" ); }; }"#, springBoard, .matches),
            (#"{ Filter = { Bundles = ( "com.apple.springboard" ); }; }"#, settings, .doesNotMatch),
            (#"{ Filter = { Bundles = ( "com.apple.UIKit" ); }; }"#, springBoard, .undetermined),
            (#"{ Filter = { Bundles = ( "com.apple.springboard" ); Executables = ( "backboardd" ); }; }"#, springBoard, .doesNotMatch),
            (#"{ Filter = { Mode = Any; Bundles = ( "com.apple.springboard" ); Executables = ( "backboardd" ); }; }"#, springBoard, .matches),
            (#"{ Filter = { Mode = Any; Bundles = ( "com.apple.springboard" ); Executables = ( "backboardd" ); }; }"#, backboardd, .matches),
            (#"{ Filter = { Classes = ( "SBIconController" ); }; }"#, springBoard, .undetermined),
            (#"{ Filter = { Mode = Any; Classes = ( "X" ); Executables = ( "SpringBoard" ); }; }"#, springBoard, .matches),
            ("{ }", springBoard, .matches),
            ("{ Filter = { }; }", springBoard, .matches),
            ("{ Filter = { Mode = Any; }; }", springBoard, .doesNotMatch),
            (#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Filter</key><dict><key>Executables</key><array><string>SpringBoard</string></array></dict></dict></plist>"#, springBoard, .matches),
        ]
        for (plist, target, expected) in cases {
            XCTAssertEqual(try InjectionFilter(data: Data(plist.utf8)).evaluate(for: target).verdict, expected, plist)
        }

        let ranged = try InjectionFilter(data: Data(#"{ Filter = { Bundles = ( "com.apple.springboard" ); CoreFoundationVersion = ( 1900, 2000 ); }; }"#.utf8))
        XCTAssertEqual(ranged.evaluate(for: springBoard).verdict, .undetermined)
        XCTAssertEqual(ranged.evaluate(for: FilterTarget(bundleIdentifier: "com.apple.springboard", executableName: "SpringBoard", coreFoundationVersion: 1953.1)).verdict, .matches)
        XCTAssertEqual(ranged.evaluate(for: FilterTarget(bundleIdentifier: "com.apple.springboard", executableName: "SpringBoard", coreFoundationVersion: 2000)).verdict, .doesNotMatch)

        for bad in ["not a plist {{{", "( a, b )", "{ Filter = ( a ); }"] {
            XCTAssertThrowsError(try InjectionFilter(data: Data(bad.utf8)))
        }
        XCTAssertThrowsError(try InjectionFilter(data: Data(count: InjectionFilter.maximumBytes + 1)))
    }

    private func request(window: TimeInterval = 1) -> LoadConfirmationRequest {
        LoadConfirmationRequest(
            marker: "ApelinHello: loaded into",
            targetExecutable: "SpringBoard",
            targetBundleIdentifier: "com.apple.springboard",
            dylibPath: "/var/jb/Library/MobileSubstrate/DynamicLibraries/ApelinHello.dylib",
            filterPlist: Data(#"{ Filter = { Bundles = ( "com.apple.springboard" ); }; }"#.utf8),
            logWindow: window,
        )
    }

    private func line(_ process: String, _ pid: Int32, _ message: String) -> LogEntry {
        LogEntry(date: Date(), process: process, pid: pid, subsystem: "", category: "", level: .default, message: message)
    }

    private func row(_ pid: Int32, _ executable: String) -> ProcessRow {
        ProcessRow(pid: pid, name: String(executable.prefix(16)), executable: "/usr/libexec/\(executable)", bundleIdentifier: "")
    }

    func testConfirmLoadedMarkerFilterImageAndFailures() {
        final class Capture: @unchecked Sendable {
            let lock = NSLock()
            var triggered = false, stages: [ConfirmLoaded.Stage] = []
        }
        let capture = Capture()
        let ok = ConfirmLoaded(logs: FakeLogs(entries: [
            line("SpringBoardHelper", 801, "ApelinHello: loaded into SpringBoardHelper"),
            line("SpringBoard", 1200, "ApelinHello: loaded into SpringBoard"),
        ])).run(request(window: 600), trigger: { capture.lock.withLock { capture.triggered = true } }, stage: { s in capture.lock.withLock { capture.stages.append(s) } })
        XCTAssertTrue(capture.lock.withLock { capture.triggered })
        XCTAssertEqual(capture.lock.withLock { capture.stages }, [.listening, .trigger])
        XCTAssertTrue(ok.isLoaded)
        XCTAssertEqual(ok.marker, Evidence(status: .confirmed, detail: "Marker logged by pid 1200."))
        XCTAssertEqual(ok.filter.status, .confirmed)
        XCTAssertEqual(ok.image.status, .notRead)
        XCTAssertTrue(ok.image.detail.contains("on any iOS version"))
        XCTAssertNil(ok.image.detail.range(of: #"iOS \d"#, options: .regularExpression))

        struct Boom: Error {}
        var missReq = request()
        missReq.targetBundleIdentifier = "com.apple.Preferences"
        let miss = ConfirmLoaded(logs: FakeLogs(entries: [line("SpringBoard", 1200, "other")])).run(missReq) { throw Boom() }
        XCTAssertTrue((miss.isLoaded, miss.marker.status, miss.filter.status, miss.triggerFailure != nil) == (false, .absent, .absent, true))

        missReq.filterPlist = nil
        XCTAssertEqual(ConfirmLoaded(logs: FakeLogs(entries: [])).run(missReq).filter.status, .unavailable)
        XCTAssertEqual(ConfirmLoaded(logs: FakeLogs(entries: [], error: .unavailable("no"))).run(request()).marker.status, .unavailable)
        let dropped = ConfirmLoaded(logs: FakeLogs(entries: [], dropped: true)).run(request(window: 30))
        XCTAssertEqual(dropped.marker.status, .unavailable)
        XCTAssertTrue(dropped.marker.detail.hasPrefix("The system ended the log stream"))
    }

    func testProcessWatchAndStop() throws {
        let respring = FakeProcesses([[row(55, "SpringBoard")], [row(55, "SpringBoard")], [row(1200, "SpringBoard")]])
        let seen = try XCTUnwrap(ConfirmLoaded(logs: FakeLogs(entries: []), processes: respring, lookInterval: 0.05).run(request(window: 0.4)).process)
        XCTAssertTrue((seen.status, seen.runningAtStart, seen.startedDuring) == (.confirmed, [55], [1200]))
        XCTAssertGreaterThan(respring.looks, 2)

        var daemon = request(window: 0.4)
        daemon.targetExecutable = "dtremotedisplayd"
        let absent = ConfirmLoaded(logs: FakeLogs(entries: []), processes: FakeProcesses([[row(55, "SpringBoard")]]), lookInterval: 0.05).run(daemon).process
        XCTAssertEqual(absent?.status, .absent)

        let fromMarker = ConfirmLoaded(logs: FakeLogs(entries: [line("SpringBoard", 1300, "ApelinHello: loaded into SpringBoard")]), processes: FakeProcesses([[]])).run(request(window: 600))
        XCTAssertEqual(fromMarker.process?.startedDuring, [1300])

        let broken = FakeProcesses([[row(55, "SpringBoard")]]); broken.failure = .unavailable("sysctl refused")
        let unavail = ConfirmLoaded(logs: FakeLogs(entries: [line("SpringBoard", 1200, "ApelinHello: loaded into SpringBoard")]), processes: broken).run(request())
        XCTAssertTrue((unavail.isLoaded, unavail.process?.status) == (true, .unavailable))

        let flaky = FakeProcesses([[row(55, "SpringBoard")]]); flaky.failure = .unavailable("sysctl refused"); flaky.answeredLooks = 1
        XCTAssertTrue(ConfirmLoaded(logs: FakeLogs(entries: []), processes: flaky, lookInterval: 0.05).run(daemon).process?.detail.contains("of those looks could not read") == true)

        final class Flag: @unchecked Sendable {
            let lock = NSLock()
            var hit = false
        }
        let stop = LoadCheckStop(); stop.stop()
        let flag = Flag()
        let started = Date()
        _ = ConfirmLoaded(logs: FakeLogs(entries: [])).run(request(window: 600), trigger: { flag.lock.withLock { flag.hit = true } }, stop: stop)
        XCTAssertFalse(flag.lock.withLock { flag.hit })
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        let mid = LoadCheckStop()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { mid.stop() }
        let begun = Date()
        _ = ConfirmLoaded(logs: FakeLogs(entries: [])).run(request(window: 600), stop: mid)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 2)
    }
}
