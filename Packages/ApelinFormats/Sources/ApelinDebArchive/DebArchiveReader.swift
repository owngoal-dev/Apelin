// Adapted from Irisin (MIT, OwnGoal Studio):
// Packages/AptRepository/Sources/AptRepository/Helper/ArchiveStream.swift and
// ArchiveStream+Preparation.swift.

import ApelinDebian
import ArchiveKit
import Foundation

public enum DebArchiveReader {
    public enum Source: Sendable {
        case path(String)
        case data(Data)
    }

    public enum EntryKind: Sendable, Hashable {
        case file
        case directory
        case symbolicLink(target: String)
        case hardLink(target: String)
        case other(fileType: UInt32)
    }

    public struct Entry: Sendable, Hashable {
        public var path: String
        public var kind: EntryKind
        public var mode: UInt16
        public var userID, groupID: Int64
        public var userName, groupName: String?
        public var size, modificationTime: Int64
        public var contents: Data?
    }

    public struct Contents: Sendable {
        public var members: [String]
        public var controlFiles: [String: Data]
        public var entries: [Entry]

        public func control() throws -> DebianControlFile {
            guard let bytes = controlFiles["control"], let text = String(data: bytes, encoding: .utf8) else {
                throw PackageFormatError.notDebianPackage("control.tar has no control file")
            }
            return try DebianControlFile(parsing: text)
        }

        public var files: [String] {
            entries.filter { $0.kind != .directory }.map(\.path)
        }

        public var directories: [String] {
            entries.filter { $0.kind == .directory }.map(\.path)
        }
    }

    private static let chunkSize = 64 * 1024
    public static let controlMemberLimit: Int64 = 1 << 20

    public static func control(of source: Source) throws -> String {
        try withUTF8Names {
            try withOuter(source) { outer in
                var header: OpaquePointer?
                while true {
                    let status = archive_read_next_header(outer, &header)
                    if status == ARCHIVE_EOF {
                        break
                    }
                    try check(status, outer)
                    guard isControlMember(pathname(header)) else {
                        archive_read_data_skip(outer)
                        continue
                    }
                    guard archive_entry_size(header) <= 64 * 1024 * 1024 else {
                        throw PackageFormatError.tooLarge("control.tar is over 64 MiB")
                    }
                    var found: String?
                    try withInner(outer) { inner in
                        var file: OpaquePointer?
                        while archive_read_next_header(inner, &file) == ARCHIVE_OK {
                            let name = pathname(file)
                            guard name == "control" || name == "./control" else {
                                archive_read_data_skip(inner)
                                continue
                            }
                            guard archive_entry_size(file) <= controlMemberLimit else {
                                throw PackageFormatError.tooLarge("control is over \(controlMemberLimit) bytes")
                            }
                            found = try String(decoding: readData(inner), as: UTF8.self)
                            return
                        }
                    }
                    guard let found else { throw PackageFormatError.notDebianPackage("control.tar has no control file") }
                    return found
                }
                throw PackageFormatError.notDebianPackage("no control.tar member")
            }
        }
    }

    public static func contents(of source: Source, contentsLimit: Int64 = 0, maximumEntryCount: Int = 1_000_000) throws -> Contents {
        try withUTF8Names {
            try withOuter(source) { outer in
                var result = Contents(members: [], controlFiles: [:], entries: [])
                var seenPaths = Set<String>()
                var controlSeen = false, dataSeen = false
                var header: OpaquePointer?
                while true {
                    let status = archive_read_next_header(outer, &header)
                    if status == ARCHIVE_EOF {
                        break
                    }
                    try check(status, outer)
                    let name = pathname(header)
                    result.members.append(name)
                    if result.members.count == 1 {
                        guard name == "debian-binary" else {
                            throw PackageFormatError.notDebianPackage("the first member is \(name.debugDescription)")
                        }
                        guard archive_entry_size(header) <= 64, try readData(outer) == Data("2.0\n".utf8) else {
                            throw PackageFormatError.notDebianPackage("debian-binary is not 2.0")
                        }
                        continue
                    }
                    let isControl = isControlMember(name)
                    guard isControl || isDataMember(name) else {
                        archive_read_data_skip(outer)
                        continue
                    }
                    guard isControl ? (!controlSeen && !dataSeen) : (controlSeen && !dataSeen) else {
                        throw PackageFormatError.notDebianPackage("control.tar and data.tar are out of order or repeated")
                    }
                    if isControl {
                        controlSeen = true
                    } else {
                        dataSeen = true
                    }
                    try withInner(outer) { inner in
                        var entry: OpaquePointer?
                        while true {
                            let status = archive_read_next_header(inner, &entry)
                            if status == ARCHIVE_EOF {
                                break
                            }
                            try check(status, inner)
                            let relative = try PackagePath.relative(pathname(entry))
                            if relative.isEmpty {
                                continue
                            }
                            if isControl {
                                if archive_entry_size(entry) <= controlMemberLimit, archive_entry_filetype(entry) == S_IFREG {
                                    result.controlFiles[relative] = try readData(inner)
                                }
                                continue
                            }
                            guard seenPaths.insert(relative).inserted else {
                                throw PackageFormatError.notDebianPackage("/\(relative) appears twice")
                            }
                            guard result.entries.count < maximumEntryCount else {
                                throw PackageFormatError.tooLarge("more than \(maximumEntryCount) entries")
                            }
                            try result.entries.append(describe(entry!, path: "/" + relative, inner, contentsLimit: contentsLimit))
                        }
                    }
                }
                guard controlSeen, dataSeen else { throw PackageFormatError.notDebianPackage("control.tar or data.tar is missing") }
                return result
            }
        }
    }

    private static func isControlMember(_ name: String) -> Bool {
        name == "control.tar" || name.hasPrefix("control.tar.")
    }

    private static func isDataMember(_ name: String) -> Bool {
        name == "data.tar" || name.hasPrefix("data.tar.")
    }

    private static func describe(_ entry: OpaquePointer, path: String, _ inner: OpaquePointer, contentsLimit: Int64) throws -> Entry {
        let kind: EntryKind
        if let target = archive_entry_hardlink(entry) {
            kind = try .hardLink(target: "/" + PackagePath.relative(String(cString: target)))
        } else {
            switch archive_entry_filetype(entry) {
            case S_IFREG: kind = .file
            case S_IFDIR: kind = .directory
            case S_IFLNK:
                guard let target = archive_entry_symlink(entry) else {
                    throw PackageFormatError.notDebianPackage("\(path) is a link with no target")
                }
                kind = .symbolicLink(target: String(cString: target))
            case let other: kind = .other(fileType: UInt32(other))
            }
        }
        let size = archive_entry_size(entry)
        let contents = (kind == .file && size <= contentsLimit) ? try readData(inner) : nil
        return Entry(
            path: path, kind: kind, mode: UInt16(archive_entry_perm(entry) & 0o7777),
            userID: archive_entry_uid(entry), groupID: archive_entry_gid(entry),
            userName: archive_entry_uname(entry).map { String(cString: $0) },
            groupName: archive_entry_gname(entry).map { String(cString: $0) },
            size: size, modificationTime: Int64(archive_entry_mtime(entry)), contents: contents,
        )
    }

    private static func withOuter<T>(_ source: Source, _ body: (OpaquePointer) throws -> T) throws -> T {
        let outer = try open(filters: false, format: archive_read_support_format_ar)
        defer { archive_read_free(outer) }
        switch source {
        case let .path(path):
            try check(archive_read_open_filename(outer, path, chunkSize), outer)
            return try body(outer)
        case let .data(data):
            return try data.withUnsafeBytes { bytes in
                try check(archive_read_open_memory(outer, bytes.baseAddress, bytes.count), outer)
                return try body(outer)
            }
        }
    }

    private static func withInner(_ outer: OpaquePointer, _ body: (OpaquePointer) throws -> Void) throws {
        let inner = try open(filters: true, format: archive_read_support_format_tar)
        defer { archive_read_free(inner) }
        let member = Member(outer: outer)
        try check(archive_read_open(inner, Unmanaged.passUnretained(member).toOpaque(), nil, { _, client, buffer in
            guard let client else { return -1 }
            let member = Unmanaged<Member>.fromOpaque(client).takeUnretainedValue()
            buffer?.pointee = UnsafeRawPointer(member.buffer)
            return archive_read_data(member.outer, member.buffer, DebArchiveReader.chunkSize)
        }, nil), inner)
        try withExtendedLifetime(member) { try body(inner) }
    }

    private final class Member {
        let outer: OpaquePointer
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: DebArchiveReader.chunkSize, alignment: 1)
        init(outer: OpaquePointer) {
            self.outer = outer
        }

        deinit { buffer.deallocate() }
    }

    /// Per-thread UTF-8 `LC_CTYPE` so libarchive decodes PAX UTF-8 paths under the C locale.
    private static func withUTF8Names<T>(_ body: () throws -> T) rethrows -> T {
        let previous = uselocale(nil)
        guard let base = duplocale(previous) else { return try body() }
        guard let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", base) else {
            freelocale(base)
            return try body()
        }
        uselocale(utf8)
        defer { uselocale(previous); freelocale(utf8) }
        return try body()
    }

    private static func open(filters: Bool, format: (OpaquePointer?) -> Int32) throws -> OpaquePointer {
        guard let archive = archive_read_new() else { throw PackageFormatError.archive("archive_read_new failed") }
        if filters {
            archive_read_support_filter_all(archive)
        }
        _ = format(archive)
        return archive
    }

    private static func readData(_ archive: OpaquePointer) throws -> Data {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = buffer.withUnsafeMutableBytes { archive_read_data(archive, $0.baseAddress, $0.count) }
            if count < 0 {
                throw PackageFormatError.archive(message(archive))
            }
            if count == 0 {
                break
            }
            output.append(buffer, count: count)
        }
        return output
    }

    private static func pathname(_ entry: OpaquePointer?) -> String {
        archive_entry_pathname(entry).map { String(cString: $0) } ?? ""
    }

    private static func check(_ status: Int32, _ archive: OpaquePointer) throws {
        guard status == ARCHIVE_OK else { throw PackageFormatError.archive(message(archive)) }
    }

    private static func message(_ archive: OpaquePointer) -> String {
        archive_error_string(archive).map { String(cString: $0) } ?? "libarchive error"
    }
}
