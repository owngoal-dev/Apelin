// Ported from Xrash (XrashKit/Sources/XrashSymbols/ByteReader.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

/// Bounds-checked sequential reader over a region of `Data`.
struct ByteReader {
    enum Failure: Error { case outOfBounds }

    private let data: Data
    private let start: Int
    private let end: Int
    private var index: Int

    init(_ data: Data, start: Int = 0, count: Int? = nil) throws {
        let base = data.startIndex + start
        let limit = count.map { base + $0 } ?? data.endIndex
        guard start >= 0, base >= data.startIndex, base <= limit, limit <= data.endIndex else {
            throw Failure.outOfBounds
        }
        self.data = data
        self.start = base
        end = limit
        index = base
    }

    var offset: Int {
        index - start
    }

    var count: Int {
        end - start
    }

    var remaining: Int {
        end - index
    }

    var isAtEnd: Bool {
        index >= end
    }

    mutating func seek(to offset: Int) throws {
        guard offset >= 0, offset <= count else { throw Failure.outOfBounds }
        index = start + offset
    }

    mutating func skip(_ byteCount: Int) throws {
        guard byteCount >= 0, byteCount <= remaining else { throw Failure.outOfBounds }
        index += byteCount
    }

    mutating func integer<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard size <= remaining else { throw Failure.outOfBounds }
        defer { index += size }
        return data.withUnsafeBytes {
            T(littleEndian: $0.loadUnaligned(fromByteOffset: index - data.startIndex, as: T.self))
        }
    }

    mutating func byte() throws -> UInt8 {
        try integer(UInt8.self)
    }

    mutating func bigEndianInteger<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        try T(bigEndian: integer(T.self).littleEndian)
    }

    mutating func bytes(_ byteCount: Int) throws -> Data {
        guard byteCount >= 0, byteCount <= remaining else { throw Failure.outOfBounds }
        defer { index += byteCount }
        return data.subdata(in: index ..< index + byteCount)
    }

    mutating func unsignedLEB() throws -> UInt64 {
        var value: UInt64 = 0, shift: UInt64 = 0
        while true {
            let b = try byte()
            if shift < 64 {
                value |= UInt64(b & 0x7F) << shift
            }
            shift += 7
            if b & 0x80 == 0 {
                return value
            }
            guard shift <= 70 else { throw Failure.outOfBounds }
        }
    }

    mutating func signedLEB() throws -> Int64 {
        var value: UInt64 = 0, shift: UInt64 = 0, last: UInt8 = 0
        while true {
            let b = try byte()
            last = b
            if shift < 64 {
                value |= UInt64(b & 0x7F) << shift
            }
            shift += 7
            if b & 0x80 == 0 {
                break
            }
            guard shift <= 70 else { throw Failure.outOfBounds }
        }
        if shift < 64, last & 0x40 != 0 {
            value |= ~0 << shift
        }
        return Int64(bitPattern: value)
    }

    mutating func cString() throws -> String {
        var scan = index
        while scan < end, data[scan] != 0 {
            scan += 1
        }
        guard scan < end else { throw Failure.outOfBounds }
        let text = String(decoding: data[index ..< scan], as: UTF8.self)
        index = scan + 1
        return text
    }

    mutating func paddedName(_ byteCount: Int) throws -> String {
        try String(decoding: bytes(byteCount).prefix { $0 != 0 }, as: UTF8.self)
    }
}
