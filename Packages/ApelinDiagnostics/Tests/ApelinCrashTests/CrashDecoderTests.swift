// Ported from Xrash (XrashKit/Tests/XrashReportTests/*, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

@testable import ApelinCrash
import XCTest

final class CrashDecoderTests: XCTestCase {
    private func fixtureData(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("Fixtures").appendingPathComponent(name)
        return try Data(contentsOf: url)
    }

    private func decode(_ name: String) throws -> CrashReport? {
        try ReportDecoder.decode(fixtureData(name), fileName: name)
    }

    func testFileNameSummaryTable() throws {
        let cases: [(String, String)] = [
            ("Fila-2026-09-08-191717.ips.synced", "Fila"),
            ("Analytics-Census-2026-09-15-143550.ips.ca.synced", "Analytics-Census"),
            ("panic-full-2026-09-06-184838.0002.ips.synced", "panic-full"),
            ("JetsamEvent-2026-09-10-101010.ips", "JetsamEvent"),
            ("ExcUserFault_Foo-2026-09-10-101010.ips", "ExcUserFault_Foo"),
            ("Foo.cpu_resource-2026-09-10-101010.ips", "Foo"),
            ("stacks-2026-09-10-101010.ips", "stacks"),
            ("Crasher_2019-01-02-123456_iPhone.crash", "Crasher"),
            ("SiriSearchFeedback-2026-09-05-133708.000.ips.synced", "SiriSearchFeedback"),
            ("spotlight_heartbeat_last.log", "spotlight_heartbeat_last"),
            ("launchd-1789883447.990538-1-2026-09-20-135048.ips", "launchd"),
            ("jailbreakd-178988300887279-891-2026-09-20-134328.ips", "jailbreakd"),
        ]
        for (fileName, expected) in cases {
            XCTAssertEqual(ReportFileName(fileName).processName, expected, fileName)
        }
        let date = try XCTUnwrap(ReportFileName("Fila-2026-09-08-191717.ips").date)
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second], [2026, 9, 8, 19, 17, 17])

        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let fallback = ReportDecoder.summary(path: "/tmp/spotlight_heartbeat_last.log", modified: modified)
        XCTAssertEqual(fallback.date, modified)
        XCTAssertEqual(fallback.processName, "spotlight_heartbeat_last")
    }

    func testDecodeIPSCrashesAndNonCrashes() throws {
        let fila = try XCTUnwrap(decode("Fila-2026-09-08-191717.ips"))
        XCTAssertEqual(fila.processName, "Fila")
        XCTAssertEqual(fila.exceptionType, "EXC_CRASH")
        XCTAssertEqual(fila.faultingThreadIndex, 0)
        XCTAssertEqual(fila.threads.count, 3)
        XCTAssertTrue(fila.threads[0].isTriggered)

        let frame = fila.threads[0].frames[0]
        XCTAssertEqual(frame.imageIndex, 4)
        XCTAssertEqual(frame.imageOffset, 45520)
        XCTAssertEqual(frame.address, fila.images[4].base + 45520)
        XCTAssertEqual(frame.symbol, "__pthread_kill")
        XCTAssertEqual(frame.symbolSource, .report)
        XCTAssertNil(fila.lastExceptionBacktrace[4].symbol)
        XCTAssertEqual(fila.images.count, 15)
        XCTAssertEqual(fila.images[4].uuid, "18665B3F-6D51-33AB-B9E9-63062200EC42")
        XCTAssertEqual(fila.images[13].name, "")

        let sudo = try XCTUnwrap(decode("sudo-2026-09-07-201248.ips.synced"))
        XCTAssertEqual(sudo.threads[0].frames.last?.symbol, "start")

        for nonCrash in [
            "JetsamEvent-2026-09-10-101010.ips",
            "panic-full-2026-09-06-184838.0002.ips.synced",
            "SiriSearchFeedback-2026-09-04-032224.ips.synced",
            "Analytics-Census-2026-09-15-143550.ips.ca.synced",
            "Relaxin-2026-09-18-173715.ips",
        ] {
            XCTAssertNil(try decode(nonCrash), nonCrash)
        }
        XCTAssertNil(try ReportDecoder.decode(Data("hello, not a report".utf8), fileName: "x.log"))
    }

    func testDecodeLegacyCrashAndEdgeCases() throws {
        let crash = try XCTUnwrap(decode("Crasher_2019-01-02-123456_iPhone.crash"))
        XCTAssertEqual(crash.processName, "Crasher")
        XCTAssertEqual(crash.exceptionType, "EXC_BAD_ACCESS")
        XCTAssertEqual(crash.faultingThreadIndex, 0)
        XCTAssertEqual(crash.threads.count, 2)
        let top = crash.threads[0].frames[0]
        XCTAssertEqual(top.imageIndex, 0)
        XCTAssertEqual(top.address, 0x1_0008_8410)
        XCTAssertEqual(top.imageOffset, 0x8410)
        XCTAssertEqual(top.symbol, "-[RootViewController tapped:]")
        XCTAssertEqual(top.symbolLocation, 84)
        XCTAssertNil(crash.threads[0].frames[2].symbol)
        XCTAssertEqual(crash.threads[0].frames[2].imageOffset, 16644)
        XCTAssertEqual(crash.images.count, 4)
        XCTAssertEqual(crash.images[0].uuid, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(crash.images[0].size, 0x28000)

        let marked = """
        Process:         Crasher [412]
        Exception Type:  EXC_BAD_ACCESS (SIGSEGV)
        Thread 0:
        0   Crasher   0x0000000100088410 main + 4
        Thread 1 Crashed:
        0   Crasher   0x0000000100088420 boom + 8
        """
        XCTAssertEqual(try ReportDecoder.decode(Data(marked.utf8), fileName: "Crasher.crash")?.faultingThreadIndex, 1)

        let badIndex = "Process: Crasher [1]\nTriggered by Thread: 9\nThread 0:\n0 Crasher 0x1000 main + 4"
        XCTAssertNil(try ReportDecoder.decode(Data(badIndex.utf8), fileName: "Crasher.crash")?.faultingThreadIndex)

        // 200 KB space run would go quadratic in naive regexes; must be skipped quickly.
        let hostile = "Process: a\(String(repeating: " ", count: 200_000))b [1]\nException Type: EXC_CRASH\nThread 0 Crashed:\n0 Crasher 0x1000 main + 4"
        let start = Date()
        XCTAssertEqual(try ReportDecoder.decode(Data(hostile.utf8), fileName: "Crasher.crash")?.faultingThreadIndex, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testDecodeBasebinExceptionAndSignal() throws {
        let exc = try XCTUnwrap(decode("launchd-1789883447.990538-1-2026-09-20-135048.ips"))
        XCTAssertEqual(exc.processName, "launchd")
        XCTAssertEqual(exc.processPath, "/sbin/launchd")
        XCTAssertEqual(exc.exceptionType, "EXC_BAD_ACCESS")
        let excThread = try XCTUnwrap(exc.faultingThread)
        XCTAssertEqual(excThread.frames.count, 6)
        XCTAssertEqual(excThread.frames[0].symbol, "crashreporter_test_bad_access")
        XCTAssertEqual(excThread.frames[0].symbolLocation, 0x2C)
        XCTAssertEqual(exc.images.image(for: excThread.frames[0])?.name, "libjailbreak.dylib")
        XCTAssertEqual(excThread.frames[0].imageOffset, 0x2BBBC)
        XCTAssertNil(excThread.frames[3].symbol)

        let sig = try XCTUnwrap(decode("launchd-178988300887279-1-2026-09-20-134328.ips"))
        XCTAssertEqual(sig.exceptionType, "SIGABRT")
        let sigThread = try XCTUnwrap(sig.faultingThread)
        XCTAssertEqual(sigThread.frames.map(\.address), [0x1_EBED_81DC, 0x2_2551_3C1C])
        XCTAssertEqual(sig.images.image(for: sigThread.frames[0])?.name, "libsystem_kernel.dylib")
        XCTAssertEqual(sig.images.image(for: sigThread.frames[1])?.name, "libsystem_blocks.dylib")
    }

    func testUntrustedInputAndSafety() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"{"base": -1, "wide": 18446726482597246976, "size": 4096, "half": 40.5}"#.utf8)) as? [String: Any])
        XCTAssertNil(json.uint64("base"))
        XCTAssertEqual(json.uint64("wide"), 18_446_726_482_597_246_976)
        XCTAssertEqual(json.uint64("size"), 4096)
        XCTAssertEqual(json.uint64("half"), 40)

        for unreadable in [Data(), Data("   \n\n ".utf8), Data([0, 1, 2, 3, 0, 0xFF])] {
            XCTAssertThrowsError(try ReportDecoder.decode(unreadable, fileName: "x.ips")) {
                XCTAssertEqual($0 as? ReportDecodingError, .unreadable)
            }
        }
        let data = try fixtureData("Fila-2026-09-08-191717.ips")
        for cut in stride(from: 0, to: data.count, by: max(1, data.count / 400)) {
            _ = try? ReportDecoder.decode(data.prefix(cut), fileName: "Fila.ips")
        }
        var corrupted = data
        for offset in stride(from: 0, to: corrupted.count, by: 97) {
            corrupted[corrupted.startIndex + offset] = UInt8(ascii: "}")
        }
        _ = try? ReportDecoder.decode(corrupted, fileName: "Fila.ips")
    }
}
