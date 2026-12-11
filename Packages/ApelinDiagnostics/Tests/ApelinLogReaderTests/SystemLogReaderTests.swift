import ApelinDiagnosticsCore
@testable import ApelinLogReader
import os
import XCTest

final class SystemLogReaderTests: XCTestCase {
    func testFilterValidationAndMatching() {
        for bad in [
            LogFilter(duration: 0), LogFilter(duration: 61), LogFilter(duration: .nan),
            LogFilter(maxEntries: 0), LogFilter(maxEntries: 5001),
            LogFilter(subsystem: ""), LogFilter(messageContains: "a\0b"),
            LogFilter(process: String(repeating: "x", count: 257)),
        ] {
            XCTAssertThrowsError(try bad.validate())
        }
        XCTAssertThrowsError(try SystemLogReader().listen(LogFilter(subsystem: ""), until: .now) { _ in true })

        let entry = LogEntry(
            date: Date(timeIntervalSince1970: 100),
            process: "SpringBoard",
            pid: 800,
            subsystem: "wiki.qaq.apelin.hello",
            category: "ui",
            level: .default,
            message: "ApelinHello: loaded into SpringBoard",
        )
        XCTAssertTrue(LogFilter(subsystem: "wiki.qaq.apelin").matches(entry))
        XCTAssertFalse(LogFilter(subsystem: "wiki.qaq.ape").matches(entry))
        XCTAssertTrue(LogFilter(process: "springboard").matches(entry))
        XCTAssertFalse(LogFilter(process: "Spring").matches(entry))
        XCTAssertFalse(LogFilter(messageContains: "apelinhello").matches(entry))
        XCTAssertFalse(LogFilter(minimumLevel: .error).matches(entry))
        XCTAssertTrue(LogFilter(minimumLevel: .info).matches(entry))
        XCTAssertFalse(LogFilter(since: Date(timeIntervalSince1970: 101)).matches(entry))
    }

    func testLogTypesMapToLevels() {
        let cases: [(UInt8, LogLevel)] = [(0x00, .default), (0x01, .info), (0x02, .debug), (0x10, .error), (0x11, .fault), (0x42, .default)]
        for (raw, expected) in cases {
            XCTAssertEqual(LogLevel(logType: raw), expected)
        }
    }

    func testAListenIsOneStreamForItsWholeWindow() throws {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var items: [String] = []
            func append(_ s: String) {
                lock.withLock { items.append(s) }
            }

            var all: [String] {
                lock.withLock { items }
            }
        }
        let marker = "apelin-log-listen-test-\(UUID().uuidString)"
        let logger = Logger(subsystem: "wiki.qaq.apelin.tests", category: "listen")
        let received = Box()
        let listener = try SystemLogReader().listen(LogFilter(subsystem: "wiki.qaq.apelin.tests", messageContains: marker), until: Date().addingTimeInterval(30)) { entry in
            received.append(entry.message)
            return true
        }
        Thread.sleep(forTimeInterval: 0.5)
        for index in 0 ..< 40 {
            logger.error("\(marker, privacy: .public) \(index, privacy: .public)")
            Thread.sleep(forTimeInterval: 0.06)
        }
        Thread.sleep(forTimeInterval: 1)
        listener.finish()
        XCTAssertFalse(try listener.wait())
        let messages = received.all
        try XCTSkipIf(messages.isEmpty, "diagnosticd delivered nothing to this process")
        XCTAssertEqual(messages, (0 ..< 40).map { "\(marker) \($0)" })
        logger.error("\(marker, privacy: .public) after")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(received.all.count, 40)
    }
}
