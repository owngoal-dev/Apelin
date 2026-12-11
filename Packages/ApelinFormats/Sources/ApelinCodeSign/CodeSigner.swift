// Slice handling adapted from Irisin (MIT, OwnGoal Studio, see LICENSE):
// Packages/IrisinKit/Sources/IrisinAdapter/MachO/MachOBinary.swift.

import Foundation

public enum CodeSignFailure: Error, Equatable, Sendable {
    case notCode
    case malformed
    case unsupportedEntitlements
    case unsupportedSlice
    case noRoom
}

/// Ad-hoc SHA-256 Mach-O signer matching `ldid -Hsha256 -S[entitlements]` byte for byte.
public enum CodeSigner {
    public struct Options: Sendable {
        public var identifier: String
        public var entitlements: Data?

        public init(identifier: String, entitlements: Data? = nil) {
            self.identifier = identifier
            self.entitlements = entitlements
        }
    }

    public static func sign(_ data: Data, options: Options) throws -> Data {
        guard data.count >= 8 else { throw CodeSignFailure.malformed }
        switch data.integer(at: 0) as UInt32 {
        case MachConstant.magic64:
            try checkType(data, at: 0)
            try validate(data, 0 ..< data.count)
            return try signSlice(data, fatAlignment: nil, options: options)
        case MachConstant.fatCigam:
            let count = Int((data.integer(at: 4) as UInt32).byteSwapped)
            guard (1 ..< 20).contains(count), 8 + count * 20 <= data.count else { throw CodeSignFailure.malformed }
            let arches: [(cputype: UInt32, cpusubtype: UInt32, offset: UInt32, size: UInt32, align: UInt32)] = try (0 ..< count).map { i in
                let b = 8 + i * 20
                let a = (data.bigEndianInteger(at: b) as UInt32, data.bigEndianInteger(at: b + 4) as UInt32,
                         data.bigEndianInteger(at: b + 8) as UInt32, data.bigEndianInteger(at: b + 12) as UInt32,
                         data.bigEndianInteger(at: b + 16) as UInt32)
                guard a.4 <= 15, Int(a.2) + Int(a.3) <= data.count else { throw CodeSignFailure.malformed }
                return a
            }
            for arch in arches {
                try checkType(data, at: Int(arch.offset))
            }
            for arch in arches {
                try validate(data, Int(arch.offset) ..< Int(arch.offset) + Int(arch.size))
            }
            let images = try arches.map { try signSlice(data[Int($0.offset) ..< Int($0.offset) + Int($0.size)], fatAlignment: $0.align, options: options) }
            var header = Data(), body = Data()
            header.append(bigEndian: MachConstant.fatMagic)
            header.append(bigEndian: UInt32(arches.count))
            let bodyStart = 8 + arches.count * 20
            for (arch, image) in zip(arches, images) {
                let offset = (bodyStart + body.count).aligned(to: 1 << Int(arch.align))
                body.append(Data(count: offset - bodyStart - body.count))
                body.append(image)
                guard let start = UInt32(exactly: offset), let size = UInt32(exactly: image.count) else { throw CodeSignFailure.malformed }
                for field in [arch.cputype, arch.cpusubtype, start, size, arch.align] {
                    header.append(bigEndian: field)
                }
            }
            return header + body
        case MachConstant.magic32, MachConstant.cigam32, MachConstant.cigam64, MachConstant.fatCigam64:
            throw CodeSignFailure.unsupportedSlice
        default:
            throw CodeSignFailure.notCode
        }
    }

    public static func sign(fileAt url: URL, options: Options) throws {
        let signed = try sign(Data(contentsOf: url), options: options)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).signing-\(UUID().uuidString.prefix(8))")
        try signed.write(to: temporary)
        var info = stat()
        if stat(url.path, &info) == 0 {
            chmod(temporary.path, info.st_mode & 0o7777)
        }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func signSlice(_ bytes: Data, fatAlignment: UInt32?, options: Options) throws -> Data {
        let headerSize = 32
        var image = Data(bytes)
        let cputype: UInt32 = image.integer(at: 4), filetype: UInt32 = image.integer(at: 12)
        let ncmds: UInt32 = image.integer(at: 16), commandsSize = Int(image.integer(at: 20) as UInt32)

        var signature: (commandOffset: Int, dataoff: UInt32, datasize: UInt32)?
        var linkedits: [(commandOffset: Int, fileoff: UInt64)] = []
        var strings: UInt64?
        var executable: (start: UInt64, end: UInt64) = (.max, 0)
        var infoPlist: (offset: UInt64, size: UInt64)?
        var contentStarts: [UInt64] = []

        var cursor = 0
        for _ in 0 ..< ncmds {
            let start = headerSize + cursor
            let command: UInt32 = image.integer(at: start), length = Int(image.integer(at: start + 4) as UInt32)
            switch command {
            case MachConstant.codeSignature:
                signature = (cursor, image.integer(at: start + 8), image.integer(at: start + 12))
            case MachConstant.symtab:
                let offset: UInt32 = image.integer(at: start + 16), size: UInt32 = image.integer(at: start + 20)
                strings = (offset == 0 && size == 0) ? nil : UInt64(offset) + UInt64(size)
            case MachConstant.segment64:
                let segName = String(decoding: image[start + 8 ..< start + 24].prefix { $0 != 0 }, as: UTF8.self)
                let fileoff: UInt64 = image.integer(at: start + 40), filesize: UInt64 = image.integer(at: start + 48)
                let initprot: UInt32 = image.integer(at: start + 60), count = Int(image.integer(at: start + 64) as UInt32)
                for index in 0 ..< count {
                    let section = start + 72 + index * 80
                    let secOffset: UInt32 = image.integer(at: section + 48)
                    contentStarts.append(UInt64(secOffset))
                    if segName == "__TEXT", String(decoding: image[section ..< section + 16].prefix { $0 != 0 }, as: UTF8.self) == "__info_plist" {
                        infoPlist = (fileoff &+ UInt64(secOffset), image.integer(at: section + 40))
                    }
                }
                if segName == "__LINKEDIT" {
                    linkedits.append((cursor, fileoff))
                }
                if initprot & 0x4 != 0 {
                    executable = (min(executable.start, fileoff), max(executable.end, fileoff &+ filesize))
                }
                if count == 0, filesize > 0 {
                    contentStarts.append(fileoff)
                }
            default: break
            }
            cursor += length
        }
        guard !linkedits.isEmpty else { throw CodeSignFailure.malformed }

        var commands = Data(image[headerSize ..< headerSize + commandsSize])
        let oldSignature: Int, signatureCommand: Int
        if let signature {
            oldSignature = Int(signature.dataoff)
            guard oldSignature <= image.count, oldSignature + Int(signature.datasize) == image.count else { throw CodeSignFailure.malformed }
            signatureCommand = headerSize + signature.commandOffset
        } else {
            oldSignature = image.count
            signatureCommand = headerSize + commands.count
            var command = Data(count: 16)
            command.store(MachConstant.codeSignature, at: 0)
            command.store(UInt32(16), at: 4)
            commands.append(command)
            image.store(ncmds + 1, at: 16)
        }
        // ldid ends the code at the end of the string table (checked in 32 bits against oldSignature).
        var codeEnd = oldSignature
        if let strings {
            guard strings <= UInt32.max, strings <= UInt64(codeEnd) else { throw CodeSignFailure.malformed }
            codeEnd = Int(strings)
        }
        let firstSection = contentStarts.filter { $0 > 0 }.min() ?? 0
        guard UInt64(headerSize + commands.count) <= firstSection, firstSection <= UInt64(codeEnd) else { throw CodeSignFailure.noRoom }
        image.replaceSubrange(headerSize ..< headerSize + commands.count, with: commands)
        image.store(UInt32(commands.count), at: 20)

        var signer = LdidStyleSignature(identifier: options.identifier)
        let mainBinary = filetype == MachConstant.execute
        if let entitlements = options.entitlements, !entitlements.isEmpty {
            let parsed = try LdidEntitlements(xml: entitlements)
            signer.entitlements = try (parsed.xml(), parsed.der)
            signer.executableSegmentFlags = parsed.executableSegmentFlags(mainBinary: mainBinary)
        } else {
            signer.executableSegmentFlags = mainBinary ? 1 : 0
        }
        if let infoPlist {
            let start = Int(UInt32(truncatingIfNeeded: infoPlist.offset))
            guard start >= headerSize + commands.count, start <= image.count, infoPlist.size <= UInt64(image.count - start) else {
                throw CodeSignFailure.malformed
            }
            signer.infoPlist = image.subdata(in: start ..< start + Int(infoPlist.size))
        }

        let codeLimit = codeEnd.aligned(to: 16)
        let signatureSize = signer.size(codeLimit: codeLimit).aligned(to: 16)
        image = image.prefix(codeEnd) + Data(count: codeLimit - codeEnd)
        image.store(UInt32(codeLimit), at: signatureCommand + 8)
        image.store(UInt32(signatureSize), at: signatureCommand + 12)
        // Match ldid's segment alignment: fat slice align or CPU page size for thin images.
        let align = switch (fatAlignment, cputype) {
        case let (a?, _): Int(a)
        case (nil, 12), (nil, 0x0100_000C), (nil, 0x0200_000C): 14
        case (nil, 7), (nil, 0x0100_0007), (nil, 18), (nil, 0x0100_0012): 12
        default: 0
        }
        for linkedit in linkedits {
            let end = UInt64(codeLimit + signatureSize)
            guard linkedit.fileoff < end else { throw CodeSignFailure.malformed }
            let size = Int(end - linkedit.fileoff)
            image.store(UInt64(size.aligned(to: 1 << align)), at: headerSize + linkedit.commandOffset + 32)
            image.store(UInt64(size), at: headerSize + linkedit.commandOffset + 48)
        }

        let blob = signer.blob(code: image, executable: (executable.start, executable.end &- executable.start))
        return image + blob + Data(count: signatureSize - blob.count)
    }

    private static func checkType(_ data: Data, at offset: Int) throws {
        guard offset + 16 <= data.count else { throw CodeSignFailure.malformed }
        let magic: UInt32 = data.integer(at: offset)
        guard magic == MachConstant.magic32 || magic == MachConstant.magic64 else { return }
        guard [MachConstant.dylib, MachConstant.bundle, MachConstant.execute].contains(data.integer(at: offset + 12) as UInt32) else {
            throw CodeSignFailure.notCode
        }
    }

    private static func validate(_ data: Data, _ range: Range<Int>) throws {
        let headerSize = 32
        guard range.count >= headerSize else { throw CodeSignFailure.malformed }
        guard data.integer(at: range.lowerBound) as UInt32 == MachConstant.magic64 else { throw CodeSignFailure.unsupportedSlice }
        let count = Int(data.integer(at: range.lowerBound + 16) as UInt32), size = Int(data.integer(at: range.lowerBound + 20) as UInt32)
        guard headerSize + size <= range.count else { throw CodeSignFailure.malformed }
        var cursor = 0
        for _ in 0 ..< count {
            guard cursor + 8 <= size else { throw CodeSignFailure.malformed }
            let start = range.lowerBound + headerSize + cursor
            let command: UInt32 = data.integer(at: start), length = Int(data.integer(at: start + 4) as UInt32)
            let least = switch command {
            case MachConstant.segment64: 72
            case MachConstant.codeSignature: 16
            case MachConstant.symtab: 24
            default: 8
            }
            guard length >= least, length % 8 == 0, cursor + length <= size else { throw CodeSignFailure.malformed }
            if command == MachConstant.segment64 {
                let sections = Int(data.integer(at: start + 64) as UInt32)
                let offset: UInt64 = data.integer(at: start + 40), segSize: UInt64 = data.integer(at: start + 48)
                guard least + sections * 80 <= length, offset <= UInt64(range.count), segSize <= UInt64(range.count) - offset else {
                    throw CodeSignFailure.malformed
                }
            }
            cursor += length
        }
    }
}

private enum MachConstant {
    static let magic32: UInt32 = 0xFEED_FACE, magic64: UInt32 = 0xFEED_FACF
    static let cigam32: UInt32 = 0xCEFA_EDFE, cigam64: UInt32 = 0xCFFA_EDFE
    static let fatMagic: UInt32 = 0xCAFE_BABE, fatCigam: UInt32 = 0xBEBA_FECA, fatCigam64: UInt32 = 0xBFBA_FECA
    static let execute: UInt32 = 0x2, dylib: UInt32 = 0x6, bundle: UInt32 = 0x8
    static let segment64: UInt32 = 0x19, symtab: UInt32 = 0x2, codeSignature: UInt32 = 0x1D
}

private extension Int {
    func aligned(to boundary: Int) -> Int {
        (self + boundary - 1) / boundary * boundary
    }
}

private extension Data {
    func integer<T: FixedWidthInteger>(at offset: Int) -> T {
        T(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }

    func bigEndianInteger<T: FixedWidthInteger>(at offset: Int) -> T {
        T(bigEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }

    mutating func store(_ value: some FixedWidthInteger, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset ..< offset + $0.count, with: $0) }
    }

    mutating func append(bigEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
