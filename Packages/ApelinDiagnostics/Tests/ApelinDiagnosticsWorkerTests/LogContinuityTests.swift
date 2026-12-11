import ApelinCore
import ApelinDiagnosticsCore
@testable import ApelinDiagnosticsWorker
@testable import ApelinLogReaderWorker
import ApelinProtocol
import Foundation
import XCTest

private final class TimelineIcli: IcliSurface, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [FakeSyslogStream] = []
    private var counter = 0
    private var stopped = false
    private(set) var filters: [IcliSyslogFilter] = []
    var interruptAfter: TimeInterval?

    func start(period: TimeInterval) {
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopped }) {
                lock.withLock {
                    counter += 1
                    let steady = LogEntry(date: Date(), process: "Steady", pid: 77, subsystem: "wiki.qaq.steady", category: "tick", level: .default, message: "line \(counter)")
                    let noise = LogEntry(date: Date(), process: "Noise", pid: 78, subsystem: "wiki.qaq.steadyish", category: "tick", level: .default, message: "noise \(counter)")
                    for stream in streams {
                        stream.offer(steady); stream.offer(noise)
                    }
                }
                Thread.sleep(forTimeInterval: period)
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true }
    }

    var stream: FakeSyslogStream? {
        lock.withLock { streams.last }
    }

    func openSyslogStream(filter: IcliSyslogFilter, seconds: Double, handler: @escaping @Sendable (LogEntry) -> Bool, onEnd: @escaping @Sendable (String) -> Void) throws -> any IcliSyslogStream {
        let stream = FakeSyslogStream(seconds: seconds, handler: handler, onEnd: onEnd)
        lock.withLock { filters.append(filter); streams.append(stream) }
        if let interruptAfter {
            DispatchQueue.global().asyncAfter(deadline: .now() + interruptAfter) { stream.end("interrupted") }
        }
        return stream
    }
}

final class LogContinuityTests: XCTestCase {
    private func runStream(_ icli: TimelineIcli, filter: ApelinProtocol.LogFilter) throws -> Events {
        let events = Events()
        try LogStreamPump(source: Diagnostics(icli: icli)).start(LogStreamRequest(filter: filter), taskID: TaskID("s"), emit: { events.emit($0, $1) }, finish: { events.finish($0, $1) })
        XCTAssertEqual(events.done.wait(timeout: .now() + (filter.windowSeconds ?? 30) + 10), .success)
        return events
    }

    func testContinuityCancelLimitAndInterrupts() throws {
        let icli = TimelineIcli()
        icli.start(period: 0.01)
        defer { icli.stop() }

        let events = try runStream(icli, filter: ApelinProtocol.LogFilter(subsystem: "wiki.qaq.steady", limit: 5000, windowSeconds: 2))
        XCTAssertEqual(events.end?.0, .succeeded)
        let expected = try XCTUnwrap(icli.stream).heardEntries.filter { $0.subsystem == "wiki.qaq.steady" }.map(\.message)
        XCTAssertGreaterThan(expected.count, 10)
        XCTAssertEqual(events.messages, Array(expected.prefix(events.messages.count)))
        XCTAssertLessThanOrEqual(expected.count - events.messages.count, 1)
        XCTAssertEqual(icli.filters.first?.subsystem, "wiki.qaq.steady")
        XCTAssertFalse(events.items.contains { $0.0 == "truncated" })

        let limited = try runStream(icli, filter: ApelinProtocol.LogFilter(limit: 20, windowSeconds: 30))
        XCTAssertTrue((limited.messages.count, limited.items.last?.0) == (20, "truncated"))
        XCTAssertNil(limited.items.last?.1?["reason"])

        let pump = LogStreamPump(source: Diagnostics(icli: icli))
        let cancelled = Events()
        try pump.start(LogStreamRequest(filter: ApelinProtocol.LogFilter(windowSeconds: 30)), taskID: TaskID("c"), emit: { cancelled.emit($0, $1) }, finish: { cancelled.finish($0, $1) })
        Thread.sleep(forTimeInterval: 0.2)
        let asked = Date()
        pump.cancel(TaskID("c"))
        XCTAssertEqual(cancelled.done.wait(timeout: .now() + 5), .success)
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1)
        XCTAssertEqual(cancelled.end?.0, .cancelled)
        XCTAssertEqual(icli.stream?.isFinished, true)

        let denied = TimelineIcli(); denied.interruptAfter = 0.05
        XCTAssertThrowsError(try LogStreamPump(source: Diagnostics(icli: denied)).start(LogStreamRequest(filter: ApelinProtocol.LogFilter(windowSeconds: 5)), taskID: TaskID("d"), emit: { _, _ in }, finish: { _, _ in })) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .denied)
        }

        let cut = TimelineIcli(); cut.interruptAfter = 1.3; cut.start(period: 0.01); defer { cut.stop() }
        let dropped = try runStream(cut, filter: ApelinProtocol.LogFilter(windowSeconds: 10))
        XCTAssertGreaterThan(dropped.messages.count, 0)
        XCTAssertTrue((dropped.items.last?.0, dropped.items.last?.1?["reason"]?.stringValue) == ("truncated", "source"))
    }
}
