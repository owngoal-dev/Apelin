// Ported from Xrash (XrashKit/Sources/XrashSymbols/DWARFLineTable.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

/// Runs `__DWARF,__debug_line` (DWARF v2–v5, 32/64-bit) into searchable address → file:line rows.
struct DWARFLineTable: Sendable {
    struct Location: Sendable, Equatable {
        var file: String
        var line: Int
    }

    private struct Row { var address: UInt64; var file, line: Int32 }
    private struct Sequence { var start, end: UInt64; var rows: Range<Int> }
    private struct Header {
        var minimumInstructionLength: UInt64 = 1
        var maximumOperationsPerInstruction: UInt64 = 1
        var lineBase: Int64 = 0
        var lineRange: UInt64 = 1
        var opcodeBase: UInt8 = 1
        var standardOpcodeLengths: [UInt8] = []
        var addressSize = 8
        var fileIndices: [Int] = []
    }

    private var rows: [Row] = []
    private var sequences: [Sequence] = []
    private var files: [String] = []

    var isEmpty: Bool {
        sequences.isEmpty
    }

    init(debugLine: Data, debugLineStr: Data? = nil, debugStr: Data? = nil) {
        var cursor = 0
        while cursor + 4 <= debugLine.count {
            guard var header = try? ByteReader(debugLine, start: cursor),
                  let first = try? header.integer(UInt32.self)
            else { return }
            var isDWARF64 = false
            var length = UInt64(first)
            if first == 0xFFFF_FFFF {
                isDWARF64 = true
                guard let wide = try? header.integer(UInt64.self) else { return }
                length = wide
            } else if first >= 0xFFFF_FFF0 {
                return
            }
            let bodyStart = cursor + header.offset
            guard length > 0, length <= UInt64(debugLine.count - bodyStart) else { return }
            let unitEnd = bodyStart + Int(length)
            try? readUnit(debugLine, from: bodyStart, to: unitEnd, isDWARF64: isDWARF64, debugLineStr: debugLineStr, debugStr: debugStr)
            cursor = unitEnd
        }
        sequences.sort { $0.start < $1.start }
    }

    func lookup(address: UInt64) -> Location? {
        guard let sequence = sequence(containing: address) else { return nil }
        var low = sequence.rows.lowerBound, high = sequence.rows.upperBound
        while low < high {
            let middle = low + (high - low) / 2
            if rows[middle].address <= address {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > sequence.rows.lowerBound else { return nil }
        let row = rows[low - 1]
        let file = Int(row.file)
        guard files.indices.contains(file) else { return nil }
        return Location(file: files[file], line: Int(row.line))
    }

    private func sequence(containing address: UInt64) -> Sequence? {
        var low = 0, high = sequences.count
        while low < high {
            let middle = low + (high - low) / 2
            if sequences[middle].start <= address {
                low = middle + 1
            } else {
                high = middle
            }
        }
        var index = low - 1
        while index >= 0 {
            if address < sequences[index].end {
                return sequences[index]
            }
            index -= 1
            if low - index > 8 {
                return nil
            }
        }
        return nil
    }

    private mutating func readUnit(_ section: Data, from start: Int, to end: Int, isDWARF64: Bool, debugLineStr: Data?, debugStr: Data?) throws {
        var reader = try ByteReader(section, start: start, count: end - start)
        let version = try reader.integer(UInt16.self)
        guard (2 ... 5).contains(version) else { return }

        var header = Header()
        if version >= 5 {
            header.addressSize = try Int(reader.byte())
            guard header.addressSize == 4 || header.addressSize == 8 else { return }
            try reader.skip(1) // segment_selector_size
        }
        let headerLength = try isDWARF64 ? reader.integer(UInt64.self) : UInt64(reader.integer(UInt32.self))
        guard headerLength <= UInt64(reader.remaining) else { throw ByteReader.Failure.outOfBounds }
        let programStart = reader.offset + Int(headerLength)

        header.minimumInstructionLength = try UInt64(reader.byte())
        if version >= 4 {
            header.maximumOperationsPerInstruction = try UInt64(reader.byte())
        }
        try reader.skip(1) // default_is_stmt
        header.lineBase = try Int64(Int8(bitPattern: reader.byte()))
        header.lineRange = try UInt64(reader.byte())
        header.opcodeBase = try reader.byte()
        guard header.lineRange > 0, header.minimumInstructionLength > 0,
              header.maximumOperationsPerInstruction > 0, header.opcodeBase > 0
        else { return }
        header.standardOpcodeLengths = try (1 ..< Int(header.opcodeBase)).map { _ in try reader.byte() }

        if version >= 5 {
            try readVersion5Files(&reader, into: &header, isDWARF64: isDWARF64, debugLineStr: debugLineStr, debugStr: debugStr)
        } else {
            try readEarlyFiles(&reader, into: &header)
        }
        try reader.seek(to: programStart)
        try runProgram(&reader, header: header)
    }

    private func directoryJoined(_ directory: String?, _ name: String) -> String {
        guard let directory, !directory.isEmpty, !name.hasPrefix("/") else { return name }
        return directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    private mutating func readEarlyFiles(_ reader: inout ByteReader, into header: inout Header) throws {
        var directories = [""]
        while true {
            let entry = try reader.cString()
            if entry.isEmpty {
                break
            }
            directories.append(entry)
        }
        // DWARF 2–4 number files from 1; slot 0 is the compilation unit's own file (not in this table).
        header.fileIndices = [-1]
        while true {
            let name = try reader.cString()
            if name.isEmpty {
                break
            }
            let directory = try Int(clamping: reader.unsignedLEB())
            _ = try reader.unsignedLEB() // mtime
            _ = try reader.unsignedLEB() // length
            header.fileIndices.append(files.count)
            files.append(directoryJoined(directories.indices.contains(directory) ? directories[directory] : nil, name))
        }
    }

    private mutating func readVersion5Files(_ reader: inout ByteReader, into header: inout Header, isDWARF64: Bool, debugLineStr: Data?, debugStr: Data?) throws {
        let directories = try readEntries(&reader, isDWARF64: isDWARF64, debugLineStr: debugLineStr, debugStr: debugStr).map(\.path)
        let entries = try readEntries(&reader, isDWARF64: isDWARF64, debugLineStr: debugLineStr, debugStr: debugStr)
        header.fileIndices = entries.map { entry in
            let directory = entry.directory.flatMap { directories.indices.contains($0) ? directories[$0] : nil }
            files.append(directoryJoined(directory, entry.path))
            return files.count - 1
        }
    }

    private func readEntries(_ reader: inout ByteReader, isDWARF64: Bool, debugLineStr: Data?, debugStr: Data?) throws -> [(path: String, directory: Int?)] {
        let formatCount = try Int(reader.byte())
        let formats: [(content: UInt64, form: UInt64)] = try (0 ..< formatCount).map { _ in
            try (reader.unsignedLEB(), reader.unsignedLEB())
        }
        let count = try Int(clamping: reader.unsignedLEB())
        guard count <= reader.remaining else { throw ByteReader.Failure.outOfBounds }

        var entries: [(path: String, directory: Int?)] = []
        entries.reserveCapacity(count)
        for _ in 0 ..< count {
            var path = "", directory: Int?
            for format in formats {
                let value = try readForm(&reader, form: format.form, isDWARF64: isDWARF64, debugLineStr: debugLineStr, debugStr: debugStr)
                if format.content == 1, case let .text(text) = value {
                    path = text
                }
                if format.content == 2, case let .number(index) = value {
                    directory = Int(clamping: index)
                }
            }
            entries.append((path, directory))
        }
        return entries
    }

    private enum FormValue { case text(String), number(UInt64), other }

    private func readForm(_ reader: inout ByteReader, form: UInt64, isDWARF64: Bool, debugLineStr: Data?, debugStr: Data?) throws -> FormValue {
        switch form {
        case 0x08: return try .text(reader.cString()) // DW_FORM_string
        case 0x0E, 0x1D, 0x1F: // strp, strp_sup, line_strp
            let offset = try isDWARF64 ? reader.integer(UInt64.self) : UInt64(reader.integer(UInt32.self))
            let section = form == 0x1F ? debugLineStr : debugStr
            guard let section, offset < UInt64(section.count),
                  var cursor = try? ByteReader(section, start: Int(offset)),
                  let text = try? cursor.cString()
            else { return .text("") }
            return .text(text)
        case 0x0F: return try .number(reader.unsignedLEB())
        case 0x0D: return try .number(UInt64(bitPattern: reader.signedLEB()))
        case 0x0B: return try .number(UInt64(reader.byte()))
        case 0x05: return try .number(UInt64(reader.integer(UInt16.self)))
        case 0x06: return try .number(UInt64(reader.integer(UInt32.self)))
        case 0x07: return try .number(reader.integer(UInt64.self))
        case 0x1E: try reader.skip(16); return .other
        case 0x09: try reader.skip(Int(clamping: reader.unsignedLEB())); return .other
        case 0x0A: try reader.skip(Int(reader.byte())); return .other
        default: throw ByteReader.Failure.outOfBounds
        }
    }

    private mutating func runProgram(_ reader: inout ByteReader, header: Header) throws {
        var address: UInt64 = 0, opIndex: UInt64 = 0, file = 1, line: Int64 = 1
        var sequenceStart = rows.count

        func advance(_ ops: UInt64) {
            if header.maximumOperationsPerInstruction == 1 {
                address &+= header.minimumInstructionLength &* ops
            } else {
                let total = opIndex &+ ops
                address &+= header.minimumInstructionLength &* (total / header.maximumOperationsPerInstruction)
                opIndex = total % header.maximumOperationsPerInstruction
            }
        }

        func emit() {
            let index = header.fileIndices.indices.contains(file) ? header.fileIndices[file] : -1
            rows.append(Row(address: address, file: Int32(clamping: index), line: Int32(clamping: line)))
        }

        while !reader.isAtEnd {
            let opcode = try reader.byte()
            if opcode >= header.opcodeBase {
                let adjusted = UInt64(opcode - header.opcodeBase)
                advance(adjusted / header.lineRange)
                line &+= header.lineBase &+ Int64(adjusted % header.lineRange)
                emit()
                continue
            }
            switch opcode {
            case 0:
                let length = try Int(clamping: reader.unsignedLEB())
                guard length > 0, length <= reader.remaining else { throw ByteReader.Failure.outOfBounds }
                let next = reader.offset + length
                switch try reader.byte() {
                case 1: // DW_LNE_end_sequence
                    emit()
                    if rows.count > sequenceStart + 1 {
                        sequences.append(Sequence(start: rows[sequenceStart].address, end: address, rows: sequenceStart ..< rows.count - 1))
                        rows.removeLast()
                    } else {
                        rows.removeSubrange(sequenceStart ..< rows.count)
                    }
                    sequenceStart = rows.count
                    (address, opIndex, file, line) = (0, 0, 1, 1)
                case 2: // DW_LNE_set_address
                    address = try header.addressSize == 8 ? reader.integer(UInt64.self) : UInt64(reader.integer(UInt32.self))
                    opIndex = 0
                case 3: // DW_LNE_define_file
                    _ = try reader.cString()
                    _ = try reader.unsignedLEB()
                    _ = try reader.unsignedLEB()
                    _ = try reader.unsignedLEB()
                default: break
                }
                try reader.seek(to: next)
            case 1: emit() // DW_LNS_copy
            case 2: try advance(reader.unsignedLEB())
            case 3: line &+= try reader.signedLEB()
            case 4: file = try Int(clamping: reader.unsignedLEB())
            case 8: advance(UInt64(255 - header.opcodeBase) / header.lineRange)
            case 9:
                address &+= try UInt64(reader.integer(UInt16.self))
                opIndex = 0
            default:
                let count = header.standardOpcodeLengths.indices.contains(Int(opcode) - 1) ? Int(header.standardOpcodeLengths[Int(opcode) - 1]) : 0
                for _ in 0 ..< count {
                    _ = try reader.unsignedLEB()
                }
            }
        }
        rows.removeSubrange(sequenceStart ..< rows.count)
    }
}
