// Adapted from Fila (MIT, OwnGoal Studio): FilaFormats/DescriptorReader.swift.

import Foundation

/// Positional `pread(2)` or in-memory byte reader; never moves a shared file offset.
struct ByteReader: Sendable {
    private enum Source: Sendable {
        case owned(OwnedDescriptor)
        case memory(Data)
    }

    private let source: Source
    let byteCount: Int64

    init(contentsOfFile path: String) throws {
        guard !path.utf8.contains(0) else { throw FormatFailure.system(errno: EINVAL) }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw FormatFailure.system(errno: errno) }
        let owned = OwnedDescriptor(descriptor)
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FormatFailure.system(errno: errno) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else { throw FormatFailure.system(errno: EINVAL) }
        byteCount = Int64(status.st_size)
        source = .owned(owned)
    }

    init(data: Data) {
        source = .memory(data)
        byteCount = Int64(data.count)
    }

    func readUpTo(at offset: Int64, count: Int) throws -> Data {
        guard count > 0, offset >= 0, offset < byteCount else { return Data() }
        let count = min(count, Int(byteCount - offset))
        switch source {
        case let .memory(data):
            let start = data.startIndex + Int(offset)
            return data.subdata(in: start ..< start + count)
        case let .owned(owned):
            return try Self.pread(owned.descriptor, at: offset, count: count)
        }
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        let data = try readUpTo(at: offset, count: count)
        guard data.count == count else { throw FormatFailure.damaged("it is truncated") }
        return data
    }

    private static func pread(_ descriptor: Int32, at offset: Int64, count: Int) throws -> Data {
        var buffer = Data(count: count)
        var filled = 0
        while filled < count {
            let got = buffer.withUnsafeMutableBytes { raw in
                Foundation.pread(descriptor, raw.baseAddress!.advanced(by: filled), count - filled, off_t(offset) + off_t(filled))
            }
            if got < 0 {
                if errno == EINTR {
                    continue
                }
                throw FormatFailure.system(errno: errno)
            }
            if got == 0 {
                break
            }
            filled += got
        }
        buffer.removeSubrange(filled...)
        return buffer
    }
}

final class OwnedDescriptor: Sendable {
    let descriptor: Int32
    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

extension Data {
    func littleEndian<T: FixedWidthInteger>(at offset: Int) throws -> T {
        try T(littleEndian: load(at: offset))
    }

    func bigEndian<T: FixedWidthInteger>(at offset: Int) throws -> T {
        try T(bigEndian: load(at: offset))
    }

    func integer<T: FixedWidthInteger>(at offset: Int, bigEndian: Bool) throws -> T {
        bigEndian ? try self.bigEndian(at: offset) : try littleEndian(at: offset)
    }

    private func load<T: FixedWidthInteger>(at offset: Int) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset <= count - size else { throw FormatFailure.damaged("it is truncated") }
        var value = T.zero
        _ = Swift.withUnsafeMutableBytes(of: &value) { copyBytes(to: $0, from: (startIndex + offset) ..< (startIndex + offset + size)) }
        return value
    }

    func string(at offset: Int, count length: Int) throws -> String {
        guard offset >= 0, length >= 0, offset <= count - length else { throw FormatFailure.damaged("a name inside it is truncated") }
        let start = startIndex + offset
        return String(decoding: self[start ..< start + length].prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}
