import ApelinCodeSign
@testable import ApelinToolchain
import Foundation
import Testing

func fixture(_ path: String) -> URL {
    Bundle.module.resourceURL!.appendingPathComponent("Fixtures/" + path)
}

@discardableResult
func withTempDir<T>(_ body: (URL) throws -> T) throws -> T {
    let root = URL(fileURLWithPath: "/private/tmp/apelin-toolchain-test-" + UUID().uuidString)
    try directory(root); defer { try? FileManager.default.removeItem(at: root) }
    return try body(root)
}

@discardableResult
func withTempDir<T>(_ body: (URL) async throws -> T) async throws -> T {
    let root = URL(fileURLWithPath: "/private/tmp/apelin-toolchain-test-" + UUID().uuidString)
    try directory(root); defer { try? FileManager.default.removeItem(at: root) }
    return try await body(root)
}

func machHeader(fileType: UInt32, commands: [Data]) -> Data {
    let all = commands.reduce(Data(), +)
    var header = Data(count: 32)
    header.put(UInt32(0xFEED_FACF), at: 0); header.put(UInt32(0x100000C), at: 4); header.put(fileType, at: 12)
    header.put(UInt32(commands.count), at: 16); header.put(UInt32(all.count), at: 20)
    return header + all
}

func machNamedCmd(_ kind: UInt32, header: Int, _ name: String) -> Data {
    var cmd = Data(count: header); cmd.put(kind, at: 0); cmd.put(UInt32(header), at: 8)
    cmd.append(contentsOf: name.utf8); cmd.append(0)
    cmd.append(Data(count: (8 - cmd.count % 8) % 8)); cmd.put(UInt32(cmd.count), at: 4)
    return cmd
}

struct ToolchainTests {
    @Test func `catalog retains upstream identity`() throws {
        let plist: [String: Any] = ["Products": ["one": ["Packages": [["URL": "http://swcdn.apple.com/test/CLTools_Executables.pkg", "Size": 42, "Digest": "abcd"]]]]]
        let sources = try ToolchainCatalog.parse(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)).sources
        #expect(sources.count == 1 && sources.first?.url.scheme == "https" && sources.first?.upstreamDigest == "abcd" && sources.first?.productID == "one")
    }

    @Test(arguments: ["Fixture.dylib", "FixtureBundle", "FixtureUnsigned.dylib", "fixture-tool", "FixtureApp", "FixtureCodesigned", "FixtureUnsignedTool"])
    func `preserved irisin signature fixtures`(name: String) throws {
        let image = try MachOImage(Data(contentsOf: fixture("expected/" + name)))
        let cmd = try #require(image.commands.first { $0.kind == 0x1D })
        let offset = try cmd.bytes.i32(8), blob = try image.bytes.subdata(in: offset ..< offset + cmd.bytes.i32(12))
        var slots: [UInt32: Data] = [:]
        for i in try 0 ..< blob.i32(8, big: true) {
            let slot = try blob.u32(12 + i * 8, big: true), at = try blob.i32(16 + i * 8, big: true)
            slots[slot] = try blob.subdata(in: at ..< at + blob.i32(at + 4, big: true))
        }
        let dir = try #require(slots[0])
        var signature = LdidStyleSignature(identifier: name)
        if let xml = slots[5], let der = slots[7] {
            let ent = try LdidEntitlements(xml: Data(xml.dropFirst(8)))
            #expect(try ent.xml() == Data(xml.dropFirst(8)) && ent.der == Data(der.dropFirst(8)))
            signature.entitlements = try (ent.xml(), ent.der)
        }
        signature.executableSegmentFlags = try dir.u64(80, big: true)
        for cmd in image.commands where cmd.kind == 0x19 {
            for i in try 0 ..< cmd.bytes.i32(64) {
                let p = 72 + i * 80
                guard try cmd.bytes.cString(p ..< p + 16) == "__info_plist" else { continue }
                let start = try cmd.bytes.i32(p + 48)
                signature.infoPlist = try image.bytes.subdata(in: start ..< start + Int(cmd.bytes.u64(p + 40)))
            }
        }
        let rebuilt = try signature.blob(code: Data(image.bytes.prefix(offset)), executable: (dir.u64(64, big: true), dir.u64(72, big: true)))
        #expect(rebuilt + Data(count: (16 - rebuilt.count % 16) % 16) == blob)
    }

    @Test func `retarget sign and error bounds`() throws {
        let original = try Data(contentsOf: fixture("input/FixtureBundle"))
        var image = try MachOImage(original)
        try image.retarget(minimumOS: 0x100000) { name, _ in name }
        let reread = try MachOImage(image.signed(identifier: "FixtureBundle"))
        let platform = try #require(reread.commands.first { $0.kind == 0x32 })
        #expect(try platform.bytes.u32(8) == 2 && platform.bytes.u32(12) == 0x100000 && reread.uuid == image.uuid)

        var overflow = try MachOImage(original)
        try overflow.retarget(minimumOS: 0x100000) { _, _ in String(repeating: "x", count: 200_000) }
        #expect(throws: (any Error).self) { try overflow.signed(identifier: "x") }
        for end in stride(from: 0, through: 2048, by: 7) {
            #expect(throws: (any Error).self) { try MachOImage(Data(original.prefix(end))) }
        }
        var corrupt = original; corrupt.put(UInt32.max, at: 20)
        #expect(throws: (any Error).self) { try MachOImage(corrupt) }
    }

    @Test(arguments: ["fixture-tool", "Fixture.dylib"])
    func `only self test executables are debuggable`(name: String) throws {
        for selfTest in [false, true] {
            var image = try MachOImage(Data(contentsOf: fixture("input/" + name)))
            let xml = try String(decoding: image.signed(identifier: name, forSelfTest: selfTest), as: UTF8.self)
            #expect(xml.contains("get-task-allow") == (selfTest && image.fileType == 2))
        }
    }

    @Test func `dsym virtual sections and framework flattening`() throws {
        var seg = Data(count: 152)
        seg.put(UInt32(0x19), at: 0); seg.put(UInt32(152), at: 4); seg.put(UInt32(1), at: 64); seg.put(UInt64(4096), at: 72 + 40)
        var data = machHeader(fileType: 10, commands: [seg])
        _ = try MachOImage(data, allowDSYM: true)
        data.put(UInt32(2), at: 12)
        #expect(throws: (any Error).self) { try MachOImage(data) }
        #expect(MachOImage.flattened("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation") == "/System/Library/Frameworks/Foundation.framework/Foundation")
        #expect(MachOImage.flattened("usr/lib/Versions/A/foo") == "usr/lib/Versions/A/foo")
    }

    @Test(arguments: [
        ("../escape", 0o100644, "x"), ("/absolute", 0o100644, "x"),
        ("a/../../escape", 0o100644, "x"), ("bad\0path", 0o100644, "x"),
        ("link", 0o120777, "../escape"), ("device", 0o020666, ""),
    ])
    func `rejects unsafe archive entries`(path: String, mode: Int, body: String) throws {
        try withTempDir { root in
            #expect(throws: (any Error).self) {
                try PackageArchive(limits: .init()).extractCPIO(MemoryReader(cpio(path, mode: mode, body: Data(body.utf8))), root: root)
            }
        }
    }

    @Test func `extracts odc and enforces budget`() throws {
        let archive = cpio("./file", mode: 0o100644, body: Data("hello".utf8)) + cpio("TRAILER!!!", mode: 0, body: Data())
        try withTempDir { root in
            try PackageArchive(limits: .init()).extractCPIO(MemoryReader(archive), root: root)
            #expect(try Data(contentsOf: root.appendingPathComponent("file")) == Data("hello".utf8))
            var limits = ToolchainArchiveLimits(); limits.expandedBytes = 4
            #expect(throws: (any Error).self) { try PackageArchive(limits: limits).extractCPIO(MemoryReader(archive), root: root) }
        }
    }
}

private final class MemoryReader: ByteReader {
    let data: Data; var offset = 0
    init(_ data: Data) {
        self.data = data
    }

    func read(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else { throw ToolchainFailure("Truncated fixture") }
        defer { offset += count }; return data.subdata(in: offset ..< offset + count)
    }
}

private func cpio(_ name: String, mode: Int, body: Data) -> Data {
    let fields = [0, 1, mode, 501, 501, 1, 0].map { String(format: "%06o", $0) }.joined()
    let header = "070707" + fields + String(format: "%011o%06o%011o", 0, name.utf8.count + 1, body.count)
    return Data(header.utf8) + Data(name.utf8) + Data([0]) + body
}
