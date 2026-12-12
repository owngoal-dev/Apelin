import ApelinCore
import ApelinProtocol
import ArchiveKit
import Darwin
import Foundation

/// Unpacks archives entry by entry without `archive_read_extract`, enforcing
/// path containment, `lstat`-verified directories (preventing symlink redirects),
/// `O_EXCL | O_NOFOLLOW` regular files without set-id/sticky bits, safe hard links,
/// and byte/entry/depth bounds.
public struct ArchiveExtractor: Sendable {
    public struct Limits: Sendable {
        public var maximumBytes: Int64
        public var maximumEntries: Int
        public var maximumDepth: Int

        public init(maximumBytes: Int64 = 16 << 30, maximumEntries: Int = 1_000_000, maximumDepth: Int = 64) {
            self.maximumBytes = maximumBytes
            self.maximumEntries = maximumEntries
            self.maximumDepth = maximumDepth
        }
    }

    public enum Input: Sendable { case path(String), descriptor(Int32) }

    public var limits: Limits

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// Returns how many entries were written. `skipping` sees each entry's path components and leaves out those it picks.
    @discardableResult
    public func extract(
        _ input: Input, into destination: URL, reporter: TaskReporter = .silent, skipping: ([String]) -> Bool = { _ in false },
    ) throws -> Int {
        try Self.openRead(input, configure: { archive in
            archive_read_support_filter_all(archive)
            archive_read_support_format_tar(archive)
            archive_read_support_format_zip(archive)
            archive_read_support_format_cpio(archive)
            archive_read_support_format_7zip(archive)
            archive_read_support_format_rar(archive)
            archive_read_support_format_rar5(archive)
        }) { try walk($0, into: destination.standardizedFileURL, reporter: reporter, skipping: skipping) }
    }

    private func walk(_ archive: OpaquePointer, into root: URL, reporter: TaskReporter, skipping: ([String]) -> Bool) throws -> Int {
        var seen = Set<String>(), written: Int64 = 0, count = 0
        let throttle = ProgressThrottle()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }

        try Self.forEachEntry(in: archive, what: "read the archive", reporter: reporter) { entry in
            guard let rawName = Self.entryName(entry) else { throw ApelinError(.badRequest, "an archive entry has no name") }
            let components = try Self.components(of: rawName, maximumDepth: limits.maximumDepth)
            if components.isEmpty || skipping(components) {
                return
            }
            let relative = components.joined(separator: "/")
            guard seen.insert(relative).inserted else { throw ApelinError(.badRequest, "\(relative) appears twice in the archive") }
            count += 1
            guard count <= limits.maximumEntries else { throw ApelinError(.badRequest, "the archive has more than \(limits.maximumEntries) entries") }

            let parent = try makeDirectories(Array(components.dropLast()), under: root)
            let target = parent.appendingPathComponent(components.last!)

            if let hardlink = Self.entryHardlink(entry) {
                let linked = try Self.components(of: hardlink, maximumDepth: limits.maximumDepth).joined(separator: "/")
                guard seen.contains(linked) else { throw ApelinError(.badRequest, "\(relative) links to \(linked), which comes later or not at all") }
                var metadata = stat()
                let source = root.appendingPathComponent(linked).path
                guard lstat(source, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                    throw ApelinError(.badRequest, "\(relative) links to \(linked), which is not a file")
                }
                guard link(source, target.path) == 0 else { throw Self.posix("link \(relative)") }
                return
            }

            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                _ = try makeDirectories(components, under: root)
            case S_IFLNK:
                guard let destination = Self.entrySymlink(entry) else { throw ApelinError(.badRequest, "\(relative) is a link with no target") }
                guard !destination.isEmpty, !CanonicalPath.containsNUL(destination) else { throw ApelinError(.badRequest, "\(relative) is a link with a bad target") }
                guard symlink(destination, target.path) == 0 else { throw Self.posix("link \(relative)") }
            case S_IFREG:
                let size = archive_entry_size(entry)
                guard size >= 0, written + size <= limits.maximumBytes else {
                    throw ApelinError(.badRequest, "the archive unpacks to more than \(limits.maximumBytes) bytes")
                }
                written += try Self.extractRegularFile(
                    from: archive, to: target, executable: archive_entry_perm(entry) & 0o111 != 0,
                    relative: relative, buffer: buffer, reporter: reporter,
                ) { _, fileBytes in
                    guard written + fileBytes <= limits.maximumBytes else {
                        throw ApelinError(.badRequest, "the archive unpacks to more than \(limits.maximumBytes) bytes")
                    }
                }
                if throttle.shouldEmit() {
                    reporter.progress("extracting", completed: written, detail: relative)
                }
            default:
                throw ApelinError(.badRequest, "\(relative) is a device, FIFO or socket")
            }
        }
        reporter.progress("extracting", completed: written, detail: "\(count) entries")
        return count
    }

    // MARK: Shared libarchive & POSIX helpers

    static func openRead<T>(_ input: Input, rewind: Bool = false, what: String = "open the archive", configure: (OpaquePointer) -> Void, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard let archive = archive_read_new() else { throw ApelinError(.internal, "archive_read_new failed") }
        defer { archive_read_free(archive) }
        configure(archive)
        let status: Int32
        switch input {
        case let .path(path):
            status = archive_read_open_filename(archive, path, 1 << 20)
        case let .descriptor(descriptor):
            if rewind {
                // Rewind shared descriptors an earlier read may have advanced.
                guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw posix("rewind the file") }
            }
            status = archive_read_open_fd(archive, descriptor, 1 << 20)
        }
        guard status == ARCHIVE_OK else { throw archiveError(archive, what) }
        return try withUTF8Names { try body(archive) }
    }

    static func forEachEntry(in archive: OpaquePointer, what: String, reporter: TaskReporter, _ body: (OpaquePointer) throws -> Void) throws {
        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(archive, &entry)
            if status == ARCHIVE_EOF {
                break
            }
            guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let entry else { throw archiveError(archive, what) }
            try reporter.checkCancelled()
            try body(entry)
        }
    }

    /// Creates `target` with `O_EXCL | O_NOFOLLOW` and streams the current entry's bytes into it.
    @discardableResult
    static func extractRegularFile(
        from archive: OpaquePointer, to target: URL, executable: Bool, relative: String,
        buffer: UnsafeMutableRawPointer, bufferSize: Int = 1 << 20, reporter: TaskReporter,
        onChunk: (UnsafeRawBufferPointer, Int64) throws -> Void = { _, _ in },
    ) throws -> Int64 {
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, executable ? 0o755 : 0o644)
        guard fd >= 0 else { throw posix("create \(relative)") }
        defer { close(fd) }
        var fileBytes: Int64 = 0
        while true {
            let read = archive_read_data(archive, buffer, bufferSize)
            if read == 0 {
                break
            }
            guard read > 0 else { throw archiveError(archive, "read \(relative)") }
            fileBytes += Int64(read)
            try onChunk(UnsafeRawBufferPointer(start: buffer, count: read), fileBytes)
            try writeAll(buffer, count: read, to: fd, label: relative)
            try reporter.checkCancelled()
        }
        return fileBytes
    }

    static func writeAll(_ buffer: UnsafeRawPointer, count: Int, to descriptor: Int32, label: String) throws {
        var offset = 0
        while offset < count {
            let wrote = Darwin.write(descriptor, buffer + offset, count - offset)
            if wrote < 0, errno == EINTR {
                continue
            }
            guard wrote > 0 else { throw posix("write \(label)") }
            offset += wrote
        }
    }

    static func entryName(_ entry: OpaquePointer) -> String? {
        if let name = archive_entry_pathname_utf8(entry) {
            return String(cString: name)
        }
        return archive_entry_pathname(entry).map(legacyName)
    }

    /// Reads a name that is not UTF-8, as zips made on Windows in Chinese hold it, as GB 18030.
    private static func legacyName(_ name: UnsafePointer<CChar>) -> String {
        let encoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(validatingCString: name) ?? String(cString: name, encoding: String.Encoding(rawValue: encoding)) ?? String(cString: name)
    }

    static func entrySymlink(_ entry: OpaquePointer) -> String? {
        (archive_entry_symlink_utf8(entry) ?? archive_entry_symlink(entry)).map { String(cString: $0) }
    }

    static func entryHardlink(_ entry: OpaquePointer) -> String? {
        (archive_entry_hardlink_utf8(entry) ?? archive_entry_hardlink(entry)).map { String(cString: $0) }
    }

    static func archiveError(_ archive: OpaquePointer, _ what: String, code: ApelinError.Code = .badRequest) -> ApelinError {
        ApelinError(code, "\(what): \(archive_error_string(archive).map { String(cString: $0) } ?? "libarchive error")")
    }

    /// Creates each directory below `root`, verifying existing levels with `lstat` to refuse symlinks.
    func makeDirectories(_ components: [String], under root: URL) throws -> URL {
        var current = root
        for component in components {
            current = current.appendingPathComponent(component, isDirectory: true)
            var metadata = stat()
            if lstat(current.path, &metadata) == 0 {
                guard metadata.st_mode & S_IFMT == S_IFDIR else {
                    throw ApelinError(.badRequest, "\(component) in the archive is a link or file where a folder is needed")
                }
                continue
            }
            guard mkdir(current.path, 0o755) == 0 else { throw Self.posix("make \(component)") }
        }
        return current
    }

    static func components(of name: String, maximumDepth: Int) throws -> [String] {
        guard !CanonicalPath.containsNUL(name) else { throw ApelinError(.badRequest, "an archive entry name has a NUL") }
        guard !name.hasPrefix("/") else { throw ApelinError(.badRequest, "\(name) is an absolute path") }
        let components = CanonicalPath.components(name).map(String.init)
        guard !components.contains("..") else { throw ApelinError(.badRequest, "\(name) leads outside the archive") }
        guard components.count <= maximumDepth else { throw ApelinError(.badRequest, "\(name) is nested too deep") }
        return components
    }

    static func posix(_ what: String) -> ApelinError {
        ApelinError(.internal, "\(what): \(String(cString: strerror(errno)))")
    }

    /// Sets UTF-8 `LC_CTYPE` on this thread only so libarchive preserves Unicode names.
    static func withUTF8Names<T>(_ body: () throws -> T) rethrows -> T {
        let previous = uselocale(nil)
        guard let base = duplocale(previous) else { return try body() }
        guard let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", base) else { freelocale(base); return try body() }
        uselocale(utf8)
        defer { uselocale(previous); freelocale(utf8) }
        return try body()
    }
}
