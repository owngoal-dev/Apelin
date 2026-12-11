import ApelinCodeSign
import Foundation

/// Only arm64 little-endian execution images are selected. Fat inputs are validated before thinning.
struct MachOImage {
    struct Command { var bytes: Data; var kind: UInt32 {
        try! bytes.u32(0)
    } }

    private(set) var bytes: Data
    var commands: [Command]
    let fileType: UInt32
    let firstContent: Int

    var dependencies: [String] {
        get throws { try commands.filter { Self.loads.contains($0.kind) }.map(Self.name) }
    }

    var rpaths: [String] {
        get throws { try commands.filter { $0.kind == 0x8000_001C }.map(Self.name) }
    }

    var uuid: String? {
        commands.first { $0.kind == 0x1B && $0.bytes.count == 24 }.map { hex($0.bytes.dropFirst(8)) }
    }

    static let loads: Set<UInt32> = [0xC, 0x8000_0018, 0x8000_001F, 0x20, 0x8000_0023]
    static let namedCommands = loads.union([0xD, 0x8000_001C])
    static let dyldInfo: Set<UInt32> = [0x22, 0x8000_0022]

    static func armSlice(_ data: Data) throws -> Data {
        let magic = try data.u32(0)
        guard magic != 0xFEED_FACF else { return data }
        guard magic == 0xBEBA_FECA else { throw ToolchainFailure("Unsupported Mach-O architecture or magic") }
        let count = try data.i32(4, big: true)
        guard count > 0, count <= 32, 8 + count * 20 <= data.count else { throw ToolchainFailure("Invalid fat Mach-O header") }
        var selected: Data?, ranges: [Range<Int>] = []
        for i in 0 ..< count {
            let p = 8 + i * 20
            let cpu = try data.u32(p, big: true), offset = try data.i32(p + 8, big: true), size = try data.i32(p + 12, big: true)
            guard offset >= 8 + count * 20, offset <= data.count, size <= data.count - offset,
                  !ranges.contains(where: { $0.overlaps(offset ..< offset + size) })
            else { throw ToolchainFailure("Invalid fat Mach-O slice") }
            ranges.append(offset ..< offset + size)
            if cpu == 0x100000C, selected == nil {
                selected = data.subdata(in: offset ..< offset + size)
            }
        }
        guard let selected else { throw ToolchainFailure("Tool contains no arm64 slice") }
        return selected
    }

    init(_ input: Data, allowDSYM: Bool = false) throws {
        bytes = try Self.armSlice(input)
        guard bytes.count >= 32, try bytes.u32(0) == 0xFEED_FACF, try bytes.u32(4) == 0x100000C else {
            throw ToolchainFailure("Tool is not arm64 Mach-O")
        }
        fileType = try bytes.u32(12)
        guard [2, 6, 8].contains(fileType) || (allowDSYM && fileType == 10) else { throw ToolchainFailure("Unsupported Mach-O file type") }
        let n = try bytes.i32(16), length = try bytes.i32(20), imageCount = UInt64(bytes.count)
        guard length <= bytes.count - 32, n <= length / 8 else { throw ToolchainFailure("Invalid Mach-O load-command region") }
        func extent(_ offset: UInt64, _ size: UInt64) throws {
            guard offset <= imageCount, size <= imageCount - offset else { throw ToolchainFailure("Mach-O data extent outside image") }
        }
        var at = 32, content = bytes.count, parsed: [Command] = []
        for _ in 0 ..< n {
            let size = try bytes.i32(at + 4)
            guard size >= 8, size % 8 == 0, size <= 32 + length - at else { throw ToolchainFailure("Invalid Mach-O load-command size") }
            let cmd = Command(bytes: bytes.subdata(in: at ..< at + size))
            switch cmd.kind {
            case 0x1D, 0x1E, 0x26, 0x29, 0x2B, 0x2E, 0x8000_0033, 0x8000_0034:
                guard size == 16 else { throw ToolchainFailure("Invalid linkedit data command") }
                try extent(UInt64(cmd.bytes.u32(8)), UInt64(cmd.bytes.u32(12)))
            case 2:
                guard size == 24 else { throw ToolchainFailure("Invalid symbol table command") }
                try extent(UInt64(cmd.bytes.u32(8)), UInt64(cmd.bytes.u32(12)) * 16)
                try extent(UInt64(cmd.bytes.u32(16)), UInt64(cmd.bytes.u32(20)))
            case 0x22, 0x8000_0022:
                guard size == 48 else { throw ToolchainFailure("Invalid dyld info command") }
                for f in stride(from: 8, to: 48, by: 8) {
                    try extent(UInt64(cmd.bytes.u32(f)), UInt64(cmd.bytes.u32(f + 4)))
                }
            case 0x32:
                guard size >= 24, try cmd.bytes.i32(20) <= (size - 24) / 8 else { throw ToolchainFailure("Truncated build-version tools") }
            case 0x24, 0x25:
                guard size == 16 else { throw ToolchainFailure("Invalid minimum-version command") }
            case 0x8000_0028:
                guard size == 24 else { throw ToolchainFailure("Invalid entry-point command") }
                try extent(cmd.bytes.u64(8), 1)
            case 0x19:
                guard size >= 72 else { throw ToolchainFailure("Truncated segment") }
                let segOff = try cmd.bytes.u64(40), segSize = try cmd.bytes.u64(48), sections = try cmd.bytes.i32(64)
                guard segOff <= imageCount, segSize <= imageCount - segOff else { throw ToolchainFailure("Segment outside image") }
                guard sections <= (size - 72) / 80 else { throw ToolchainFailure("Truncated sections") }
                if sections == 0, segSize > 0, segOff > 0 {
                    content = min(content, Int(segOff))
                }
                for s in 0 ..< sections {
                    let p = 72 + 80 * s
                    guard try ![1, 0xC, 0x12].contains(cmd.bytes.u32(p + 64) & 0xFF) else { continue } // zero-fill
                    let off = try cmd.bytes.i32(p + 48), secSize = try cmd.bytes.u64(p + 40)
                    // dSYM retains virtual sections at offset 0 even when another section (e.g. __eh_frame) is copied.
                    guard secSize > 0, !(fileType == 10 && off == 0) else { continue }
                    guard off >= 32 + length, off <= bytes.count, secSize <= UInt64(bytes.count - off) else {
                        throw ToolchainFailure("Section outside image or overlapping commands")
                    }
                    content = min(content, off)
                }
            default: break
            }
            if Self.namedCommands.contains(cmd.kind) {
                _ = try Self.name(cmd)
            }
            parsed.append(cmd); at += size
        }
        guard at == 32 + length else { throw ToolchainFailure("Mach-O command count mismatch") }
        commands = parsed; firstContent = content
    }

    static func name(_ command: Command) throws -> String {
        let start = try command.bytes.i32(8)
        guard start >= (command.kind == 0x8000_001C ? 12 : 24), start < command.bytes.count else {
            throw ToolchainFailure("Invalid load-command string offset")
        }
        return try command.bytes.cString(start ..< command.bytes.count)
    }

    static func isMacOSOnly(_ name: String) -> Bool {
        name.contains("AppKit.framework") || name.contains("Cocoa.framework") || name.contains("Carbon.framework")
    }

    static func flattened(_ path: String) -> String {
        let parts = path.components(separatedBy: "/")
        var result: [String] = [], i = 0
        while i < parts.count {
            if parts[i] == "Versions", i > 0, parts[i - 1].hasSuffix(".framework"), i + 1 < parts.count {
                i += 2
            } else {
                result.append(parts[i]); i += 1
            }
        }
        return result.joined(separator: "/")
    }

    /// Rewrites required loads of `names` to `LC_LOAD_WEAK_DYLIB` and marks their non-lazy imports weak.
    mutating func weakenLoads(of names: Set<String>) throws -> [String] {
        var weakened: [String] = [], ordinals: Set<Int> = [], ordinal = 0
        for i in commands.indices where Self.loads.contains(commands[i].kind) {
            ordinal += 1
            guard commands[i].kind == 0xC else { continue }
            let name = try Self.name(commands[i])
            guard names.contains(name) else { continue }
            commands[i].bytes.put(UInt32(0x8000_0018), at: 0)
            weakened.append(name); ordinals.insert(ordinal)
        }
        guard !ordinals.isEmpty else { return weakened }
        for cmd in commands {
            if cmd.kind == 0x8000_0034 {
                try weakenChainedImports(at: cmd.bytes.i32(8), size: cmd.bytes.i32(12), ordinals: ordinals)
            } else if Self.dyldInfo.contains(cmd.kind) {
                try weakenBindOpcodes(at: cmd.bytes.i32(16), size: cmd.bytes.i32(20), ordinals: ordinals)
            }
        }
        return weakened
    }

    /// Rewrites matching chained-fixup import names in place (same or shorter length, unshared pool bytes).
    mutating func renameImports(_ renames: [String: String]) throws -> [String] {
        guard !renames.isEmpty else { return [] }
        var renamed: [String] = []
        for cmd in commands {
            if Self.dyldInfo.contains(cmd.kind) {
                let symbols = try Set(bindSymbolNames(cmd))
                guard let name = renames.keys.first(where: symbols.contains) else { continue }
                throw ToolchainFailure("Cannot rebind \(name): the image binds through dyld info")
            }
            guard cmd.kind == 0x8000_0034 else { continue }
            let offset = try cmd.bytes.i32(8), size = try cmd.bytes.i32(12)
            let (importsOff, symbolsOff, count, format, stride) = try chainedFixupsHeader(at: offset, size: size)
            guard try bytes.u32(offset + 24) == 0 else { throw ToolchainFailure("Compressed chained-fixup symbols are not supported") }
            guard stride > 0, importsOff <= size, count <= (size - importsOff) / stride, symbolsOff <= size else {
                throw ToolchainFailure("Chained imports outside their command")
            }
            let pool = offset + symbolsOff, end = offset + size
            let nameOffsets = try (0 ..< count).map { i -> Int in
                let at = offset + importsOff + i * stride
                return try format == 3 ? Int(bytes.u64(at) >> 32) : Int(bytes.u32(at) >> 9)
            }
            for nameOff in Set(nameOffsets) {
                guard pool + nameOff < end else { throw ToolchainFailure("Chained import name outside its pool") }
                let name = try bytes.cString(pool + nameOff ..< end)
                guard let replacement = renames[name] else { continue }
                guard replacement.utf8.count <= name.utf8.count, !replacement.utf8.contains(0) else {
                    throw ToolchainFailure("Cannot rebind \(name) to a longer name")
                }
                let span = pool + nameOff ..< pool + nameOff + name.utf8.count + 1
                let shared = nameOffsets.contains { other in
                    other == nameOff ? false : other > nameOff
                        ? span.contains(pool + other)
                        : !bytes[bytes.startIndex + pool + other ..< bytes.startIndex + span.lowerBound].contains(0)
                }
                guard !shared else { throw ToolchainFailure("Cannot rebind \(name): its bytes are shared") }
                let replaced = Data(replacement.utf8) + Data(count: span.count - replacement.utf8.count)
                bytes.replaceSubrange(bytes.startIndex + span.lowerBound ..< bytes.startIndex + span.upperBound, with: replaced)
                renamed.append(name)
            }
        }
        return renamed
    }

    private func bindSymbolNames(_ cmd: Command) throws -> [String] {
        var names: [String] = []
        let base = bytes.startIndex
        for field in [16, 32] {
            let offset = try cmd.bytes.i32(field), size = try cmd.bytes.i32(field + 4)
            guard size > 0 else { continue }
            guard offset >= 0, offset <= bytes.count, size <= bytes.count - offset else { throw ToolchainFailure("Bind opcodes outside image") }
            var at = offset
            while at < offset + size {
                if bytes[base + at] & 0xF0 == 0x40, at + 1 < offset + size, bytes[base + at + 1] == 0x5F,
                   let name = try? bytes.cString(at + 1 ..< offset + size)
                {
                    names.append(name); at += 2 + name.utf8.count
                } else {
                    at += 1
                }
            }
        }
        return names
    }

    private func chainedFixupsHeader(at offset: Int, size: Int) throws -> (Int, Int, Int, UInt32, Int) {
        guard offset >= 0, size >= 28, offset <= bytes.count, size <= bytes.count - offset else { throw ToolchainFailure("Chained fixups outside image") }
        let format = try bytes.u32(offset + 20)
        return try (bytes.i32(offset + 8), bytes.i32(offset + 12), bytes.i32(offset + 16), format, format == 1 ? 4 : format == 2 ? 8 : format == 3 ? 16 : 0)
    }

    private mutating func weakenChainedImports(at offset: Int, size: Int, ordinals: Set<Int>) throws {
        let (importsOff, _, count, format, stride) = try chainedFixupsHeader(at: offset, size: size)
        guard stride > 0 else { throw ToolchainFailure("Unknown chained import format \(format)") }
        guard importsOff <= size, count <= (size - importsOff) / stride else { throw ToolchainFailure("Chained imports outside their command") }
        for i in 0 ..< count {
            let at = offset + importsOff + i * stride
            if format == 3 {
                let v = try bytes.u64(at)
                guard ordinals.contains(Int(v & 0xFFFF)) else { continue }
                bytes.put(v | (1 << 16), at: at)
            } else {
                let v = try bytes.u32(at)
                guard ordinals.contains(Int(v & 0xFF)) else { continue }
                bytes.put(v | (1 << 8), at: at)
            }
        }
    }

    private mutating func weakenBindOpcodes(at offset: Int, size: Int, ordinals: Set<Int>) throws {
        guard size > 0 else { return }
        guard offset >= 0, offset <= bytes.count, size <= bytes.count - offset else { throw ToolchainFailure("Bind opcodes outside image") }
        let base = bytes.startIndex, end = offset + size
        var at = offset, ordinal = 0, symbol: Int?
        func uleb() throws -> UInt64 {
            var v: UInt64 = 0, shift: UInt64 = 0
            while true {
                guard at < end, shift < 64 else { throw ToolchainFailure("Truncated bind opcodes") }
                let b = bytes[base + at]; at += 1; v |= UInt64(b & 0x7F) << shift; shift += 7
                guard b & 0x80 != 0 else { return v }
            }
        }
        func bound() {
            guard let symbol, ordinals.contains(ordinal) else { return }
            bytes[base + symbol] |= 1
        }
        while at < end {
            let b = bytes[base + at], op = b & 0xF0, imm = Int(b & 0x0F), start = at; at += 1
            switch op {
            case 0x00: return
            case 0x10: ordinal = imm
            case 0x20: ordinal = try Int(truncatingIfNeeded: uleb())
            case 0x30: ordinal = 0
            case 0x40:
                symbol = start
                while at < end, bytes[base + at] != 0 {
                    at += 1
                }
                guard at < end else { throw ToolchainFailure("Truncated bind symbol") }
                at += 1
            case 0x50: break
            case 0x60, 0x70, 0x80: _ = try uleb()
            case 0x90, 0xB0: bound()
            case 0xA0: _ = try uleb(); bound()
            case 0xC0: _ = try uleb(); _ = try uleb(); bound()
            case 0xD0 where imm == 0: _ = try uleb()
            case 0xD0 where imm == 1: bound()
            case 0xD0: break
            default: throw ToolchainFailure("Unknown bind opcode \(b)")
            }
        }
    }

    mutating func retarget(minimumOS: UInt32, rewrite: (String, UInt32) throws -> String) throws {
        var hasPlatform = false
        for i in commands.indices {
            let kind = commands[i].kind
            switch kind {
            case 0x32, 0x24, 0x25:
                if kind == 0x32 {
                    guard commands[i].bytes.count >= 24 else { throw ToolchainFailure("Truncated build-version command") }
                    guard try [1, 2].contains(commands[i].bytes.u32(8)) else { throw ToolchainFailure("Unsupported source platform") }
                } else {
                    commands[i].bytes = Data(count: 24); commands[i].bytes.put(UInt32(0x32), at: 0); commands[i].bytes.put(UInt32(24), at: 4)
                }
                commands[i].bytes.put(UInt32(2), at: 8); commands[i].bytes.put(minimumOS, at: 12); commands[i].bytes.put(minimumOS, at: 16)
                hasPlatform = true
            case _ where Self.namedCommands.contains(kind):
                let name = try Self.name(commands[i])
                guard !Self.isMacOSOnly(name) else { throw ToolchainFailure("Unsupported macOS framework dependency: \(name)") }
                let replacement = try rewrite(Self.flattened(name), kind)
                guard !replacement.utf8.contains(0) else { throw ToolchainFailure("NUL in load-command name") }
                let start = try commands[i].bytes.i32(8)
                var command = Data(commands[i].bytes.prefix(start)); command.append(contentsOf: replacement.utf8); command.append(0)
                command.append(Data(count: (8 - command.count % 8) % 8)); command.put(UInt32(command.count), at: 4)
                commands[i].bytes = command
            default: break
            }
        }
        guard hasPlatform else { throw ToolchainFailure("Mach-O has no platform command") }
    }

    mutating func signed(identifier: String, forSelfTest: Bool = false) throws -> Data {
        var codeEnd = bytes.count
        if let sig = commands.first(where: { $0.kind == 0x1D }) {
            guard sig.bytes.count == 16 else { throw ToolchainFailure("Invalid code-signature command") }
            codeEnd = try sig.bytes.i32(8)
            guard codeEnd <= bytes.count, try sig.bytes.i32(12) == bytes.count - codeEnd else {
                throw ToolchainFailure("Code signature is not at end of image")
            }
        }
        codeEnd = (codeEnd + 15) & ~15
        guard codeEnd <= UInt32.max else { throw ToolchainFailure("Image too large for code signature") }
        commands.removeAll { $0.kind == 0x1D }
        var signature = LdidStyleSignature(identifier: identifier)
        if fileType == 2 {
            var entitlements = try LdidEntitlements(xml: Data())
            // Self-test executables need get-task-allow so iOS allows loading dylibs from writable app data.
            entitlements.merge(["platform-application", "com.apple.private.security.no-sandbox"] + (forSelfTest ? ["get-task-allow"] : []))
            signature.entitlements = try (entitlements.xml(), entitlements.der)
            signature.executableSegmentFlags = entitlements.executableSegmentFlags(mainBinary: true)
        }
        var starts: [UInt64] = [], ends: [UInt64] = []
        for cmd in commands where cmd.kind == 0x19 {
            let start = try cmd.bytes.u64(40), length = try cmd.bytes.u64(48)
            for s in try 0 ..< cmd.bytes.i32(64) {
                let p = 72 + s * 80
                guard try cmd.bytes.fixedString(p ..< p + 16) == "__info_plist" else { continue }
                let off = try cmd.bytes.i32(p + 48), size = try Int(cmd.bytes.u64(p + 40))
                guard off <= codeEnd, size <= codeEnd - off else { throw ToolchainFailure("Info plist overlaps signature") }
                signature.infoPlist = bytes.subdata(in: off ..< off + size)
            }
            if try cmd.bytes.u32(60) & 4 != 0 {
                starts.append(start); ends.append(start + length)
            }
        }
        let executable = starts.min().flatMap { f in ends.max().map { (f, $0 - f) } } ?? (0, 0)
        let sigSize = (signature.size(codeLimit: codeEnd) + 15) & ~15
        var sigCmd = Data(count: 16); sigCmd.put(UInt32(0x1D), at: 0); sigCmd.put(UInt32(16), at: 4)
        sigCmd.put(UInt32(codeEnd), at: 8); sigCmd.put(UInt32(sigSize), at: 12); commands.append(Command(bytes: sigCmd))
        var foundLinkedit = false
        for i in commands.indices where try commands[i].kind == 0x19 && commands[i].bytes.fixedString(8 ..< 24) == "__LINKEDIT" {
            let offset = try commands[i].bytes.u64(40)
            guard offset <= codeEnd else { throw ToolchainFailure("Invalid linkedit offset") }
            let size = UInt64(codeEnd + sigSize) - offset
            commands[i].bytes.put(size, at: 48); commands[i].bytes.put((size + 16383) & ~16383, at: 32)
            foundLinkedit = true
        }
        guard foundLinkedit else { throw ToolchainFailure("Missing linkedit segment") }
        let all = commands.reduce(into: Data()) { $0.append($1.bytes) }
        guard 32 + all.count <= firstContent else { throw ToolchainFailure("Insufficient Mach-O load-command space; image layout was not moved") }
        var result = Data(bytes.prefix(codeEnd)) + Data(count: max(0, codeEnd - bytes.count))
        let oldLength = try bytes.i32(20)
        result.replaceSubrange(32 ..< 32 + max(oldLength, all.count), with: all + Data(count: max(0, oldLength - all.count)))
        result.put(UInt32(commands.count), at: 16); result.put(UInt32(all.count), at: 20)
        let blob = signature.blob(code: result, executable: executable)
        result.append(blob); result.append(Data(count: sigSize - blob.count))
        return result
    }
}
