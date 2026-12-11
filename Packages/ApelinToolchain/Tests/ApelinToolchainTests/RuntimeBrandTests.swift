@testable import ApelinToolchain
import CryptoKit
import Foundation
import Testing

struct RuntimeBrandTests {
    private func sample() throws -> (data: Data, mark: Int, directory: Int, hashes: Int, code: Int) {
        var image = try MachOImage(Data(contentsOf: fixture("input/FixtureCodesigned")))
        let text = try #require(image.commands.firstIndex { $0.kind == 0x19 && (try? $0.bytes.fixedString(8 ..< 24)) == "__TEXT" })
        try #require(image.commands[text].bytes.u32(64) >= 2)
        // Exercise full-width 16-byte section name without NUL terminator.
        image.commands[text].bytes.replaceSubrange(152 ..< 168, with: Data("__gcc_except_tab".utf8))
        let data = try image.signed(identifier: "runtime-brand-fixture"), signed = try MachOImage(data)
        var offset = 32, mark: Int?
        for cmd in signed.commands {
            defer { offset += cmd.bytes.count }
            guard cmd.kind == 0x19 else { continue }
            for i in try 0 ..< cmd.bytes.i32(64) where try cmd.bytes.fixedString(72 + i * 80 ..< 88 + i * 80) == "__text" {
                mark = offset + 72 + i * 80 + 24
            }
        }
        let start = try #require(signed.commands.first { $0.kind == 0x1D }).bytes.i32(8)
        var dir: Int?
        for i in try 0 ..< data.i32(start + 8, big: true) where try data.u32(start + 12 + i * 8, big: true) == 0 {
            dir = try start + data.i32(start + 16 + i * 8, big: true)
        }
        let cd = try #require(dir)
        return try (data, #require(mark), cd, cd + data.i32(cd + 16, big: true), signed.firstContent)
    }

    private func brand(_ data: Data, mark: Int, directory: Int, hashes: Int) -> Data {
        var result = data
        result.put(UInt64(0x0102_0304_0506_0700), at: mark)
        result.put(UInt32(2).bigEndian, at: directory + 12)
        result.replaceSubrange(hashes ..< hashes + 32, with: Data(SHA256.hash(data: result.prefix(4096))))
        return result
    }

    @Test func `restores only the runtime metadata`() throws {
        let f = try sample(), branded = brand(f.data, mark: f.mark, directory: f.directory, hashes: f.hashes)
        #expect(try removingRuntimeBrand(from: branded) == f.data)
        try withTempDir { dir in
            let file = dir.appendingPathComponent("tool"); try branded.write(to: file)
            #expect(try matchesToolchainDigest(file, expected: sha256(f.data)) && Data(contentsOf: file) == branded)
            for malformed in [Data(), Data(f.data.prefix(32)), Data(f.data.dropLast(1))] {
                try malformed.write(to: file); #expect(try !matchesToolchainDigest(file, expected: sha256(f.data)))
            }
        }
    }

    @Test(arguments: ["code", "signature", "mark", "dependency", "entitlements", "signature index"])
    func `rejects changes outside the runtime metadata`(change: String) throws {
        let f = try sample()
        var changed = brand(f.data, mark: f.mark, directory: f.directory, hashes: f.hashes)
        switch change {
        case "code":
            changed[f.code] ^= 1
            let page = f.code / 4096, range = try page * 4096 ..< min((page + 1) * 4096, changed.i32(f.directory + 32, big: true))
            changed.replaceSubrange(f.hashes + page * 32 ..< f.hashes + (page + 1) * 32, with: Data(SHA256.hash(data: changed.subdata(in: range))))
        case "signature": changed[f.hashes] ^= 1
        case "mark":
            changed[f.mark] ^= 1
            changed.replaceSubrange(f.hashes ..< f.hashes + 32, with: Data(SHA256.hash(data: changed.prefix(4096))))
        case "entitlements":
            try changed[#require(changed.range(of: Data("platform-application".utf8))).lowerBound] ^= 1
        case "signature index":
            let sig = try #require(MachOImage(changed).commands.first { $0.kind == 0x1D }).bytes.i32(8)
            changed.put(UInt32.max.bigEndian, at: sig + 8)
        default:
            try changed[#require(changed.range(of: Data("/usr/lib/".utf8))).lowerBound + 1] ^= 1
            changed.replaceSubrange(f.hashes ..< f.hashes + 32, with: Data(SHA256.hash(data: changed.prefix(4096))))
        }
        try withTempDir { dir in
            let file = dir.appendingPathComponent("tool"); try changed.write(to: file)
            #expect(try !matchesToolchainDigest(file, expected: sha256(f.data)))
        }
    }
}
