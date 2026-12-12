import CryptoKit
import Foundation

/// Compares `file` against its manifest digest. Tolerated, in memory only: RootHide's first-run jbrand metadata, and
/// another ad-hoc signature on a library (vphone's guest daemon signs every installed dylib again).
func matchesToolchainDigest(_ file: URL, expected: String) throws -> Bool {
    guard try digestFile(file) != expected else { return true }
    guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
    try Task.checkCancellation()
    let unbranded = try? removingRuntimeBrand(from: data)
    if let unbranded, sha256(unbranded) == expected {
        return true
    }
    try Task.checkCancellation()
    guard let original = try? restoringLibrarySignature(of: unbranded ?? data, identifier: file.lastPathComponent) else { return false }
    return sha256(original) == expected
}

/// Signs a library the way setup did. Its present signature must still seal every page; an executable is refused,
/// because its signature also carries the entitlements it needs.
func restoringLibrarySignature(of data: Data, identifier: String) throws -> Data {
    var image = try MachOImage(data)
    guard image.bytes.count == data.count, [6, 8].contains(image.fileType) else { throw ToolchainFailure("Only a thin library can be signed again") }
    let seal = try SealedPages(image)
    for page in 0 ..< seal.count {
        let hash = seal.hashes + page * 32
        guard data.subdata(in: hash ..< hash + 32) == Data(SHA256.hash(data: data.subdata(in: page * 4096 ..< min((page + 1) * 4096, seal.codeEnd)))) else {
            throw ToolchainFailure("The library's signature does not match its content")
        }
    }
    return try image.signed(identifier: identifier)
}

/// The one SHA-256 code directory of a thin image: where it is, and where its page hashes start.
private struct SealedPages {
    let directory, hashes, count, codeEnd: Int

    init(_ image: MachOImage) throws {
        let data = image.bytes
        let signatures = image.commands.filter { $0.kind == 0x1D }
        guard signatures.count == 1, let command = signatures.first else { throw ToolchainFailure("The image needs one signature") }
        let sig = try command.bytes.i32(8), size = try command.bytes.i32(12)
        guard sig >= 4096, size == data.count - sig, try data.u32(sig, big: true) == 0xFADE_0CC0 else {
            throw ToolchainFailure("Invalid runtime signature")
        }
        let length = try data.i32(sig + 4, big: true), blobs = try data.i32(sig + 8, big: true)
        guard length >= 12, length <= size, blobs <= (length - 12) / 8 else { throw ToolchainFailure("Invalid runtime signature index") }
        var dirs: [Int] = []
        for index in 0 ..< blobs where try data.u32(sig + 12 + index * 8, big: true) == 0 {
            let rel = try data.i32(sig + 16 + index * 8, big: true)
            guard rel >= 12 + blobs * 8, rel <= length - 44 else { throw ToolchainFailure("Invalid runtime code directory") }
            dirs.append(sig + rel)
        }
        guard dirs.count == 1, let cd = dirs.first, try data.u32(cd, big: true) == 0xFADE_0C02,
              data.subdata(in: cd + 36 ..< cd + 40) == Data([32, 2, 0, 12]), try data.u32(cd + 32, big: true) == UInt32(sig)
        else { throw ToolchainFailure("Unsupported runtime code directory") }
        let cdLen = try data.i32(cd + 4, big: true), start = try data.i32(cd + 16, big: true), slots = try data.i32(cd + 28, big: true)
        guard cdLen >= 44, cdLen <= sig + length - cd, start >= 44, start <= cdLen - 32,
              slots == (sig + 4095) / 4096, slots <= (cdLen - start) / 32
        else { throw ToolchainFailure("Invalid runtime page hashes") }
        directory = cd; hashes = cd + start; count = slots; codeEnd = sig
    }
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
    let seal = try SealedPages(image)
    guard try data.u32(seal.directory + 12, big: true) == 2 else { throw ToolchainFailure("Unsupported runtime code directory") }
    guard data.subdata(in: seal.hashes ..< seal.hashes + 32) == Data(SHA256.hash(data: data.prefix(4096))) else {
        throw ToolchainFailure("Runtime brand has an invalid page signature")
    }
    var original = data
    original.replaceSubrange(mark ..< mark + 8, with: Data(count: 8))
    original.put(UInt32(0), at: seal.directory + 12)
    original.replaceSubrange(seal.hashes ..< seal.hashes + 32, with: Data(SHA256.hash(data: original.prefix(4096))))
    return original
}
