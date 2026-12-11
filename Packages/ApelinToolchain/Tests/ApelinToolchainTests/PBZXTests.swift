@testable import ApelinToolchain
import Compression
import Foundation
import Testing

struct PBZXTests {
    private func xz(_ data: Data) -> Data {
        var output = Data(count: data.count + 4096)
        let count = output.withUnsafeMutableBytes { out in data.withUnsafeBytes { input in
            compression_encode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count, input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_LZMA)
        } }
        precondition(count > 0)
        return output.prefix(count)
    }

    private func stream() -> (pbzx: Data, plain: Data) {
        func be(_ v: UInt64) -> Data {
            withUnsafeBytes(of: v.bigEndian) { Data($0) }
        }
        var plain = Data(), pbzx = Data("pbzx".utf8) + be(4096)
        for index in 0 ..< 7 {
            let size = index == 6 ? 1000 : 4096
            let chunk = Data((0 ..< size).map { UInt8(truncatingIfNeeded: ($0 / (index + 1)) &* 13 &+ index) })
            let packed = index == 3 ? chunk : xz(chunk)
            plain += chunk; pbzx += be(UInt64(size)) + be(UInt64(packed.count)) + packed
        }
        return (pbzx, plain)
    }

    private func decode(_ pbzx: Data, window: Int, count: Int) throws -> Data {
        try withTempDir { dir in
            let file = dir.appendingPathComponent("s.pbzx"); try pbzx.write(to: file)
            let stream = try PBZXReader(reader: BinaryReader(file), end: UInt64(pbzx.count), window: window)
            var result = Data()
            while result.count < count {
                result += try stream.read(min(777, count - result.count))
            }
            return result
        }
    }

    @Test func `windows match and damaged or truncated streams fail`() throws {
        let (pbzx, plain) = stream()
        for window in [1, 2, 3, 4, 8] {
            #expect(try decode(pbzx, window: window, count: plain.count) == plain)
        }
        var damaged = pbzx; damaged[damaged.count - 20] ^= 0xFF
        for window in [1, 4] {
            #expect(throws: (any Error).self) { try decode(damaged, window: window, count: plain.count) }
            #expect(throws: (any Error).self) { try decode(pbzx, window: window, count: plain.count + 1) }
        }
    }

    @Test func `concurrent map keeps order and the first error`() throws {
        struct Failure: Error, Equatable { let index: Int }
        #expect(try concurrentMap(Array(0 ..< 1000)) { $0 * 2 } == (0 ..< 1000).map { $0 * 2 })
        #expect(throws: Failure(index: 37)) {
            _ = try concurrentMap(Array(0 ..< 1000)) { v -> Int in
                guard v != 37, v != 900 else { throw Failure(index: v) }
                return v
            }
        }
    }
}
