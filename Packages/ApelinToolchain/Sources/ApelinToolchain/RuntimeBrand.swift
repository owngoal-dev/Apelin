import CryptoKit
import Foundation

/// Compares `file` against its manifest digest, tolerating only RootHide's first-run jbrand metadata in memory.
func matchesToolchainDigest(_ file: URL, expected: String) throws -> Bool {
    guard try digestFile(file) != expected else { return true }
    guard let original = try? removingRuntimeBrand(from: Data(contentsOf: file, options: .mappedIfSafe)) else { return false }
    try Task.checkCancellation()
    return sha256(original) == expected
}

/// Undoes RootHide's jbrand (in `__TEXT.__text`'s unused segname bytes), CS_ADHOC flag, and page-0 hash in memory.
func removingRuntimeBrand(from data: Data) throws -> Data {
    let image = try MachOImage(data)
    guard image.bytes.count == data.count else { throw ToolchainFailure("Runtime brand needs a thin image") }
    var marks: [Int] = [], offset = 32
    for cmd in image.commands {
        defer { offset += cmd.bytes.count }
        guard cmd.kind == 0x19, try cmd.bytes.fixedString(8 ..< 24) == "__TEXT" else { continue }
        for index in try 0 ..< cmd.bytes.i32(64) {
            let s = 72 + index * 80
            guard try cmd.bytes.fixedString(s ..< s + 16) == "__text",
                  cmd.bytes.subdata(in: s + 16 ..< s + 24) == Data("__TEXT\0\0".utf8)
            else { continue }
            let mark = cmd.bytes.subdata(in: s + 24 ..< s + 32)
            guard mark.contains(where: { $0 != 0 }), mark.reduce(UInt8(0), ^) == 0 else { continue }
            marks.append(offset + s + 24)
        }
    }
    guard marks.count == 1, let mark = marks.first, mark + 8 <= 4096 else { throw ToolchainFailure("No valid runtime brand") }
    let signatures = image.commands.filter { $0.kind == 0x1D }
    guard signatures.count == 1, let sigCmd = signatures.first else { throw ToolchainFailure("Runtime brand needs one signature") }
    let sig = try sigCmd.bytes.i32(8), size = try sigCmd.bytes.i32(12)
    guard sig >= 4096, size == data.count - sig, try data.u32(sig, big: true) == 0xFADE_0CC0 else {
        throw ToolchainFailure("Invalid runtime signature")
    }
    let length = try data.i32(sig + 4, big: true), count = try data.i32(sig + 8, big: true)
    guard length >= 12, length <= size, count <= (length - 12) / 8 else { throw ToolchainFailure("Invalid runtime signature index") }
    var dirs: [Int] = []
    for index in 0 ..< count where try data.u32(sig + 12 + index * 8, big: true) == 0 {
        let rel = try data.i32(sig + 16 + index * 8, big: true)
        guard rel >= 12 + count * 8, rel <= length - 44 else { throw ToolchainFailure("Invalid runtime code directory") }
        dirs.append(sig + rel)
    }
    guard dirs.count == 1, let cd = dirs.first,
          try data.u32(cd, big: true) == 0xFADE_0C02, try data.u32(cd + 12, big: true) == 2,
          data.subdata(in: cd + 36 ..< cd + 40) == Data([32, 2, 0, 12]), try data.u32(cd + 32, big: true) == UInt32(sig)
    else { throw ToolchainFailure("Unsupported runtime code directory") }
    let cdLen = try data.i32(cd + 4, big: true), hashes = try data.i32(cd + 16, big: true), slots = try data.i32(cd + 28, big: true)
    guard cdLen >= 44, cdLen <= sig + length - cd, hashes >= 44, hashes <= cdLen - 32,
          slots == (sig + 4095) / 4096, slots <= (cdLen - hashes) / 32
    else { throw ToolchainFailure("Invalid runtime page hashes") }
    let firstHash = cd + hashes
    guard data.subdata(in: firstHash ..< firstHash + 32) == Data(SHA256.hash(data: data.prefix(4096))) else {
        throw ToolchainFailure("Runtime brand has an invalid page signature")
    }
    var original = data
    original.replaceSubrange(mark ..< mark + 8, with: Data(count: 8))
    original.put(UInt32(0), at: cd + 12)
    original.replaceSubrange(firstHash ..< firstHash + 32, with: Data(SHA256.hash(data: original.prefix(4096))))
    return original
}
