import ApelinToolExtension
import Capstone
import Darwin
import Foundation
import MachOReader

/// The disassembler extension's tools: `disassemble` and `symbols`.
public enum DisassemblerTools {
    static let id = "wiki.qaq.apelin.agent-tools.disassembler", version = "1.1.0"
    static let maxInstructions = 1000, maxSymbols = 5000, maxBinaryBytes = 1 << 30, maxListingBytes = 32 << 20

    private static func prop(_ type: String, _ description: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
        .object(["type": .string(type), "description": .string(description)].merging(extra) { _, new in new })
    }

    private static func descriptor(_ name: String, _ description: String, required: [JSONValue], properties: [String: JSONValue]) -> ToolDescriptor {
        ToolDescriptor(name: name, description: description,
                       parameters: ["type": "object", "properties": .object(properties), "required": .array(required), "additionalProperties": false],
                       risk: .readOnly, timeoutSeconds: 30)
    }

    static let binaryParameter = prop("string", "Path to a Mach-O file (thin or fat) this process can read.", ["minLength": 1])
    static let archParameter = prop("string", "Slice of a fat file to read. Defaults to arm64e, then arm64, then the first slice.",
                                    ["enum": ["arm64", "arm64e", "x86_64"]])

    static let disassembleDescriptor = descriptor(
        "disassemble",
        "Disassemble instructions from a Mach-O binary with Capstone, starting at a virtual address or a symbol. "
            + "Lines show address, bytes, instruction, and the symbol a branch lands on.",
        required: ["binary", "address"],
        properties: [
            "binary": binaryParameter,
            "address": prop("string", "Start: a virtual address in hex (0x100003f50) or decimal, or a symbol name (_main or main).", ["minLength": 1]),
            "count": prop("integer", "Instructions to disassemble. Default 32.", ["minimum": 1, "maximum": .number(Double(maxInstructions))]),
            "arch": archParameter,
        ],
    )

    static let symbolsDescriptor = descriptor(
        "symbols",
        "List the symbol table (LC_SYMTAB) of a Mach-O binary, nm-style, sorted by address.",
        required: ["binary"],
        properties: [
            "binary": binaryParameter,
            "filter": prop("string", "Only symbols whose name contains this text (case-insensitive)."),
            "kind": prop("string", "Defined, undefined (imports), or all. Default all.", ["enum": ["all", "defined", "undefined"]]),
            "limit": prop("integer", "Symbols to return. Default 200.", ["minimum": 1, "maximum": .number(Double(maxSymbols))]),
            "offset": prop("integer", "Matching symbols to skip, for paging. Default 0.", ["minimum": 0]),
            "arch": archParameter,
            "output": prop("string", "text: the page inline (default). file: every matching symbol, unpaged, as a text/plain attachment, with a one-line summary inline.",
                           ["enum": ["text", "file"]]),
        ],
    )

    public static func server() -> ToolExtensionServer {
        ToolExtensionServer(
            peer: ToolPeer(name: id, version: version),
            tools: [ToolHandler(disassembleDescriptor) { try disassemble($0) }, ToolHandler(symbolsDescriptor) { try symbols($0) }],
            limits: ToolProtocolLimits(maxAttachmentBytes: maxBinaryBytes),
        )
    }

    // MARK: - Tools

    static func disassemble(_ call: ToolCallContext) throws -> ToolOutput {
        let (image, label) = try openBinary(call)
        let slice = try image.slice(arch: call.arguments["arch"]?.stringValue)
        let index = slice.symbolIndex()
        let count = call.arguments["count"]?.intValue ?? 32
        let start = try resolveAddress(call.arguments["address"]?.stringValue ?? "", index: index)
        try call.checkCancellation()

        let (arch, mode, strideBytes): (cs_arch, cs_mode, Int) = switch slice.cpuType {
        case MachOSlice.cpuTypeARM64: (CS_ARCH_AARCH64, CS_MODE_LITTLE_ENDIAN, 4)
        case MachOSlice.cpuTypeX86_64: (CS_ARCH_X86, CS_MODE_64, 15)
        default: throw ToolFailure("cannot disassemble \(slice.architecture)")
        }
        let disassembler = try Disassembler(arch: arch, mode: mode)
        disassembler.skipData = true
        let instructions = try disassembler.disassemble(code: slice.bytes(atAddress: start, maxCount: count * strideBytes), address: start, count: count)
        guard !instructions.isEmpty else { throw ToolFailure(String(format: "no instructions decoded at 0x%llx", start)) }

        let secSuffix = slice.section(containing: start).map { ", \($0.segment),\($0.name)" + ($0.containsCode ? "" : " — not a code section") } ?? ""
        var lines = ["\(label) (\(slice.architecture))\(secSuffix)"]
        if let nearest = index.nearest(start), nearest.offset != 0 {
            lines.append(String(format: "%@+0x%llx:", nearest.symbol.name, nearest.offset))
        }
        for insn in instructions {
            if let symbol = index.symbol(at: insn.address) {
                lines.append("\(symbol.name):")
            }
            let bytes = insn.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            let operands = insn.operandString.isEmpty ? "" : " \(insn.operandString)"
            let comment = branchTarget(insn).flatMap { describe($0, index: index, slice: slice) }.map { "  ; \($0)" } ?? ""
            lines.append(String(format: "0x%llx  ", insn.address)
                + bytes.padding(toLength: max(bytes.count, 12), withPad: " ", startingAt: 0)
                + "  \(insn.mnemonic)\(operands)\(comment)")
        }
        if instructions.count < count {
            lines.append("(\(instructions.count) of \(count): the segment's file contents end here)")
        }
        return .text(lines.joined(separator: "\n"))
    }

    static func symbols(_ call: ToolCallContext) throws -> ToolOutput {
        let (image, label) = try openBinary(call)
        let slice = try image.slice(arch: call.arguments["arch"]?.stringValue)
        let filter = call.arguments["filter"]?.stringValue?.lowercased()
        let kind = call.arguments["kind"]?.stringValue ?? "all"
        let limit = call.arguments["limit"]?.intValue ?? 200, offset = call.arguments["offset"]?.intValue ?? 0

        let matching = slice.symbols.filter { s in
            (kind != "defined" || s.kind == .defined) && (kind != "undefined" || s.isUndefined)
                && (filter.map { $0.isEmpty || s.name.lowercased().contains($0) } ?? true)
        }.sorted { $0.address == $1.address ? $0.name < $1.name : $0.address < $1.address }
        try call.checkCancellation()

        let heading = "\(label) (\(slice.architecture))" + (slice.uuid.map { ", UUID \($0.uuidString)" } ?? "")
        if call.arguments["output"]?.stringValue == "file" {
            let lines = [heading, "\(matching.count) matching symbols"] + matching.map { symbolLine($0, slice: slice) }
            let name = (label as NSString).lastPathComponent + ".symbols.txt"
            let file = try listingFile(lines.joined(separator: "\n") + "\n", name: name)
            return ToolOutput([.text("\(matching.count) matching symbols of \(heading), in the attached \(name)"), .file(file)])
        }

        let page = matching.dropFirst(offset).prefix(limit)
        var lines = [heading, matching.isEmpty
            ? "no matching symbols (\(slice.symbols.count) in the table)"
            : "\(matching.count) matching symbols; showing \(offset + 1)–\(offset + page.count)"] + page.map { symbolLine($0, slice: slice) }
        if offset + page.count < matching.count {
            lines.append("(\(matching.count - offset - page.count) more; pass offset \(offset + page.count))")
        }
        return .text(lines.joined(separator: "\n"))
    }

    static func symbolLine(_ symbol: MachOSymbol, slice: MachOSlice) -> String {
        let address = symbol.isUndefined ? String(repeating: " ", count: 18) : String(format: "0x%016llx", symbol.address)
        return "\(address) \(typeLetter(symbol, slice: slice)) \(symbol.name)"
    }

    static func listingFile(_ text: String, name: String) throws -> ToolOutgoingAttachment {
        let data = Data(text.utf8)
        guard data.count <= maxListingBytes else {
            throw ToolFailure("the listing is \(data.count) bytes, over \(maxListingBytes); narrow it with filter or kind")
        }
        for directory in [NSTemporaryDirectory(), "/var/tmp", "/tmp"] {
            let prefix = directory.hasSuffix("/") ? directory : directory + "/"
            var template = Array((prefix + "apelin-disassembler.XXXXXX").utf8CString)
            let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
            guard fd >= 0 else { continue }
            unlink(String(cString: template))
            defer { close(fd) }
            var written = 0
            try data.withUnsafeBytes { raw in
                while written < raw.count {
                    let count = write(fd, raw.baseAddress! + written, raw.count - written)
                    if count < 0 {
                        guard errno == EINTR else { throw ToolFailure("the listing cannot be written: \(String(cString: strerror(errno)))") }
                        continue
                    }
                    written += count
                }
            }
            return try ToolOutgoingAttachment(duplicating: fd, mimeType: "text/plain", name: name)
        }
        throw ToolFailure("no temporary file can be made for the listing")
    }

    // MARK: - Helpers

    static func openBinary(_ call: ToolCallContext) throws -> (MachOFile, String) {
        let path = call.arguments["binary"]?.stringValue ?? ""
        do {
            if let att = try call.attachment(forArgument: "binary") {
                return try (MachOFile(MappedFile(descriptor: att.descriptor)), att.name ?? path)
            }
            return try (MachOFile(MappedFile(path: path)), path)
        } catch let error as MachOError {
            throw ToolFailure("\(path): \(error)")
        }
    }

    static func resolveAddress(_ text: String, index: MachOSymbolIndex) throws -> UInt64 {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parsed = trimmed.lowercased().hasPrefix("0x") ? UInt64(trimmed.dropFirst(2), radix: 16) : UInt64(trimmed)
        guard let address = parsed ?? index.symbol(named: trimmed)?.address else {
            throw ToolFailure.invalidArguments("\(text) is neither an address nor a defined symbol")
        }
        return address
    }

    static func branchTarget(_ instruction: Instruction) -> UInt64? {
        let mnemonic = instruction.mnemonic.lowercased()
        let branches: Set = ["b", "bl", "cbz", "cbnz", "tbz", "tbnz", "adr", "call"]
        guard branches.contains(mnemonic) || mnemonic.hasPrefix("b.") || (mnemonic.hasPrefix("j") && mnemonic.count <= 4),
              let range = instruction.operandString.range(of: "0x", options: .backwards) else { return nil }
        return UInt64(instruction.operandString[range.upperBound...].prefix(while: \.isHexDigit), radix: 16)
    }

    static func describe(_ address: UInt64, index: MachOSymbolIndex, slice: MachOSlice) -> String? {
        if let symbol = index.symbol(at: address) {
            return symbol.name
        }
        guard let nearest = index.nearest(address), let section = slice.section(containing: address),
              slice.section(containing: nearest.symbol.address) == section else { return nil }
        return String(format: "%@+0x%llx", nearest.symbol.name, nearest.offset)
    }

    static func typeLetter(_ symbol: MachOSymbol, slice: MachOSlice) -> String {
        if symbol.isUndefined {
            return "U"
        }
        let idx = Int(symbol.section) - 1
        let section = slice.sections.indices.contains(idx) ? slice.sections[idx] : nil
        let letter = switch symbol.kind {
        case .absolute: "A"
        case .indirect: "I"
        case .defined:
            switch (section?.segment, section?.name) {
            case ("__TEXT", "__text"): "T"
            case (_, "__bss"), (_, "__common"): "B"
            case ("__DATA", "__data"), ("__DATA_CONST", _), ("__DATA_DIRTY", _): "D"
            default: "S"
            }
        case .undefined, .preboundUndefined: "U"
        }
        return symbol.isExternal ? letter : letter.lowercased()
    }
}
