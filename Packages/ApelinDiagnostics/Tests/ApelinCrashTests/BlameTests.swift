// Ported from Xrash (XrashKit/Tests/XrashBlameTests/BlameTests.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

@testable import ApelinCrash
import XCTest

final class BlameTests: XCTestCase {
    private let app = "/var/containers/Bundle/Application/00000000/Fila.app/Fila"
    private let tweak = "/var/jb/Library/MobileSubstrate/DynamicLibraries/Zebra.dylib"

    private func image(_ path: String, name: String? = nil, source: String? = "P") -> BinaryImage {
        BinaryImage(name: name ?? (path as NSString).lastPathComponent, path: path, uuid: "00000000-0000-0000-0000-000000000000", base: 0x10000, size: 0x4000, source: source)
    }

    private func crash(processPath: String? = nil, images: [BinaryImage], faulting: [Int?] = [], exception: [Int?] = []) -> CrashReport {
        let makeFrames: ([Int?]) -> [Frame] = { $0.map { Frame(imageIndex: $0, imageOffset: 0x200, address: 0x10200) } }
        return CrashReport(
            processName: "Fila",
            processPath: processPath ?? app,
            faultingThreadIndex: 0,
            threads: [ReportThread(index: 0, isTriggered: true, frames: makeFrames(faulting))],
            lastExceptionBacktrace: makeFrames(exception),
            images: images,
        )
    }

    func testFilteringRules() {
        let appleAndOwn = crash(
            images: [
                image("/usr/lib/libsystem_c.dylib"),
                image("/System/Library/Frameworks/UIKit.framework/UIKit", source: "S"),
                image("/var/containers/Bundle/Application/00000000/Fila.app/Frameworks/SnapKit.framework/SnapKit"),
            ],
            faulting: [0, 1, 2],
        )
        XCTAssertEqual(Blame.suspects(in: appleAndOwn), [])

        for blank in ["", " \n\t"] {
            let unknown = image(blank, source: "A")
            XCTAssertEqual(Blame.suspects(in: crash(processPath: "/usr/libexec/backboardd", images: [unknown])), [])
            XCTAssertEqual(Blame.suspects(in: crash(images: [unknown, image(tweak)], faulting: [0, 1], exception: [0])).map(\.id), [tweak])
        }
        let partial = crash(images: [image("", name: "Named.dylib"), image(tweak, name: "")], faulting: [0, 1])
        XCTAssertEqual(Blame.suspects(in: partial).map(\.id), [tweak, ""])

        let hook = "/cores/systemhook.dylib"
        XCTAssertEqual(Blame.suspects(in: crash(processPath: "/usr/libexec/backboardd", images: [image(hook)])), [])
        XCTAssertEqual(Blame.suspects(in: crash(processPath: "/usr/libexec/backboardd", images: [image(hook)], faulting: [0])).first?.id, hook)

        let bystander = "/var/jb/usr/lib/libbystander.dylib"
        XCTAssertEqual(Blame.suspects(in: crash(processPath: app, images: [image(bystander)])), [])
        XCTAssertEqual(Blame.suspects(in: crash(processPath: "/usr/libexec/backboardd", images: [image(bystander)])).first?.score, 10)
    }

    func testScoringAndRanking() throws {
        let top = try XCTUnwrap(Blame.suspects(in: crash(images: [image(tweak)], faulting: [0])).first)
        XCTAssertEqual(top.reasons, [.onFaultingStack, .injectedTweak])
        XCTAssertEqual(top.score, 100)
        XCTAssertEqual(top.imageName, "Zebra.dylib")

        let deep = crash(images: [image(tweak)], faulting: [Int?](repeating: nil, count: 10) + [0])
        XCTAssertEqual(Blame.suspects(in: deep).first?.score, 80)

        let exc = try XCTUnwrap(Blame.suspects(in: crash(images: [image("/var/jb/usr/lib/libthing.dylib")], exception: [0])).first)
        XCTAssertEqual(exc.reasons, [.inExceptionBacktrace, .thirdPartyImage])
        XCTAssertEqual(exc.score, 50)

        let ranked = crash(
            processPath: "/usr/libexec/backboardd",
            images: [image("/var/jb/usr/lib/libz.dylib"), image("/var/jb/usr/lib/liba.dylib"), image(tweak)],
            faulting: [2],
        )
        XCTAssertEqual(Blame.suspects(in: ranked).map(\.imageName), ["Zebra.dylib", "liba.dylib", "libz.dylib"])

        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil)?.appendingPathComponent("SpringBoard-2026-10-17-101500.ips"))
        let springBoard = try XCTUnwrap(ReportDecoder.decode(Data(contentsOf: url), fileName: url.lastPathComponent))
        XCTAssertEqual(Blame.suspects(in: springBoard).map(\.imageName), ["ApelinHello.dylib"])
    }
}
