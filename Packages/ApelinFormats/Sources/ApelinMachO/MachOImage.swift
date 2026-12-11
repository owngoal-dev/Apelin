// Adapted from Fila (MIT, OwnGoal Studio): FilaFormats/FormatFailure.swift,
// MachOImage.swift, and MachOImage+Inspect.swift. Constants are spelled out so
// big-endian images decode independently of host headers.

import Foundation

public enum FormatFailure: Error, Sendable, Hashable {
    case notRecognised
    case damaged(String)
    case tooLarge(byteCount: Int64, limit: Int64)
    case system(errno: Int32)
}

/// Bounds-checked Mach-O reader: reads only headers, load commands, and the
/// code signature's entitlements blob, never mapping the whole image.
public struct MachOImage: Sendable {
    public enum FileType: UInt32, Sendable, Hashable {
        case object = 1, executable = 2, fixedVMLibrary = 3, core = 4, preload = 5, dynamicLibrary = 6
        case dynamicLinker = 7, bundle = 8, dynamicLibraryStub = 9, debugSymbols = 10, kernelExtension = 11, fileSet = 12
    }

    struct SignatureLocation: Sendable, Hashable { var offset, byteCount: Int64 }

    public struct Slice: Sendable, Hashable {
        public var cpuType, cpuSubtype: Int32
        public var architecture: String
        public var fileType: FileType?
        public var isSixtyFourBit, isBigEndian: Bool
        public var offset, byteCount: Int64
        public var uuid: UUID?
        public var linkedLibraries: [String]
        public var installName: String?
        public var isCodeSigned: Bool
        var signature: SignatureLocation?
    }

    public struct Inspection: Sendable, Hashable {
        public var runpaths: [String] = []
        public var segments: [Segment] = []
        public var minimumOS: String?
        public var dyldInfo: DyldInfo?
    }

    public struct Segment: Sendable, Hashable {
        public var name: String
        public var sections: [String]
    }

    public struct DyldInfo: Sendable, Hashable {
        public var rebaseByteCount, bindOffset, bindByteCount, lazyBindByteCount: UInt32
        public var bindsAreThreaded = false

        /// True when dyld writes plain pointers over arm64e signed slots (CLT 15.0's
        /// `-undefined dynamic_lookup` output). Meaningless for other architectures.
        public var dropsPointerSignatures: Bool {
            rebaseByteCount > 0 || ((bindByteCount > 0 || lazyBindByteCount > 0) && !bindsAreThreaded)
        }
    }

    public let slices: [Slice]
    public let isUniversal: Bool
    private let reader: ByteReader

    public init(contentsOfFile path: String) throws {
        try self.init(reader: ByteReader(contentsOfFile: path))
    }

    public init(data: Data) throws {
        try self.init(reader: ByteReader(data: data))
    }

    private init(reader: ByteReader) throws {
        self.reader = reader
        let magic = try reader.readUpTo(at: 0, count: 4)
        guard magic.count == 4 else { throw FormatFailure.notRecognised }
        switch [UInt8](magic) {
        case [0xCA, 0xFE, 0xBA, 0xBE]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: true, is64: false), true)
        case [0xBE, 0xBA, 0xFE, 0xCA]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: false, is64: false), true)
        case [0xCA, 0xFE, 0xBA, 0xBF]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: true, is64: true), true)
        case [0xBF, 0xBA, 0xFE, 0xCA]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: false, is64: true), true)
        default: (slices, isUniversal) = try ([Self.slice(reader, at: 0, byteCount: reader.byteCount)], false)
        }
    }

    public func entitlements(of slice: Slice, maximumByteCount: Int64 = 128 * 1024) throws -> Data? {
        guard let signature = slice.signature, signature.byteCount >= 12 else { return nil }
        let index = try reader.readUpTo(at: signature.offset, count: min(Int(signature.byteCount), 12 + 64 * 8))
        guard try index.bigEndian(at: 0) as UInt32 == 0xFADE_0CC0 else { return nil }
        let count: UInt32 = try index.bigEndian(at: 8)
        guard count <= 64 else { throw FormatFailure.damaged("its code signature could not be read") }
        for position in 0 ..< Int(count) {
            let blobOffset: UInt32 = try index.bigEndian(at: 12 + position * 8 + 4)
            guard Int64(blobOffset) + 8 <= signature.byteCount else { continue }
            let header = try reader.read(at: signature.offset + Int64(blobOffset), count: 8)
            guard try header.bigEndian(at: 0) as UInt32 == 0xFADE_7171 else { continue }
            let length: UInt32 = try header.bigEndian(at: 4)
            guard length > 8, Int64(blobOffset) + Int64(length) <= signature.byteCount else {
                throw FormatFailure.damaged("its entitlements are truncated")
            }
            guard Int64(length) - 8 <= maximumByteCount else {
                throw FormatFailure.tooLarge(byteCount: Int64(length) - 8, limit: maximumByteCount)
            }
            return try reader.read(at: signature.offset + Int64(blobOffset) + 8, count: Int(length) - 8)
        }
        return nil
    }

    public func entitlementsDictionary(of slice: Slice, maximumByteCount: Int64 = 128 * 1024) throws -> [String: Any]? {
        guard let bytes = try entitlements(of: slice, maximumByteCount: maximumByteCount) else { return nil }
        guard let dict = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
            throw FormatFailure.damaged("its entitlements are not a property list")
        }
        return dict
    }

    /// Decodes segments/sections, runpaths, minimumOS, and dyld bind/rebase info for `slice`.
    public func inspect(_ slice: Slice) throws -> Inspection {
        guard slices.contains(slice) else { throw FormatFailure.damaged("this architecture is not in the file") }
        let big = slice.isBigEndian
        var result = Inspection()
        try Self.walkCommands(reader, at: slice.offset, byteCount: slice.byteCount, is64: slice.isSixtyFourBit, bigEndian: big) { cmd, commands, cursor, size in
            func u32(_ off: Int) throws -> UInt32 {
                try commands.integer(at: cursor + off, bigEndian: big)
            }
            func u64(_ off: Int) throws -> UInt64 {
                try commands.integer(at: cursor + off, bigEndian: big)
            }
            switch cmd {
            case 0x1, 0x19:
                let is64 = cmd == 0x19
                let (headerSize, sectionSize) = is64 ? (72, 80) : (56, 68)
                guard size >= headerSize else { throw FormatFailure.damaged("a load command is truncated") }
                let (offset, fileSize, sectionCount) = is64
                    ? try (u64(40), u64(48), u32(64))
                    : try (UInt64(u32(32)), UInt64(u32(36)), u32(48))
                let limit = UInt64(slice.byteCount)
                guard offset <= limit, fileSize <= limit - offset,
                      UInt64(sectionCount) * UInt64(sectionSize) <= UInt64(size - headerSize)
                else { throw FormatFailure.damaged("a segment or section is outside this architecture") }
                let sections = try (0 ..< Int(sectionCount)).map { try commands.string(at: cursor + headerSize + $0 * sectionSize, count: 16) }
                try result.segments.append(Segment(name: commands.string(at: cursor + 8, count: 16), sections: sections))
            case 0x32:
                guard size >= 24 else { throw FormatFailure.damaged("a load command is truncated") }
                guard try UInt64(u32(20)) * 8 <= UInt64(size - 24) else { throw FormatFailure.damaged("its version information is truncated") }
                result.minimumOS = try Self.versionString(u32(12))
            case 0x24, 0x25, 0x2F, 0x30:
                guard size >= 16 else { throw FormatFailure.damaged("a load command is truncated") }
                result.minimumOS = try Self.versionString(u32(8))
            case 0x8000_001C:
                guard size >= 12 else { throw FormatFailure.damaged("a load command is truncated") }
                let relative = try Int(u32(8))
                guard relative >= 12, relative < size else { throw FormatFailure.damaged("a runpath entry is invalid") }
                let start = commands.startIndex + cursor + relative
                guard let end = commands[start ..< (commands.startIndex + cursor + size)].firstIndex(of: 0) else {
                    throw FormatFailure.damaged("a name inside it is truncated")
                }
                result.runpaths.append(String(decoding: commands[start ..< end], as: UTF8.self))
            case 0x22, 0x8000_0022:
                guard size >= 48 else { throw FormatFailure.damaged("a load command is truncated") }
                let limit = UInt64(slice.byteCount)
                for field in stride(from: 8, to: 48, by: 8) {
                    let offset = try UInt64(u32(field)), length = try UInt64(u32(field + 4))
                    guard offset <= limit, length <= limit - offset else {
                        throw FormatFailure.damaged("its dyld information is outside this architecture")
                    }
                }
                result.dyldInfo = try DyldInfo(rebaseByteCount: u32(12), bindOffset: u32(16), bindByteCount: u32(20), lazyBindByteCount: u32(36))
            default: break
            }
        }
        if let info = result.dyldInfo, info.bindByteCount > 0 {
            let first = try reader.read(at: slice.offset + Int64(info.bindOffset), count: 1)
            result.dyldInfo?.bindsAreThreaded = first.first.map { $0 & 0xF0 == 0xD0 } ?? false
        }
        return result
    }

    private static func fatSlices(_ reader: ByteReader, bigEndian: Bool, is64: Bool) throws -> [Slice] {
        let count: UInt32 = try reader.read(at: 0, count: 8).integer(at: 4, bigEndian: bigEndian)
        guard count > 0, count <= 8 else { throw FormatFailure.damaged("its list of architectures could not be read") }
        let entrySize = is64 ? 32 : 20
        let table = try reader.read(at: 8, count: Int(count) * entrySize)
        var remainingCommands = maximumLoadCommandByteCount
        return try (0 ..< Int(count)).map { index in
            let base = index * entrySize
            let offset: Int64, byteCount: Int64
            if is64 {
                guard let o = try Int64(exactly: table.integer(at: base + 8, bigEndian: bigEndian) as UInt64),
                      let c = try Int64(exactly: table.integer(at: base + 16, bigEndian: bigEndian) as UInt64)
                else { throw FormatFailure.damaged("one of its architectures is invalid") }
                (offset, byteCount) = (o, c)
            } else {
                offset = try Int64(table.integer(at: base + 8, bigEndian: bigEndian) as UInt32)
                byteCount = try Int64(table.integer(at: base + 12, bigEndian: bigEndian) as UInt32)
            }
            guard offset >= Int64(8 + Int(count) * entrySize) else { throw FormatFailure.damaged("its architecture list is invalid") }
            let head = try reader.read(at: offset, count: 24)
            let magic: UInt32 = try head.littleEndian(at: 0)
            let commands: UInt32 = try head.integer(at: 20, bigEndian: magic == 0xCEFA_EDFE || magic == 0xCFFA_EDFE)
            guard Int64(commands) <= remainingCommands else {
                throw FormatFailure.tooLarge(byteCount: maximumLoadCommandByteCount + 1, limit: maximumLoadCommandByteCount)
            }
            remainingCommands -= Int64(commands)
            return try slice(reader, at: offset, byteCount: byteCount)
        }
    }

    private static func slice(_ reader: ByteReader, at offset: Int64, byteCount: Int64) throws -> Slice {
        guard offset >= 0, offset <= reader.byteCount, byteCount > 0, byteCount <= reader.byteCount - offset else {
            throw FormatFailure.damaged("one of its architectures is missing from the file")
        }
        let header = try reader.read(at: offset, count: Int(min(byteCount, 32)))
        guard header.count >= 28 else { throw FormatFailure.notRecognised }
        let is64: Bool, big: Bool
        switch [UInt8](header.prefix(4)) {
        case [0xCF, 0xFA, 0xED, 0xFE]: (is64, big) = (true, false)
        case [0xCE, 0xFA, 0xED, 0xFE]: (is64, big) = (false, false)
        case [0xFE, 0xED, 0xFA, 0xCF]: (is64, big) = (true, true)
        case [0xFE, 0xED, 0xFA, 0xCE]: (is64, big) = (false, true)
        default: throw FormatFailure.notRecognised
        }
        guard byteCount >= (is64 ? 32 : 28) else { throw FormatFailure.damaged("its Mach-O header is truncated") }
        let cpuType = try Int32(bitPattern: header.integer(at: 4, bigEndian: big))
        let cpuSubtype = try Int32(bitPattern: header.integer(at: 8, bigEndian: big))
        var slice = try Slice(
            cpuType: cpuType, cpuSubtype: cpuSubtype, architecture: architectureName(cpuType: cpuType, cpuSubtype: cpuSubtype),
            fileType: FileType(rawValue: header.integer(at: 12, bigEndian: big)),
            isSixtyFourBit: is64, isBigEndian: big, offset: offset, byteCount: byteCount,
            uuid: nil, linkedLibraries: [], installName: nil, isCodeSigned: false,
        )
        try walkCommands(reader, at: offset, byteCount: byteCount, is64: is64, bigEndian: big) { cmd, commands, cursor, size in
            func word(_ off: Int) throws -> UInt32 {
                try commands.integer(at: cursor + off, bigEndian: big)
            }
            switch cmd {
            case 0x1B where size >= 24:
                let b = commands.subdata(in: cursor + 8 ..< cursor + 24)
                slice.uuid = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
            case 0x0C, 0x8000_0018, 0x8000_001F, 0x8000_0023:
                if let name = try dylibName(commands, at: cursor, size: size, bigEndian: big) {
                    slice.linkedLibraries.append(name)
                }
            case 0x0D:
                slice.installName = try dylibName(commands, at: cursor, size: size, bigEndian: big)
            case 0x1D where size >= 16:
                let dataOffset = try Int64(word(8)), dataByteCount = try Int64(word(12))
                slice.isCodeSigned = true
                if dataByteCount > 0, dataOffset + dataByteCount <= byteCount {
                    slice.signature = SignatureLocation(offset: offset + dataOffset, byteCount: dataByteCount)
                }
            default: break
            }
        }
        return slice
    }

    private static func walkCommands(
        _ reader: ByteReader,
        at offset: Int64,
        byteCount: Int64,
        is64: Bool,
        bigEndian big: Bool,
        _ body: (UInt32, Data, Int, Int) throws -> Void,
    ) throws {
        let headerSize = is64 ? 32 : 28
        let header = try reader.read(at: offset, count: headerSize)
        let commandCount: UInt32 = try header.integer(at: 16, bigEndian: big)
        let commandsByteCount: UInt32 = try header.integer(at: 20, bigEndian: big)
        guard Int64(commandsByteCount) <= min(byteCount - Int64(headerSize), maximumLoadCommandByteCount) else {
            throw FormatFailure.damaged("its header describes more data than the file holds")
        }
        guard commandCount <= 16384, UInt64(commandCount) * 8 <= commandsByteCount else {
            throw FormatFailure.damaged("its header is too large to read")
        }
        let commands = try reader.read(at: offset + Int64(headerSize), count: Int(commandsByteCount))
        var cursor = 0
        for _ in 0 ..< commandCount {
            guard cursor + 8 <= commands.count else { throw FormatFailure.damaged("its load command list is truncated") }
            let command: UInt32 = try commands.integer(at: cursor, bigEndian: big)
            let size = try Int(commands.integer(at: cursor + 4, bigEndian: big) as UInt32)
            guard size >= 8, size % (is64 ? 8 : 4) == 0, size <= commands.count - cursor else {
                throw FormatFailure.damaged("part of its header is the wrong size")
            }
            try body(command, commands, cursor, size)
            cursor += size
        }
        guard cursor == commands.count else { throw FormatFailure.damaged("its load commands do not match the header") }
    }

    private static func dylibName(_ commands: Data, at cursor: Int, size: Int, bigEndian: Bool) throws -> String? {
        guard size >= 24 else { return nil }
        let nameOffset = try Int(commands.integer(at: cursor + 8, bigEndian: bigEndian) as UInt32)
        guard nameOffset >= 12, nameOffset < size else { return nil }
        return try commands.string(at: cursor + nameOffset, count: size - nameOffset)
    }

    private static func versionString(_ value: UInt32) -> String {
        "\(value >> 16).\((value >> 8) & 255).\(value & 255)"
    }

    private static let maximumLoadCommandByteCount: Int64 = 16 * 1024 * 1024
}

/// The name `lipo` prints (`NXGetArchInfoFromCpuType` does not exist on iOS).
public func architectureName(cpuType: Int32, cpuSubtype: Int32) -> String {
    let subtype = cpuSubtype & 0x00FF_FFFF
    switch (cpuType, subtype) {
    case (0x0100_000C, 1): return "arm64v8"
    case (0x0100_000C, 2): return "arm64e"
    case (0x0200_000C, 1): return "arm64_32"
    case (0x0000_000C, 6): return "armv6"
    case (0x0000_000C, 9): return "armv7"
    case (0x0000_000C, 11): return "armv7s"
    case (0x0000_000C, 12): return "armv7k"
    case (0x0100_0007, 3): return "x86_64"
    case (0x0100_0007, 8): return "x86_64h"
    case (0x0000_0007, _): return "i386"
    case (0x0000_000C, _): return "arm"
    case (0x0100_000C, _): return "arm64"
    default: return "cputype \(cpuType) subtype \(subtype)"
    }
}
