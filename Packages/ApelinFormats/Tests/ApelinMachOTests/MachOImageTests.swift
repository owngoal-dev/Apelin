@testable import ApelinMachO
import Foundation
import Testing

struct MachOImageTests {
    static func fixture(_ name: String) throws -> String {
        try #require(Bundle.module.url(forResource: "binaries/\(name)", withExtension: nil)).path
    }

    @Test func `thin signed dylib`() throws {
        let image = try MachOImage(contentsOfFile: Self.fixture("ios-arm64.dylib"))
        #expect(!image.isUniversal)
        let slice = try #require(image.slices.first)
        #expect(image.slices.count == 1 && slice.architecture == "arm64" && slice.fileType == .dynamicLibrary)
        #expect(slice.isSixtyFourBit && !slice.isBigEndian && slice.offset == 0 && slice.isCodeSigned)
        #expect(slice.uuid == UUID(uuidString: "7ED9C56B-2EC0-3990-AAF7-B8801C595574"))
        #expect(slice.installName == "@rpath/ApelinFixture.dylib")
        #expect(slice.linkedLibraries == ["/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", "/usr/lib/libSystem.B.dylib"])
        #expect(try #require(try image.entitlementsDictionary(of: slice))["wiki.qaq.apelin.fixture"] as? Bool == true)

        let inspection = try image.inspect(slice)
        #expect(inspection.minimumOS == "16.0.0")
        #expect(inspection.runpaths == ["@loader_path/Frameworks"])
        #expect(inspection.segments.map(\.name) == ["__TEXT", "__DATA_CONST", "__LINKEDIT"])
        #expect(try #require(inspection.segments.first).sections.contains("__text"))
    }

    @Test func `fat executable and file vs data parity`() throws {
        let path = try Self.fixture("macos-fat")
        let image = try MachOImage(contentsOfFile: path)
        let fromData = try MachOImage(data: Data(contentsOf: URL(fileURLWithPath: path)))
        #expect(image.isUniversal && image.slices == fromData.slices)
        #expect(image.slices.map(\.architecture) == ["x86_64", "arm64"])
        #expect(image.slices.map(\.uuid) == [
            UUID(uuidString: "0CC81FA2-7A61-347B-AA43-6F7C2EA2722F"),
            UUID(uuidString: "51905831-E7CA-3458-8C26-609F70FB2DDA"),
        ])
        for slice in image.slices {
            #expect(slice.fileType == .executable && slice.offset > 0 && slice.isCodeSigned)
            let inspection = try image.inspect(slice)
            #expect(inspection.minimumOS == "13.0.0" && inspection.segments.first?.name == "__PAGEZERO")
            #expect(try image.entitlements(of: slice) == nil)
        }
        #expect(try image.inspect(image.slices[1]) == fromData.inspect(fromData.slices[1]))
    }

    @Test func `unsigned arm64e and pointer-signature binds`() throws {
        let unsigned = try MachOImage(contentsOfFile: Self.fixture("ios-arm64e-unsigned"))
        let uSlice = try #require(unsigned.slices.first)
        #expect(uSlice.architecture == "arm64e" && !uSlice.isCodeSigned)
        #expect(uSlice.uuid == UUID(uuidString: "7E06CB6F-558F-3F05-A49A-CFE6B4BCA99B"))
        #expect(try unsigned.entitlements(of: uSlice) == nil)
        #expect(try unsigned.inspect(uSlice).dyldInfo == nil)

        let threaded = try MachOImage(contentsOfFile: Self.fixture("ios-arm64e-threaded-binds"))
        let kept = try #require(try threaded.inspect(threaded.slices[0]).dyldInfo)
        #expect(kept.bindsAreThreaded && kept.rebaseByteCount == 0 && !kept.dropsPointerSignatures)

        let plain = try MachOImage(contentsOfFile: Self.fixture("ios-arm64e-plain-binds"))
        let dropped = try #require(try plain.inspect(plain.slices[0]).dyldInfo)
        #expect(!dropped.bindsAreThreaded && dropped.rebaseByteCount > 0 && dropped.bindByteCount > 0 && dropped.dropsPointerSignatures)
    }

    @Test func `data with non-zero startIndex and architecture names`() throws {
        let padded = try Data([0xAA, 0xBB]) + Data(contentsOf: URL(fileURLWithPath: Self.fixture("ios-arm64.dylib")))
        let sliced = padded[(padded.startIndex + 2)...]
        #expect(sliced.startIndex == 2)
        let image = try MachOImage(data: sliced)
        let slice = try #require(image.slices.first)
        #expect(slice.installName == "@rpath/ApelinFixture.dylib")
        #expect(try image.inspect(slice).runpaths == ["@loader_path/Frameworks"])
        #expect(try image.entitlements(of: slice) != nil)
        #expect(architectureName(cpuType: 0x0100_000C, cpuSubtype: 2) == "arm64e")
        #expect(architectureName(cpuType: 0x0100_000C, cpuSubtype: Int32(bitPattern: 0x8000_0002)) == "arm64e")
        #expect(architectureName(cpuType: 0x0100_0007, cpuSubtype: 3) == "x86_64")
        #expect(architectureName(cpuType: 99, cpuSubtype: 1) == "cputype 99 subtype 1")
    }
}

struct MachOImageDamageTests {
    @Test func `refuses non-Mach-O and malformed headers`() throws {
        #expect(throws: FormatFailure.notRecognised) { try MachOImage(data: Data("#!/bin/sh\n".utf8)) }
        #expect(throws: FormatFailure.notRecognised) { try MachOImage(data: Data()) }
        let dylib = try Data(contentsOf: URL(fileURLWithPath: MachOImageTests.fixture("ios-arm64.dylib")))
        #expect(throws: FormatFailure.self) { try MachOImage(data: dylib.prefix(100)) }
        #expect(throws: FormatFailure.self) { try MachOImage(data: dylib.prefix(20)) }

        var badCount = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0x03, 0xE8]) + Data(count: 64)
        #expect(throws: FormatFailure.damaged("its list of architectures could not be read")) { try MachOImage(data: badCount) }
        badCount = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 1, 0x01, 0, 0, 0x0C, 0, 0, 0, 0, 0, 0, 0x10, 0, 0, 0, 0x10, 0, 0, 0, 0, 14])
        #expect(throws: FormatFailure.self) { try MachOImage(data: badCount) }

        var badSize = dylib; badSize.replaceSubrange(20 ..< 24, with: [0xFF, 0xFF, 0xFF, 0x7F])
        #expect(throws: FormatFailure.self) { try MachOImage(data: badSize) }
        var zeroCmd = dylib; zeroCmd.replaceSubrange(36 ..< 40, with: [0, 0, 0, 0])
        #expect(throws: FormatFailure.damaged("part of its header is the wrong size")) { try MachOImage(data: zeroCmd) }

        var badDylib = dylib
        let ncmds: UInt32 = try dylib.littleEndian(at: 16)
        var offset = 32
        for _ in 0 ..< ncmds {
            if try dylib.littleEndian(at: offset) as UInt32 == 0x0D {
                break
            }
            offset += try Int(dylib.littleEndian(at: offset + 4) as UInt32)
        }
        badDylib.replaceSubrange(offset + 8 ..< offset + 12, with: [0xFF, 0, 0, 0])
        #expect(try MachOImage(data: badDylib).slices[0].installName == nil)
    }

    @Test func `corrupted bytes never trap`() throws {
        let original = try Data(contentsOf: URL(fileURLWithPath: MachOImageTests.fixture("ios-arm64.dylib")))
        let signature = try #require(MachOImage(data: original).slices[0].signature)
        var state: UInt64 = 0xA9E1_1D00
        func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        let regions = [0 ..< 1200, Int(signature.offset) ..< Int(signature.offset) + 256]
        for iteration in 0 ..< 4000 {
            var data = original
            let region = regions[iteration % regions.count]
            for _ in 0 ..< 1 + Int(next() % 3) {
                data[region.lowerBound + Int(next() % UInt64(region.count))] = UInt8(truncatingIfNeeded: next())
            }
            guard let damaged = try? MachOImage(data: data) else { continue }
            for slice in damaged.slices {
                _ = try? damaged.inspect(slice)
                _ = try? damaged.entitlements(of: slice)
            }
        }
    }
}
