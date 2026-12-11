// Copied from Irisin (MIT, OwnGoal Studio, see LICENSE):
// Packages/IrisinKit/Sources/IrisinAdapter/MachO/LdidStyleSignature.swift.

import CryptoKit
import Foundation

/// SuperBlob matching `ldid -Hsha256 -S` (CodeDirectory, designated requirement,
/// optional XML/DER entitlements; no CMS blob), verified byte-for-byte by fixtures.
public struct LdidStyleSignature: Sendable {
    private static let pageSize = 4096
    private static let directoryHeaderSize = 88

    public let identifier: String
    public var entitlements: (xml: Data, der: Data)?
    public var infoPlist: Data?
    public var executableSegmentFlags: UInt64 = 0

    public init(identifier: String) {
        self.identifier = identifier
    }

    public func size(codeLimit: Int) -> Int {
        let blobs = blobs()
        return 12 + 8 * (1 + blobs.count) + directorySize(codeLimit: codeLimit) + blobs.reduce(0) { $0 + $1.bytes.count }
    }

    public func blob(code: Data, executable: (base: UInt64, limit: UInt64)) -> Data {
        let blobs = blobs()
        let pageCount = (code.count + Self.pageSize - 1) / Self.pageSize
        let identifierBytes = Data(identifier.utf8) + [0]
        let hashOffset = Self.directoryHeaderSize + identifierBytes.count + specialSlots * SHA256.byteCount

        var directory = Data()
        directory.appendBigEndian([
            0xFADE_0C02, UInt32(directorySize(codeLimit: code.count)), 0x20400, 0,
            UInt32(hashOffset), UInt32(Self.directoryHeaderSize), UInt32(specialSlots), UInt32(pageCount), UInt32(code.count),
        ] as [UInt32])
        directory.append(contentsOf: [UInt8(SHA256.byteCount), 2, 0, 12]) // hash size, SHA-256, platform, log2(page)
        directory.appendBigEndian([0, 0, 0, 0] as [UInt32]) // spare2, scatter, teamID, spare3
        directory.appendBigEndian([0, executable.base, executable.limit, executableSegmentFlags] as [UInt64])
        directory.append(identifierBytes)
        for slot in (1 ... specialSlots).reversed() {
            let hashed = slot == 1 ? infoPlist : blobs.first { $0.slot == slot }?.bytes
            directory.append(hashed.map { Data(SHA256.hash(data: $0)) } ?? Data(count: SHA256.byteCount))
        }
        // Hash one page at a time without copying to bound peak memory on large toolchain binaries.
        for start in stride(from: code.startIndex, to: code.endIndex, by: Self.pageSize) {
            directory.append(Data(SHA256.hash(data: code[start ..< min(start + Self.pageSize, code.endIndex)])))
        }

        let all = [(slot: 0, bytes: directory)] + blobs
        var blob = Data()
        blob.appendBigEndian([0xFADE_0CC0, UInt32(12 + 8 * all.count + all.reduce(0) { $0 + $1.bytes.count }), UInt32(all.count)] as [UInt32])
        var offset = 12 + 8 * all.count
        for (slot, bytes) in all {
            blob.appendBigEndian([UInt32(slot), UInt32(offset)] as [UInt32])
            offset += bytes.count
        }
        return all.reduce(blob) { $0 + $1.bytes }
    }

    private func blobs() -> [(slot: Int, bytes: Data)] {
        var blobs = [(slot: 2, bytes: Self.requirements(identifier: identifier))]
        if let entitlements {
            blobs.append((5, Self.wrapped(0xFADE_7171, entitlements.xml)))
            blobs.append((7, Self.wrapped(0xFADE_7172, entitlements.der)))
        }
        return blobs
    }

    private var specialSlots: Int {
        entitlements == nil ? 2 : 7
    }

    private func directorySize(codeLimit: Int) -> Int {
        Self.directoryHeaderSize + identifier.utf8.count + 1 + (specialSlots + (codeLimit + Self.pageSize - 1) / Self.pageSize) * SHA256.byteCount
    }

    private static func wrapped(_ magic: UInt32, _ content: Data) -> Data {
        var blob = Data()
        blob.appendBigEndian([magic, UInt32(8 + content.count)] as [UInt32])
        return blob + content
    }

    /// Compiled designated requirement written by ldid for `identifier`.
    private static func requirements(identifier: String) -> Data {
        func padded(_ bytes: some Sequence<UInt8>) -> Data {
            let data = Data(bytes)
            return data + Data(count: (4 - data.count % 4) % 4)
        }
        var expr = Data()
        expr.appendBigEndian([6, 2, UInt32(identifier.utf8.count)] as [UInt32])
        expr.append(padded(identifier.utf8))
        expr.appendBigEndian([6, 15, 6, 11, 0, 10] as [UInt32])
        expr.append(padded("subject.CN".utf8))
        expr.appendBigEndian([1, 0, 14, 1, 10] as [UInt32])
        expr.append(padded([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x06, 0x02, 0x01]))
        expr.appendBigEndian([0] as [UInt32])

        var req = Data()
        req.appendBigEndian([0xFADE_0C01, UInt32(32 + expr.count), 1, 3, 20, 0xFADE_0C00, UInt32(12 + expr.count), 1] as [UInt32])
        return req + expr
    }
}

private extension Data {
    mutating func appendBigEndian(_ values: [some FixedWidthInteger]) {
        for value in values {
            Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
        }
    }
}
