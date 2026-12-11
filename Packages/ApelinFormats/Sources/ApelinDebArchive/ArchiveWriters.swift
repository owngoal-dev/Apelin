import ApelinDebian
import ArchiveKit
import Foundation

public enum DebCompression: String, Sendable, Hashable, CaseIterable {
    case zstd, xz, gzip, none

    public var memberSuffix: String {
        switch self {
        case .zstd: ".zst"
        case .xz: ".xz"
        case .gzip: ".gz"
        case .none: ""
        }
    }

    public var defaultLevel: Int {
        switch self {
        case .zstd: 3
        case .xz: 6
        case .gzip: 9
        case .none: 0
        }
    }
}

protocol ByteSink: AnyObject {
    func write(_ bytes: UnsafeRawBufferPointer) throws
}

extension ByteSink {
    func write(_ data: Data) throws {
        try data.withUnsafeBytes { try write($0) }
    }

    func write(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write($0) }
    }
}

protocol PatchableSink: ByteSink {
    var byteCount: Int64 { get }
    func overwrite(_ bytes: [UInt8], at offset: Int64) throws
}

final class MemorySink: PatchableSink {
    private(set) var data = Data()
    @objc dynamic var byteCount: Int64 {
        Int64(data.count)
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        data.append(contentsOf: bytes)
    }

    @objc dynamic func overwrite(_ bytes: [UInt8], at offset: Int64) throws {
        let start = data.startIndex + Int(offset)
        data.replaceSubrange(start ..< start + bytes.count, with: bytes)
    }
}

final class DescriptorSink: PatchableSink {
    private let descriptor: Int32
    @objc private(set) dynamic var byteCount: Int64 = 0

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        try put(bytes, at: byteCount)
        byteCount += Int64(bytes.count)
    }

    @objc dynamic func overwrite(_ bytes: [UInt8], at offset: Int64) throws {
        try bytes.withUnsafeBytes { try put($0, at: offset) }
    }

    private func put(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
        var written = 0
        while written < bytes.count {
            let put = pwrite(descriptor, base.advanced(by: written), bytes.count - written, off_t(offset) + off_t(written))
            if put < 0 {
                if errno == EINTR {
                    continue
                }
                throw PackageFormatError.system(errno: errno, "write")
            }
            if put == 0 {
                throw PackageFormatError.system(errno: ENOSPC, "write")
            }
            written += put
        }
    }
}

/// Deterministic, single-threaded, unblocked raw compressor over libarchive's linked-in codecs.
final class CompressingSink: ByteSink {
    private let archive: OpaquePointer
    private let next: ByteSink
    @objc private dynamic var writeError: Error?

    init(compression: DebCompression, into next: ByteSink) throws {
        guard let archive = archive_write_new() else { throw PackageFormatError.archive("archive_write_new failed") }
        self.archive = archive
        self.next = next
        let level = compression.defaultLevel
        let (filter, options): (Int32, String) = switch compression {
        case .zstd: (archive_write_add_filter_zstd(archive), "zstd:compression-level=\(level),zstd:threads=1")
        case .xz: (archive_write_add_filter_xz(archive), "xz:compression-level=\(level),xz:threads=1")
        case .gzip: (archive_write_add_filter_gzip(archive), "gzip:compression-level=\(level),gzip:!timestamp")
        case .none: preconditionFailure("an uncompressed member needs no compressor")
        }
        // ARCHIVE_WARN would mean libarchive fell back to an external helper; require ARCHIVE_OK.
        try check(filter)
        try check(archive_write_set_format_raw(archive))
        try check(archive_write_set_options(archive, options))
        try check(archive_write_set_bytes_per_block(archive, 0))
        try check(archive_write_open2(archive, Unmanaged.passUnretained(self).toOpaque(), nil, { _, client, buffer, length in
            guard let client, let buffer else { return -1 }
            let sink = Unmanaged<CompressingSink>.fromOpaque(client).takeUnretainedValue()
            do {
                try sink.next.write(UnsafeRawBufferPointer(start: buffer, count: length))
                return length
            } catch {
                sink.writeError = error
                return -1
            }
        }, nil, nil))
        guard let entry = archive_entry_new() else { throw PackageFormatError.archive("archive_entry_new failed") }
        defer { archive_entry_free(entry) }
        archive_entry_set_pathname(entry, "member")
        archive_entry_set_filetype(entry, UInt32(S_IFREG))
        archive_entry_set_perm(entry, 0o644)
        try check(archive_write_header(archive, entry))
    }

    deinit { archive_write_free(archive) }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
        var done = 0
        while done < bytes.count {
            let wrote = archive_write_data(archive, base.advanced(by: done), bytes.count - done)
            if wrote < 0 {
                throw failure()
            }
            if wrote == 0 {
                throw PackageFormatError.archive("the compressor accepted no bytes")
            }
            done += wrote
        }
    }

    @objc dynamic func finish() throws {
        try check(archive_write_close(archive))
    }

    @objc private dynamic func check(_ status: Int32) throws {
        guard status == ARCHIVE_OK else { throw failure() }
    }

    @objc private dynamic func failure() -> Error {
        writeError ?? PackageFormatError.archive(archive_error_string(archive).map { String(cString: $0) } ?? "libarchive error")
    }
}

struct ArWriter {
    private let sink: PatchableSink
    private let modificationTime: Int64

    init(sink: PatchableSink, modificationTime: Int64) throws {
        self.sink = sink
        self.modificationTime = modificationTime
        try sink.write(Array("!<arch>\n".utf8))
    }

    func addMember(name: String, contents: Data) throws {
        try sink.write(header(name: name, size: Int64(contents.count)))
        try sink.write(contents)
        if contents.count % 2 != 0 {
            try sink.write([0x0A])
        }
    }

    func addMember(name: String, _ body: (ByteSink) throws -> Void) throws {
        let headerOffset = sink.byteCount
        try sink.write(header(name: name, size: 0))
        let bodyStart = sink.byteCount
        try body(sink)
        let size = sink.byteCount - bodyStart
        try sink.overwrite(header(name: name, size: size), at: headerOffset)
        if size % 2 != 0 {
            try sink.write([0x0A])
        }
    }

    private func header(name: String, size: Int64) throws -> [UInt8] {
        guard name.utf8.count <= 16, name.utf8.allSatisfy({ (33 ... 126).contains($0) && $0 != 0x2F }) else {
            throw PackageFormatError.invalidEntry("ar member name \(name.debugDescription)")
        }
        guard size >= 0, size < 10_000_000_000 else {
            throw PackageFormatError.tooLarge("ar member \(name) exceeds what its header can describe")
        }
        func field(_ text: String, _ width: Int) -> String {
            text + String(repeating: " ", count: width - text.utf8.count)
        }
        return Array((field(name, 16) + field(String(modificationTime), 12) + field("0", 6) + field("0", 6) + field("100644", 8) + field(String(size), 10) + "`\n").utf8)
    }
}

/// Hand-written GNU tar stream (root:wheel, uid/gid 0, GNU `././@LongLink` for >100-byte names).
struct TarWriter {
    enum Kind {
        case file(size: Int64)
        case directory
        case symbolicLink(target: String)
    }

    private let sink: ByteSink
    init(sink: ByteSink) {
        self.sink = sink
    }

    func writeHeader(name: String, kind: Kind, mode: UInt16, modificationTime: Int64) throws {
        let (size, typeflag, linkName): (Int64, UInt8, String) = switch kind {
        case let .file(fileSize): (fileSize, UInt8(ascii: "0"), "")
        case .directory: (0, UInt8(ascii: "5"), "")
        case let .symbolicLink(target): (0, UInt8(ascii: "2"), target)
        }
        let octalLimit = Int64(1) << 33
        guard size >= 0, size < octalLimit else { throw PackageFormatError.tooLarge("\(name) is larger than a tar header can describe") }
        guard modificationTime >= 0, modificationTime < octalLimit else { throw PackageFormatError.invalidEntry("\(name) has a modification time tar cannot store") }
        let nameBytes = Array(name.utf8), linkBytes = Array(linkName.utf8)
        if nameBytes.count > 100 {
            try writeLongLink(nameBytes, typeflag: UInt8(ascii: "L"))
        }
        if linkBytes.count > 100 {
            try writeLongLink(linkBytes, typeflag: UInt8(ascii: "K"))
        }
        try sink.write(Self.header(name: nameBytes, mode: mode, size: size, modificationTime: modificationTime, typeflag: typeflag, linkName: linkBytes))
    }

    func writeContents(_ bytes: UnsafeRawBufferPointer) throws {
        try sink.write(bytes)
    }

    func finishContents(size: Int64) throws {
        let remainder = Int(size % 512)
        if remainder != 0 {
            try sink.write([UInt8](repeating: 0, count: 512 - remainder))
        }
    }

    func finish() throws {
        try sink.write([UInt8](repeating: 0, count: 1024))
    }

    private func writeLongLink(_ bytes: [UInt8], typeflag: UInt8) throws {
        let payload = bytes + [0]
        try sink.write(Self.header(name: Array("././@LongLink".utf8), mode: 0o644, size: Int64(payload.count), modificationTime: 0, typeflag: typeflag, linkName: []))
        try sink.write(payload)
        try finishContents(size: Int64(payload.count))
    }

    static func header(name: [UInt8], mode: UInt16, size: Int64, modificationTime: Int64, typeflag: UInt8, linkName: [UInt8]) -> [UInt8] {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: [UInt8], at offset: Int, width: Int) {
            for (index, byte) in bytes.prefix(width).enumerated() {
                block[offset + index] = byte
            }
        }
        func octal(_ value: Int64, at offset: Int, width: Int) {
            let digits = String(value, radix: 8)
            put(Array((String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits).utf8), at: offset, width: width - 1)
        }
        put(name, at: 0, width: 100)
        octal(Int64(mode), at: 100, width: 8)
        octal(0, at: 108, width: 8)
        octal(0, at: 116, width: 8)
        octal(size, at: 124, width: 12)
        octal(modificationTime, at: 136, width: 12)
        put([UInt8](repeating: 0x20, count: 8), at: 148, width: 8)
        block[156] = typeflag
        put(linkName, at: 157, width: 100)
        put(Array("ustar  ".utf8), at: 257, width: 8)
        put(Array("root".utf8), at: 265, width: 32)
        put(Array("wheel".utf8), at: 297, width: 32)
        octal(block.reduce(0) { $0 + Int64($1) }, at: 148, width: 7)
        block[154] = 0
        block[155] = 0x20
        return block
    }
}
