// Ported from Xrash (XrashKit/Tests/XrashSymbolsTests/*, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

@testable import ApelinCrash
import XCTest

final class CrashSymbolsTests: XCTestCase {
    private static let uuid = UUID(uuidString: "318825C4-F827-3443-831E-F5F983D15001")!
    private static let gammaStart: UInt64 = 0x2D0, betaStart: UInt64 = 0x2EC, alphaStart: UInt64 = 0x330
    private static let insideGamma: UInt64 = 0x2D8, gammaLine = 10
    private static let insideBeta: UInt64 = 0x2FC, betaLine = 18
    private static let insideStripped: UInt64 = 0x320, strippedLine = 14
    private static let insideAlpha: UInt64 = 0x340, alphaLine = 22

    private var fixtures: URL {
        Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
    }

    private var dylib: URL {
        fixtures.appendingPathComponent("fixture.dylib")
    }

    private var dsymBinary: URL {
        fixtures.appendingPathComponent("fixture.dylib.dSYM/Contents/Resources/DWARF/fixture.dylib")
    }

    func testMachOSliceSymbolTableAndBounds() throws {
        let dsymData = try Data(contentsOf: dsymBinary)
        let dylibData = try Data(contentsOf: dylib)
        let slices = try MachOSlice.slices(of: dsymData)
        XCTAssertEqual(slices.count, 1)
        XCTAssertEqual(slices[0].uuid, Self.uuid)
        XCTAssertEqual(slices[0].textVMAddress, 0)
        XCTAssertNotNil(MachOSlice.slice(of: dylibData, uuid: Self.uuid))
        XCTAssertNil(MachOSlice.slice(of: dylibData, uuid: UUID()))

        let dylibTable = try XCTUnwrap(MachOSlice.slice(of: dylibData, uuid: Self.uuid)).symbolTable()
        let beta = try XCTUnwrap(dylibTable.lookup(offset: Self.insideBeta))
        XCTAssertEqual(beta.name, "_beta")
        XCTAssertEqual(beta.startOffset, Self.betaStart)
        XCTAssertEqual(dylibTable.lookup(offset: Self.gammaStart)?.name, "_gamma")
        XCTAssertEqual(dylibTable.lookup(offset: Self.alphaStart)?.name, "_alpha")
        // LC_FUNCTION_STARTS prevents stripped function from wearing _beta's name; dSYM names it.
        XCTAssertNil(dylibTable.lookup(offset: Self.insideStripped))
        XCTAssertEqual(slices[0].symbolTable().lookup(offset: Self.insideStripped)?.name, "_stripped")
        for out in [UInt64(0), 0x4000, .max] {
            XCTAssertNil(dylibTable.lookup(offset: out))
        }

        // Non-zero startIndex Data slice.
        let padded = Data(repeating: 0xAB, count: 7) + dsymData
        let sliced = try XCTUnwrap(MachOSlice.slice(of: padded.dropFirst(7), uuid: Self.uuid))
        XCTAssertNotNil(sliced.section(segment: "__DWARF", name: "__debug_line"))
        XCTAssertNil(sliced.section(segment: "__DWARF", name: "__missing"))
        XCTAssertEqual(sliced.symbolTable().lookup(offset: Self.insideBeta)?.name, "_beta")

        for length in stride(from: 0, to: dsymData.count, by: 7) {
            for slice in (try? MachOSlice.slices(of: dsymData.prefix(length))) ?? [] {
                _ = slice.symbolTable()
                _ = slice.section(segment: "__DWARF", name: "__debug_line")
            }
        }
        var rng = SystemRandomNumberGenerator()
        for _ in 0 ..< 400 {
            var data = dsymData.prefix(4096)
            for _ in 0 ..< 8 {
                data[data.startIndex + Int.random(in: 4 ..< 2048, using: &rng)] = UInt8.random(in: 0 ... 255, using: &rng)
            }
            for slice in (try? MachOSlice.slices(of: data)) ?? [] {
                _ = slice.symbolTable()
            }
        }
        for garbage in [Data(), Data([0, 1, 2, 3, 4, 5, 6, 7]), Data(repeating: 0xAB, count: 4096)] {
            XCTAssertThrowsError(try MachOSlice.slices(of: garbage))
        }
    }

    func testDWARFLineTableV5AndV4() throws {
        let slice = try XCTUnwrap(MachOSlice.slice(of: Data(contentsOf: dsymBinary), uuid: Self.uuid))
        let debugLine = try XCTUnwrap(slice.section(segment: "__DWARF", name: "__debug_line"))
        let table = DWARFLineTable(
            debugLine: debugLine,
            debugLineStr: slice.section(segment: "__DWARF", name: "__debug_line_str"),
            debugStr: slice.section(segment: "__DWARF", name: "__debug_str"),
        )
        for (address, line) in [(Self.insideGamma, Self.gammaLine), (Self.insideBeta, Self.betaLine), (Self.insideStripped, Self.strippedLine), (Self.insideAlpha, Self.alphaLine)] {
            let location = try XCTUnwrap(table.lookup(address: address))
            XCTAssertEqual(location.line, line)
            XCTAssertTrue(location.file.hasSuffix("fixture.c"))
        }
        for out in [UInt64(0), 0x1000, .max] {
            XCTAssertNil(table.lookup(address: out))
        }

        for length in 0 ... debugLine.count {
            _ = DWARFLineTable(debugLine: debugLine.prefix(length)).lookup(address: Self.insideBeta)
        }
        var rng = SystemRandomNumberGenerator()
        for _ in 0 ..< 500 {
            var mutated = debugLine
            for _ in 0 ..< 4 {
                mutated[mutated.startIndex + Int.random(in: 0 ..< mutated.count, using: &rng)] = UInt8.random(in: 0 ... 255, using: &rng)
            }
            _ = DWARFLineTable(debugLine: mutated).lookup(address: Self.insideBeta)
        }

        // Hand-built DWARF v4 unit (1-based files; file 0 is unit's own file and returns nil).
        func dwarf4(setFile: UInt8?) -> Data {
            var header = Data([1, 1, 1, 0xFB, 14, 13, 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1])
            header.append(contentsOf: Array("src".utf8) + [0, 0] + Array("one.c".utf8) + [0, 1, 0, 0] + Array("two.c".utf8) + [0, 0, 0, 0, 0])
            var program = Data([0, 9, 2])
            withUnsafeBytes(of: UInt64(0x1000).littleEndian) { program.append(contentsOf: $0) }
            if let setFile {
                program.append(contentsOf: [4, setFile])
            }
            program.append(contentsOf: [3, 41, 1, 2, 0x10, 0, 1, 1])
            var unit = Data([4, 0])
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { unit.append(contentsOf: $0) }
            unit.append(header); unit.append(program)
            var section = Data()
            withUnsafeBytes(of: UInt32(unit.count).littleEndian) { section.append(contentsOf: $0) }
            section.append(unit)
            return section
        }
        let implied = DWARFLineTable(debugLine: dwarf4(setFile: nil))
        XCTAssertEqual(implied.lookup(address: 0x1008), .init(file: "src/one.c", line: 42))
        XCTAssertEqual(DWARFLineTable(debugLine: dwarf4(setFile: 2)).lookup(address: 0x1000), .init(file: "two.c", line: 42))
        XCTAssertNil(DWARFLineTable(debugLine: dwarf4(setFile: 0)).lookup(address: 0x1000))
        XCTAssertNil(implied.lookup(address: 0x1010))
    }

    func testDemangler() {
        XCTAssertTrue(Demangler.demangle("$s4main3fooyyF").contains("foo"))
        XCTAssertTrue(Demangler.demangle("_$s4main3fooyyF").contains("foo"))
        let cases: [(String, String)] = [
            ("_ZN3foo3barEv", "foo::bar()"), ("__ZN3foo3barEv", "foo::bar()"),
            ("_abort", "abort"), ("__mh_execute_header", "__mh_execute_header"),
            ("", ""), ("main", "main"), ("-[NSString length]", "-[NSString length]"), ("$s", "$s"), ("_Z", "Z"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(Demangler.demangle(input), expected, input)
        }
        let hostile = "_Z1f" + String(repeating: "P", count: 1_000_000) + "i"
        XCTAssertEqual(Demangler.demangle(hostile), hostile)
    }

    func testProjectDSYMsAndEndToEndSymbolication() throws {
        let dsyms = ProjectDSYMs(directories: [fixtures])
        XCTAssertEqual(dsyms.uuids, [Self.uuid.uuidString])
        XCTAssertEqual(dsyms.url(forUUID: Self.uuid.uuidString.lowercased())?.lastPathComponent, "fixture.dylib")
        XCTAssertTrue(dsyms.url(forUUID: Self.uuid.uuidString)?.path.contains(".dSYM/") == true)
        XCTAssertNil(dsyms.url(forUUID: UUID().uuidString))
        XCTAssertTrue(ProjectDSYMs(directories: [FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)]).uuids.isEmpty)

        let url = fixtures.appendingPathComponent("SpringBoard-2026-10-17-101500.ips")
        var crash = try XCTUnwrap(ReportDecoder.decode(Data(contentsOf: url), fileName: url.lastPathComponent))
        crash.lastExceptionBacktrace = [Frame(imageIndex: 1, imageOffset: Self.insideAlpha, address: crash.images[1].base + Self.insideAlpha)]

        let symbolicated = Symbolicator.symbolicate(crash, dsyms: dsyms)
        let frames = try XCTUnwrap(symbolicated.threads.first?.frames)
        XCTAssertEqual(frames[0].symbol, "beta")
        XCTAssertEqual(frames[0].symbolSource, .dsym)
        XCTAssertEqual(frames[0].symbolLocation, Self.insideBeta - Self.betaStart)
        XCTAssertEqual(frames[0].sourceLine, Self.betaLine)
        XCTAssertEqual(frames[0].sourceFile.map { ($0 as NSString).lastPathComponent }, "fixture.c")
        XCTAssertEqual(frames[1].symbol, "alpha")
        XCTAssertEqual(frames[1].sourceLine, Self.alphaLine)
        XCTAssertEqual(frames[2].symbol, "UIApplicationMain")
        XCTAssertEqual(frames[2].symbolSource, .report)
        XCTAssertEqual(symbolicated.lastExceptionBacktrace.first?.symbol, "alpha")
        XCTAssertEqual(symbolicated.lastExceptionBacktrace.first?.sourceLine, Self.alphaLine)
        XCTAssertEqual(symbolicated, Symbolicator.symbolicate(symbolicated, dsyms: dsyms))

        // Mismatched UUID and imageless frame are left alone; existing report symbols keep .report source.
        var mismatched = crash
        mismatched.images[1].uuid = UUID().uuidString
        mismatched.threads[0].frames.append(Frame(imageIndex: nil, imageOffset: 0, address: 0xDEAD))
        let untouched = Symbolicator.symbolicate(mismatched, dsyms: dsyms)
        XCTAssertNil(untouched.threads[0].frames[0].symbol)
        XCTAssertNil(untouched.threads[0].frames.last?.symbol)
    }
}
