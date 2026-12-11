// MachOReader — minimal, self-contained Mach-O reader: thin/fat, 64-bit slices,
// segments, sections, LC_SYMTAB and LC_UUID. MIT, see the repository LICENSE.

import Darwin
import Foundation

public enum MachOError: Error, CustomStringConvertible {
    case system(String, Int32), notMachO, unsupported(String), truncated(String)

    public var description: String {
        switch self {
        case let .system(call, code): "\(call): \(String(cString: strerror(code)))"
        case .notMachO: "not a Mach-O file"
        case let .unsupported(what): what
        case let .truncated(what): "truncated or malformed: \(what)"
        }
    }
}

/// A file read-only mapped into memory.
public final class MappedFile: @unchecked Sendable {
    public let bytes: UnsafeRawBufferPointer
    private static let maxBytes = 4 << 30

    public init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw MachOError.system("fstat", errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw MachOError.unsupported("not a regular file") }
        guard info.st_size > 0 else { throw MachOError.notMachO }
        guard info.st_size <= off_t(Self.maxBytes) else { throw MachOError.unsupported("file is larger than \(Self.maxBytes) bytes") }
        let size = Int(info.st_size)
        guard let base = mmap(nil, size, PROT_READ, MAP_PRIVATE, descriptor, 0), base != MAP_FAILED else {
            throw MachOError.system("mmap", errno)
        }
        bytes = UnsafeRawBufferPointer(start: base, count: size)
    }

    public convenience init(path: String) throws {
        guard !path.utf8.contains(0) else { throw MachOError.unsupported("path contains NUL") }
        guard let resolved = realpath(path, nil) else { throw MachOError.system(path, errno) }
        defer { free(resolved) }
        let fd = open(resolved, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw MachOError.system(String(cString: resolved), errno) }
        defer { close(fd) }
        try self.init(descriptor: fd)
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress), bytes.count) }
}

struct ByteReader {
    let bytes: UnsafeRawBufferPointer

    func read<T: FixedWidthInteger>(_ offset: Int, _: T.Type = T.self, bigEndian: Bool = false) throws -> T {
        guard offset >= 0, offset <= bytes.count - MemoryLayout<T>.size else { throw MachOError.truncated("read at \(offset)") }
        let raw = bytes.loadUnaligned(fromByteOffset: offset, as: T.self)
        return bigEndian ? T(bigEndian: raw) : T(littleEndian: raw)
    }

    func fixedString(_ offset: Int, length: Int) throws -> String {
        guard offset >= 0, length >= 0, offset <= bytes.count - length else { throw MachOError.truncated("name at \(offset)") }
        let end = bytes[offset ..< offset + length].firstIndex(of: 0) ?? (offset + length)
        return String(decoding: bytes[offset ..< end], as: UTF8.self)
    }

    func cString(_ offset: Int, limit: Int) -> String? {
        guard offset >= 0, offset < limit, limit <= bytes.count, let end = bytes[offset ..< limit].firstIndex(of: 0) else { return nil }
        return String(decoding: bytes[offset ..< end], as: UTF8.self)
    }
}

/// A Mach-O file: one slice, or several in a fat container.
public struct MachOFile {
    public let file: MappedFile
    public let slices: [MachOSlice]

    public init(_ file: MappedFile) throws {
        self.file = file
        let reader = ByteReader(bytes: file.bytes)
        let magic = try reader.read(0, UInt32.self, bigEndian: true)
        guard magic == 0xCAFE_BABE || magic == 0xCAFE_BABF else {
            slices = try [MachOSlice(bytes: file.bytes)]
            return
        }
        let wide = magic == 0xCAFE_BABF
        let count = try Int(reader.read(4, UInt32.self, bigEndian: true))
        guard (1 ... 32).contains(count) else { throw MachOError.notMachO } // rejects Java class files sharing 0xCAFEBABE
        slices = try (0 ..< count).map { i in
            let e = 8 + i * (wide ? 32 : 20)
            let off: UInt64 = try wide ? reader.read(e + 8, bigEndian: true) : UInt64(reader.read(e + 8, UInt32.self, bigEndian: true))
            let len: UInt64 = try wide ? reader.read(e + 16, bigEndian: true) : UInt64(reader.read(e + 12, UInt32.self, bigEndian: true))
            guard off < UInt64(file.bytes.count), len <= UInt64(file.bytes.count) - off else { throw MachOError.truncated("fat slice \(i)") }
            return try MachOSlice(bytes: UnsafeRawBufferPointer(rebasing: file.bytes[Int(off) ..< Int(off + len)]))
        }
    }

    public func slice(arch: String?) throws -> MachOSlice {
        if let arch {
            guard let match = slices.first(where: { $0.architecture == arch }) else { throw MachOError.unsupported("no \(arch) slice in this file") }
            return match
        }
        return slices.first { $0.architecture == "arm64e" } ?? slices.first { $0.architecture == "arm64" } ?? slices[0]
    }
}

public struct MachOSection: Hashable, Sendable {
    public let segment, name: String
    public let address, size: UInt64
    public let flags: UInt32
    /// S_ATTR_PURE_INSTRUCTIONS or S_ATTR_SOME_INSTRUCTIONS.
    public var containsCode: Bool {
        flags & 0x8000_0400 != 0
    }
}

public struct MachOSegment: Hashable, Sendable {
    public let name: String
    public let address, fileOffset, fileSize: UInt64
}

public struct MachOSymbol: Hashable, Sendable {
    public enum Kind: Sendable { case defined, undefined, absolute, indirect, preboundUndefined }
    public let name: String
    public let address: UInt64
    public let kind: Kind
    public let isExternal: Bool
    /// 1-based section ordinal, 0 when the symbol has none.
    public let section: UInt8
    public var isUndefined: Bool {
        kind == .undefined || kind == .preboundUndefined
    }
}

/// One architecture's image.
public struct MachOSlice {
    public let bytes: UnsafeRawBufferPointer
    public let cpuType, cpuSubtype: Int32
    public let segments: [MachOSegment]
    public let sections: [MachOSection]
    public let symbols: [MachOSymbol]
    public let uuid: UUID?

    public static let cpuTypeARM64: Int32 = 0x0100_000C
    public static let cpuTypeX86_64: Int32 = 0x0100_0007
    public static let cpuTypeARM64_32: Int32 = 0x0200_000C

    init(bytes: UnsafeRawBufferPointer) throws {
        self.bytes = bytes
        let r = ByteReader(bytes: bytes)
        switch try r.read(0, UInt32.self) {
        case 0xFEED_FACF: break // MH_MAGIC_64
        case 0xFEED_FACE: throw MachOError.unsupported("32-bit Mach-O is not supported")
        case 0xCFFA_EDFE, 0xCEFA_EDFE: throw MachOError.unsupported("big-endian Mach-O is not supported")
        default: throw MachOError.notMachO
        }
        cpuType = try Int32(bitPattern: r.read(4))
        cpuSubtype = try Int32(bitPattern: r.read(8))
        let cmdCount = try Int(r.read(16, UInt32.self))
        let cmdBytes = try Int(r.read(20, UInt32.self))
        guard cmdBytes <= bytes.count - 32, cmdCount <= cmdBytes / 8 else { throw MachOError.truncated("load commands") }

        var segments: [MachOSegment] = [], sections: [MachOSection] = [], uuid: UUID?
        var symtab: (off: Int, count: Int, str: Int, strSize: Int)?
        var off = 32
        let end = 32 + cmdBytes
        for _ in 0 ..< cmdCount {
            guard off + 8 <= end else { throw MachOError.truncated("load command at \(off)") }
            let cmd: UInt32 = try r.read(off)
            let size = try Int(r.read(off + 4, UInt32.self))
            guard size >= 8, size <= end - off else { throw MachOError.truncated("load command size at \(off)") }
            switch cmd {
            case 0x19: // LC_SEGMENT_64
                guard size >= 72 else { throw MachOError.truncated("segment") }
                let name = try r.fixedString(off + 8, length: 16)
                let nsect = try Int(r.read(off + 64, UInt32.self))
                guard nsect <= (size - 72) / 80 else { throw MachOError.truncated("sections of \(name)") }
                try segments.append(MachOSegment(name: name, address: r.read(off + 24), fileOffset: r.read(off + 40), fileSize: r.read(off + 48)))
                for i in 0 ..< nsect {
                    let b = off + 72 + i * 80
                    try sections.append(MachOSection(segment: r.fixedString(b + 16, length: 16), name: r.fixedString(b, length: 16),
                                                     address: r.read(b + 32), size: r.read(b + 40), flags: r.read(b + 64)))
                }
            case 0x2: // LC_SYMTAB
                guard size >= 24 else { throw MachOError.truncated("symtab") }
                symtab = try (Int(r.read(off + 8, UInt32.self)), Int(r.read(off + 12, UInt32.self)),
                              Int(r.read(off + 16, UInt32.self)), Int(r.read(off + 20, UInt32.self)))
            case 0x1B: // LC_UUID
                guard size >= 24 else { throw MachOError.truncated("uuid") }
                uuid = UUID(uuid: bytes.loadUnaligned(fromByteOffset: off + 8, as: uuid_t.self))
            default: break
            }
            off += size
        }

        var symbols: [MachOSymbol] = []
        if let st = symtab {
            guard st.str >= 0, st.strSize >= 0, st.str <= bytes.count - st.strSize,
                  st.off >= 0, st.count <= (bytes.count - st.off) / 16 else { throw MachOError.truncated("symbol table") }
            let kindByBits: [UInt8: MachOSymbol.Kind] = [0x0: .undefined, 0x2: .absolute, 0xA: .indirect, 0xC: .preboundUndefined, 0xE: .defined]
            symbols.reserveCapacity(st.count)
            for i in 0 ..< st.count {
                let e = st.off + i * 16
                let type: UInt8 = try r.read(e + 4)
                guard type & 0xE0 == 0, let kind = kindByBits[type & 0x0E] else { continue }
                let strIdx = try Int(r.read(e, UInt32.self))
                guard let name = r.cString(st.str + strIdx, limit: st.str + st.strSize), !name.isEmpty else { continue }
                try symbols.append(MachOSymbol(name: name, address: r.read(e + 8), kind: kind, isExternal: type & 0x01 != 0, section: r.read(e + 5)))
            }
        }
        (self.segments, self.sections, self.symbols, self.uuid) = (segments, sections, symbols, uuid)
    }

    public var architecture: String {
        switch cpuType {
        case Self.cpuTypeARM64: cpuSubtype & 0x00FF_FFFF == 2 ? "arm64e" : "arm64"
        case Self.cpuTypeX86_64: "x86_64"
        case Self.cpuTypeARM64_32: "arm64_32"
        default: String(format: "cputype 0x%x", cpuType)
        }
    }

    public func section(containing address: UInt64) -> MachOSection? {
        sections.first { address >= $0.address && address - $0.address < $0.size }
    }

    public func bytes(atAddress address: UInt64, maxCount: Int) throws -> UnsafeRawBufferPointer {
        guard let seg = segments.first(where: { address >= $0.address && address - $0.address < $0.fileSize }) else {
            throw MachOError.unsupported(String(format: "0x%llx is not inside any segment's file contents", address))
        }
        let delta = address - seg.address
        let start = seg.fileOffset + delta
        let count = min(UInt64(max(0, maxCount)), seg.fileSize - delta)
        guard start <= UInt64(bytes.count), count <= UInt64(bytes.count) - start else { throw MachOError.truncated("segment \(seg.name)") }
        return UnsafeRawBufferPointer(rebasing: bytes[Int(start) ..< Int(start + count)])
    }

    public func symbolIndex() -> MachOSymbolIndex {
        MachOSymbolIndex(symbols: symbols)
    }
}

/// Address → nearest preceding defined symbol.
public struct MachOSymbolIndex {
    private let sorted: [MachOSymbol]
    private let exact: [UInt64: MachOSymbol]
    private let byName: [String: MachOSymbol]

    init(symbols: [MachOSymbol]) {
        let defined = symbols.filter { $0.kind == .defined }
        sorted = defined.sorted { $0.address == $1.address ? $0.name < $1.name : $0.address < $1.address }
        var exact: [UInt64: MachOSymbol] = [:]
        for s in sorted where exact[s.address] == nil || (s.isExternal && exact[s.address]?.isExternal == false) {
            exact[s.address] = s
        }
        self.exact = exact
        byName = Dictionary(defined.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public func symbol(at address: UInt64) -> MachOSymbol? {
        exact[address]
    }

    public func symbol(named name: String) -> MachOSymbol? {
        byName[name] ?? byName["_" + name]
    }

    public func nearest(_ address: UInt64) -> (symbol: MachOSymbol, offset: UInt64)? {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            (low, high) = sorted[mid].address <= address ? (mid + 1, high) : (low, mid)
        }
        guard low > 0 else { return nil }
        let best = exact[sorted[low - 1].address] ?? sorted[low - 1]
        return (best, address - best.address)
    }
}
