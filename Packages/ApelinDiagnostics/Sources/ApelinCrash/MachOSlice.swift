// Ported from Xrash (XrashKit/Sources/XrashSymbols/MachOSlice.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

/// Bounds-checked 64-bit little-endian Mach-O slice reader (thin or fat).
struct MachOSlice: Sendable {
    enum Failure: Error, Equatable { case unreadable }

    let uuid: UUID?
    let textVMAddress: UInt64
    private let textVMSize: UInt64
    private let data: Data
    private let range: Range<Int>
    private let sections: [Section]
    private let symtab: (symOff: UInt32, nsyms: UInt32, strOff: UInt32, strSize: UInt32)?
    private let functionStarts: (offset: UInt32, size: UInt32)?

    private struct Section {
        let segment, name: String
        let offset: UInt32
        let size: UInt64
        let hasContents: Bool
    }

    static func slices(of data: Data) throws -> [MachOSlice] {
        var reader = try ByteReader(data)
        let magic: UInt32 = try reader.integer()
        switch magic {
        case 0xFEED_FACF: return try [MachOSlice(data, 0 ..< data.count)]
        case 0xFEED_FACE, 0xCFFA_EDFE, 0xCEFA_EDFE: return []
        case 0xBEBA_FECA, 0xBFBA_FECA: return try fatSlices(data, is64: magic == 0xBFBA_FECA)
        default: throw Failure.unreadable
        }
    }

    static func slice(of data: Data, uuid: UUID) -> MachOSlice? {
        (try? slices(of: data))?.first { $0.uuid == uuid }
    }

    private static func fatSlices(_ data: Data, is64: Bool) throws -> [MachOSlice] {
        var reader = try ByteReader(data)
        try reader.skip(4)
        let count = try reader.bigEndianInteger(UInt32.self)
        // Cap prevents treating Java class files (same magic) as huge fat archives.
        guard count > 0, count <= 32 else { throw Failure.unreadable }

        var slices: [MachOSlice] = []
        let stride = is64 ? 32 : 20
        for index in 0 ..< Int(count) {
            var arch = try ByteReader(data, start: 8 + index * stride, count: stride)
            try arch.skip(8)
            let offset: UInt64 = try is64 ? arch.bigEndianInteger() : UInt64(arch.bigEndianInteger(UInt32.self))
            let size: UInt64 = try is64 ? arch.bigEndianInteger() : UInt64(arch.bigEndianInteger(UInt32.self))
            guard offset <= UInt64(data.count), size <= UInt64(data.count) - offset else { throw Failure.unreadable }
            let start = Int(offset)
            let range = start ..< start + Int(size)
            guard range.count >= 32 else { continue }
            var head = try ByteReader(data, start: start)
            guard try head.integer(UInt32.self) == 0xFEED_FACF else { continue }
            try slices.append(MachOSlice(data, range))
        }
        return slices
    }

    private init(_ data: Data, _ range: Range<Int>) throws {
        guard range.count >= 32 else { throw Failure.unreadable }
        self.data = data
        self.range = range

        var header = try ByteReader(data, start: range.lowerBound, count: range.count)
        guard try header.integer(UInt32.self) == 0xFEED_FACF else { throw Failure.unreadable }
        try header.skip(12) // cputype, cpusubtype, filetype
        let commandCount = try header.integer(UInt32.self)
        let commandsSize = try Int(header.integer(UInt32.self))
        guard commandsSize <= range.count - 32, commandCount <= 16384, Int(commandCount) * 8 <= commandsSize else {
            throw Failure.unreadable
        }

        var uuid: UUID?
        var textVMAddress: UInt64 = 0, textVMSize: UInt64 = 0
        var sections: [Section] = []
        var symtab: (UInt32, UInt32, UInt32, UInt32)?
        var functionStarts: (UInt32, UInt32)?

        var commands = try ByteReader(data, start: range.lowerBound + 32, count: commandsSize)
        for _ in 0 ..< commandCount {
            let commandStart = commands.offset
            guard commands.remaining >= 8 else { throw Failure.unreadable }
            let kind = try commands.integer(UInt32.self)
            let size = try Int(commands.integer(UInt32.self))
            guard size >= 8, size % 8 == 0, size <= commandsSize - commandStart else { throw Failure.unreadable }
            var body = try ByteReader(data, start: range.lowerBound + 32 + commandStart, count: size)
            try body.skip(8)

            switch kind {
            case 0x1B: // LC_UUID
                guard size >= 24 else { throw Failure.unreadable }
                let f = try body.bytes(16)
                uuid = UUID(uuid: (f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8], f[9], f[10], f[11], f[12], f[13], f[14], f[15]))

            case 0x19: // LC_SEGMENT_64
                guard size >= 72 else { throw Failure.unreadable }
                let name = try body.paddedName(16)
                let vmAddress = try body.integer(UInt64.self)
                let vmSize = try body.integer(UInt64.self)
                let fileOffset = try body.integer(UInt64.self)
                let fileSize = try body.integer(UInt64.self)
                guard fileOffset <= UInt64(range.count), fileSize <= UInt64(range.count) - fileOffset else {
                    throw Failure.unreadable
                }
                try body.skip(8) // maxprot, initprot
                let sectionCount = try Int(body.integer(UInt32.self))
                guard sectionCount <= (size - 72) / 80 else { throw Failure.unreadable }
                if name == "__TEXT" {
                    (textVMAddress, textVMSize) = (vmAddress, vmSize)
                }
                try body.skip(4) // flags
                for _ in 0 ..< sectionCount {
                    let sect = try body.paddedName(16)
                    let seg = try body.paddedName(16)
                    try body.skip(8) // addr
                    let sectSize = try body.integer(UInt64.self)
                    let sectOff = try body.integer(UInt32.self)
                    try body.skip(12) // align, reloff, nreloc
                    let flags = try body.integer(UInt32.self)
                    try body.skip(12) // reserved1..3
                    sections.append(Section(segment: seg, name: sect, offset: sectOff, size: sectSize, hasContents: flags & 0xFF != 0x01))
                }

            case 0x02: // LC_SYMTAB
                guard size >= 24 else { throw Failure.unreadable }
                symtab = try (body.integer(), body.integer(), body.integer(), body.integer())

            case 0x26: // LC_FUNCTION_STARTS
                guard size >= 16 else { throw Failure.unreadable }
                functionStarts = try (body.integer(), body.integer())

            default: break
            }
            try commands.seek(to: commandStart + size)
        }

        self.uuid = uuid
        self.textVMAddress = textVMAddress
        self.textVMSize = textVMSize
        self.sections = sections
        self.symtab = symtab
        self.functionStarts = functionStarts
    }

    func section(segment: String, name: String) -> Data? {
        guard let section = sections.first(where: { $0.segment == segment && $0.name == name }),
              section.hasContents, section.size > 0, section.size <= UInt64(range.count),
              UInt64(section.offset) <= UInt64(range.count) - section.size
        else { return nil }
        let start = data.startIndex + range.lowerBound + Int(section.offset)
        return data.subdata(in: start ..< start + Int(section.size))
    }

    func symbolTable() -> SymbolTable {
        var entries: [SymbolTable.Entry] = []
        entries.reserveCapacity(1024)
        appendSymbols(to: &entries)
        appendFunctionStarts(to: &entries)
        if textVMSize > 0 {
            entries.append(SymbolTable.Entry(offset: textVMSize, name: nil))
        }
        return SymbolTable(entries: entries)
    }

    private func appendSymbols(to entries: inout [SymbolTable.Entry]) {
        guard let symtab else { return }
        let symbolBytes = Int(symtab.nsyms) * 16
        guard Int(symtab.symOff) <= range.count, symbolBytes <= range.count - Int(symtab.symOff),
              Int(symtab.strOff) <= range.count, Int(symtab.strSize) <= range.count - Int(symtab.strOff),
              var symbols = try? ByteReader(data, start: range.lowerBound + Int(symtab.symOff), count: symbolBytes),
              let strings = try? ByteReader(data, start: range.lowerBound + Int(symtab.strOff), count: Int(symtab.strSize))
        else { return }

        for _ in 0 ..< Int(symtab.nsyms) {
            guard let nameIndex = try? symbols.integer(UInt32.self),
                  let type = try? symbols.byte(),
                  let sectionNumber = try? symbols.byte(),
                  (try? symbols.skip(2)) != nil,
                  let value = try? symbols.integer(UInt64.self)
            else { return }
            // Skip N_STAB entries (0xE0) and keep only section-defined symbols (0x0E).
            guard type & 0xE0 == 0, type & 0x0E == 0x0E, sectionNumber != 0, value >= textVMAddress else { continue }
            var name = strings
            guard (try? name.seek(to: Int(nameIndex))) != nil, let text = try? name.cString(), !text.isEmpty else { continue }
            entries.append(SymbolTable.Entry(offset: value - textVMAddress, name: text))
        }
    }

    private func appendFunctionStarts(to entries: inout [SymbolTable.Entry]) {
        guard let functionStarts,
              Int(functionStarts.offset) <= range.count,
              Int(functionStarts.size) <= range.count - Int(functionStarts.offset),
              var reader = try? ByteReader(data, start: range.lowerBound + Int(functionStarts.offset), count: Int(functionStarts.size))
        else { return }

        var address = textVMAddress
        while !reader.isAtEnd {
            guard let delta = try? reader.unsignedLEB(), delta > 0 else { return }
            address &+= delta
            guard address >= textVMAddress else { return }
            entries.append(SymbolTable.Entry(offset: address - textVMAddress, name: nil))
        }
    }
}
