import ApelinCore
import ApelinProtocol
import ArchiveKit
import CryptoKit
import Darwin
import Foundation

public struct TransferLimits: Sendable {
    public var manifestBytes: Int
    public var payloadBytes: Int64
    public var members: Int
    public var depth: Int

    public init(manifestBytes: Int = 64 << 20, payloadBytes: Int64 = 32 << 30, members: Int = 1_000_000, depth: Int = 64) {
        self.manifestBytes = manifestBytes; self.payloadBytes = payloadBytes; self.members = members; self.depth = depth
    }
}

/// Walks a directory with `lstat` (never following symlinks) into sorted, hashed transfer members.
struct TransferTree {
    let root: URL
    var members: [TransferMember] = []
    var sources: [String: URL] = [:]
    var leftOut: [String] = []

    struct Rules {
        var skip: (String, Bool) throws -> Bool = { _, _ in false }
        /// Drop unportable entries (escaping links, special files) with notes instead of failing.
        var lenient = false
    }

    static func collect(_ root: URL, rules: Rules = Rules(), reporter: TaskReporter) throws -> TransferTree {
        guard let base = CanonicalPath.resolve(root.path) else { throw ApelinError(.notFound, "\(root.lastPathComponent) is not there") }
        var tree = TransferTree(root: URL(fileURLWithPath: base, isDirectory: true))
        var scanned: Int64 = 0
        let throttle = ProgressThrottle()
        reporter.progress("collecting", completed: 0)
        try tree.walk(tree.root, relative: [], rules: rules, scanned: &scanned, throttle: throttle, reporter: reporter)

        var links: [[String]: String] = [:]
        for member in tree.members where member.kind == .link {
            links[member.path.split(separator: "/").map(String.init)] = member.target
        }
        let outside = links.keys.filter { !ToolchainPackager.staysInside($0, links: links) }.map { $0.joined(separator: "/") }
        if !outside.isEmpty {
            guard rules.lenient else { throw ApelinError(.conflict, "\(outside.sorted()[0]) links outside \(root.lastPathComponent)") }
            let dropped = Set(outside)
            tree.members.removeAll { dropped.contains($0.path) }
            tree.leftOut += outside.sorted().map { "\($0) (a link leading outside)" }
        }
        reporter.progress("collecting", completed: scanned)
        try tree.hashFiles(reporter: reporter)
        return tree
    }

    private mutating func walk(_ folder: URL, relative: [String], rules: Rules, scanned: inout Int64, throttle: ProgressThrottle, reporter: TaskReporter) throws {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
        catch { throw ApelinError(.unavailable, "cannot read \(relative.joined(separator: "/")): \(error)") }
        for name in names {
            try reporter.checkCancelled()
            let components = relative + [name], path = components.joined(separator: "/"), url = folder.appendingPathComponent(name)
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0 else { throw ArchiveExtractor.posix("read \(path)") }
            let type = metadata.st_mode & S_IFMT
            scanned += 1
            if throttle.shouldEmit() {
                reporter.progress("collecting", completed: scanned, detail: path)
            }
            if try rules.skip(path, type == S_IFDIR) {
                continue
            }
            switch type {
            case S_IFDIR:
                members.append(TransferMember(path: path, kind: .directory))
                try walk(url, relative: components, rules: rules, scanned: &scanned, throttle: throttle, reporter: reporter)
            case S_IFREG:
                members.append(TransferMember(path: path, kind: .file, size: Int64(metadata.st_size), executable: metadata.st_mode & 0o111 != 0 ? true : nil))
                sources[path] = url
            case S_IFLNK:
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? ""
                guard !target.isEmpty, !target.hasPrefix("/"), !CanonicalPath.containsNUL(target) else {
                    guard rules.lenient else { throw ApelinError(.conflict, "\(path) is an absolute link") }
                    leftOut.append("\(path) (an absolute link)"); continue
                }
                members.append(TransferMember(path: path, kind: .link, target: target))
            default:
                guard rules.lenient else { throw ApelinError(.conflict, "\(path) is a device, FIFO or socket") }
                leftOut.append("\(path) (not a file, folder or link)")
            }
        }
    }

    private mutating func hashFiles(reporter: TaskReporter) throws {
        reporter.stage("hashing")
        let total = members.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        var completed: Int64 = 0
        let throttle = ProgressThrottle()
        reporter.progress("hashing", completed: 0, total: total)
        for index in members.indices where members[index].kind == .file {
            try reporter.checkCancelled()
            let member = members[index]
            guard let source = sources[member.path] else { throw ApelinError(.internal, "no source for \(member.path)") }
            let (digest, size) = try TransferDigest.file(source, inside: root) { count in
                try reporter.checkCancelled()
                if throttle.shouldEmit() {
                    reporter.progress("hashing", completed: completed + count, total: total, detail: member.path)
                }
            }
            guard size == member.size else { throw ApelinError(.conflict, "\(member.path) changed while it was being exported; export it again") }
            members[index].sha256 = digest
            completed += size
        }
        reporter.progress("hashing", completed: completed, total: total)
    }
}

/// Writes a pax+zstd transfer archive (`manifest.json`, then `payload/<path>`), re-hashing each file as it streams.
struct TransferArchiveWriter {
    var root: URL
    var sources: [String: URL]

    func write(_ manifest: TransferManifest, to destination: URL, reporter: TaskReporter) throws {
        reporter.progress("packing", completed: 0, total: manifest.payloadBytes)
        guard let archive = archive_write_new() else { throw ApelinError(.internal, "archive_write_new failed") }
        defer { archive_write_free(archive) }
        try check(archive, archive_write_set_format_pax_restricted(archive), "choose the tar format")
        try check(archive, archive_write_add_filter_zstd(archive), "choose zstd")
        try check(archive, archive_write_set_bytes_per_block(archive, 0), "set the block size")
        try check(archive, archive_write_open_filename(archive, destination.path), "create \(destination.lastPathComponent)")

        try ArchiveExtractor.withUTF8Names {
            let manifestData = try JSONCoding.encoder(pretty: true).encode(manifest)
            try header(archive, TransferManifest.fileName, type: S_IFREG, mode: 0o644, size: Int64(manifestData.count))
            try manifestData.withUnsafeBytes { try writeData(archive, $0) }

            let total = manifest.payloadBytes, throttle = ProgressThrottle()
            var written: Int64 = 0
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
            defer { buffer.deallocate() }
            for member in manifest.members {
                try reporter.checkCancelled()
                let name = TransferManifest.payloadPrefix + member.path
                switch member.kind {
                case .directory: try header(archive, name, type: S_IFDIR, mode: 0o755, size: 0)
                case .link: try header(archive, name, type: S_IFLNK, mode: 0o755, size: 0, link: member.target)
                case .file:
                    guard let source = sources[member.path], let size = member.size else { throw ApelinError(.internal, "no source for \(member.path)") }
                    try header(archive, name, type: S_IFREG, mode: member.executable == true ? 0o755 : 0o644, size: size)
                    let fd = try TransferDigest.openFile(source, inside: root)
                    defer { close(fd) }
                    var hash = SHA256(), count: Int64 = 0
                    while true {
                        let read = Darwin.read(fd, buffer, 1 << 20)
                        if read < 0, errno == EINTR {
                            continue
                        }
                        guard read >= 0 else { throw ArchiveExtractor.posix("read \(member.path)") }
                        if read == 0 {
                            break
                        }
                        count += Int64(read)
                        guard count <= size else { break }
                        let chunk = UnsafeRawBufferPointer(start: buffer, count: read)
                        hash.update(bufferPointer: chunk)
                        try writeData(archive, chunk)
                        written += Int64(read)
                        if throttle.shouldEmit() {
                            reporter.progress("packing", completed: written, total: total, detail: member.path)
                        }
                        try reporter.checkCancelled()
                    }
                    guard count == size, TransferDigest.hex(hash.finalize()) == member.sha256 else {
                        throw ApelinError(.conflict, "\(member.path) changed while it was being exported; export it again")
                    }
                }
            }
            reporter.progress("packing", completed: written, total: total, detail: "\(manifest.members.count) members")
        }
        try check(archive, archive_write_close(archive), "finish \(destination.lastPathComponent)")
    }

    private func header(_ archive: OpaquePointer, _ name: String, type: mode_t, mode: mode_t, size: Int64, link: String? = nil) throws {
        guard let entry = archive_entry_new() else { throw ApelinError(.internal, "archive_entry_new failed") }
        defer { archive_entry_free(entry) }
        archive_entry_set_pathname_utf8(entry, name)
        archive_entry_set_filetype(entry, UInt32(type))
        archive_entry_set_perm(entry, mode)
        archive_entry_set_size(entry, size)
        archive_entry_set_uid(entry, 0); archive_entry_set_gid(entry, 0); archive_entry_set_mtime(entry, 0, 0)
        if let link {
            archive_entry_set_symlink_utf8(entry, link)
        }
        try check(archive, archive_write_header(archive, entry), "write \(name)")
    }

    private func writeData(_ archive: OpaquePointer, _ bytes: UnsafeRawBufferPointer) throws {
        guard let base = bytes.baseAddress else { return }
        var done = 0
        while done < bytes.count {
            let wrote = archive_write_data(archive, base + done, bytes.count - done)
            guard wrote > 0 else { throw ArchiveExtractor.archiveError(archive, "write the archive", code: .internal) }
            done += wrote
        }
    }

    private func check(_ archive: OpaquePointer, _ status: Int32, _ what: String) throws {
        guard status == ARCHIVE_OK || status == ARCHIVE_WARN else { throw ArchiveExtractor.archiveError(archive, what, code: .internal) }
    }
}

/// Validates and unpacks a zstd tar transfer archive without `archive_read_extract`, verifying every
/// member against `manifest.json` (kind, size, SHA-256, link containment, and completeness).
struct TransferArchiveReader {
    var limits = TransferLimits()

    func manifest(_ input: ArchiveExtractor.Input) throws -> TransferManifest {
        try withArchive(input) { try readManifest($0) }
    }

    func extract(_ input: ArchiveExtractor.Input, into destination: URL, reporter: TaskReporter) throws -> TransferManifest {
        try withArchive(input) { archive in
            let manifest = try readManifest(archive)
            try payload(archive, manifest: manifest, into: destination.standardizedFileURL, reporter: reporter)
            return manifest
        }
    }

    private func withArchive<T>(_ input: ArchiveExtractor.Input, _ body: (OpaquePointer) throws -> T) throws -> T {
        try ArchiveExtractor.openRead(input, rewind: true, what: "open the file", configure: { archive in
            archive_read_support_filter_zstd(archive); archive_read_support_format_tar(archive)
        }, body)
    }

    private func readManifest(_ archive: OpaquePointer) throws -> TransferManifest {
        var entry: OpaquePointer?
        let status = archive_read_next_header(archive, &entry)
        guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let entry,
              ArchiveExtractor.entryName(entry) == TransferManifest.fileName, archive_entry_filetype(entry) == S_IFREG
        else { throw ApelinError(.badRequest, "This is not an Apelin transfer file. Choose another file.") }
        let size = archive_entry_size(entry)
        guard size > 0, size <= Int64(limits.manifestBytes) else { throw ApelinError(.badRequest, "This file is damaged. Export it again.") }
        var data = Data(count: Int(size)), offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < raw.count {
                let read = archive_read_data(archive, raw.baseAddress! + offset, raw.count - offset)
                guard read > 0 else { throw ArchiveExtractor.archiveError(archive, "read \(TransferManifest.fileName)") }
                offset += read
            }
        }
        let manifest: TransferManifest
        do { manifest = try JSONCoding.decode(TransferManifest.self, from: data) }
        catch { throw ApelinError(.badRequest, "This file is damaged. Export it again.") }
        try Self.check(manifest, limits: limits)
        return manifest
    }

    static func check(_ manifest: TransferManifest, limits: TransferLimits) throws {
        guard manifest.formatVersion <= TransferManifest.currentFormatVersion else {
            throw ApelinError(.badRequest, "This file was made by a newer version of Apelin. Update Apelin to open it.")
        }
        guard manifest.formatVersion >= 1 else { throw ApelinError(.badRequest, "Apelin cannot open this file. Export it again.") }
        guard !manifest.id.isEmpty, !CanonicalPath.containsNUL(manifest.id), !manifest.name.isEmpty else {
            throw ApelinError(.badRequest, "The file is missing its name or identifier. Export it again.")
        }
        switch manifest.kind {
        case .toolchain where manifest.toolchain == nil: throw ApelinError(.badRequest, "The file is missing its toolchain information. Export the toolchain again.")
        case .sdk where manifest.sdk == nil: throw ApelinError(.badRequest, "The file is missing its SDK information. Export the SDK again.")
        case .project where manifest.project == nil: throw ApelinError(.badRequest, "The file is missing its project information. Export the project again.")
        default: break
        }
        guard manifest.members.count <= limits.members else { throw ApelinError(.badRequest, "the file has more than \(limits.members) members") }
        var seen = Set<String>(), links: [[String]: String] = [:], total: Int64 = 0
        for member in manifest.members {
            let components = try ArchiveExtractor.components(of: member.path, maximumDepth: limits.depth)
            guard !components.isEmpty, components.joined(separator: "/") == member.path else {
                throw ApelinError(.badRequest, "\(member.path.debugDescription) is not a plain path")
            }
            // Case-folded so two names APFS aliases cannot collide.
            guard seen.insert(member.path.lowercased()).inserted else { throw ApelinError(.badRequest, "\(member.path) is listed twice") }
            switch member.kind {
            case .directory: break
            case .file:
                guard let size = member.size, size >= 0, let digest = member.sha256, TransferDigest.isHex(digest) else {
                    throw ApelinError(.badRequest, "\(member.path) has no size or digest")
                }
                total += size
                guard total <= limits.payloadBytes else { throw ApelinError(.badRequest, "the file unpacks to more than \(limits.payloadBytes) bytes") }
            case .link:
                guard let target = member.target, !target.isEmpty, !target.hasPrefix("/"), !CanonicalPath.containsNUL(target) else {
                    throw ApelinError(.badRequest, "\(member.path) is a link with a bad target")
                }
                links[components] = target
            }
        }
        for components in links.keys where !ToolchainPackager.staysInside(components, links: links) {
            throw ApelinError(.badRequest, "\(components.joined(separator: "/")) links outside the file's contents")
        }
    }

    private func payload(_ archive: OpaquePointer, manifest: TransferManifest, into root: URL, reporter: TaskReporter) throws {
        var expected = Dictionary(uniqueKeysWithValues: manifest.members.map { ($0.path, $0) })
        let total = manifest.payloadBytes, throttle = ProgressThrottle(), extractor = ArchiveExtractor()
        var written: Int64 = 0
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }

        try ArchiveExtractor.forEachEntry(in: archive, what: "read the file", reporter: reporter) { entry in
            guard let name = ArchiveExtractor.entryName(entry), name.hasPrefix(TransferManifest.payloadPrefix) else {
                throw ApelinError(.badRequest, "the file carries \(ArchiveExtractor.entryName(entry) ?? "a nameless member"), outside its payload")
            }
            let components = try ArchiveExtractor.components(of: String(name.dropFirst(TransferManifest.payloadPrefix.count)), maximumDepth: limits.depth)
            let relative = components.joined(separator: "/")
            guard let member = expected.removeValue(forKey: relative) else {
                throw ApelinError(.badRequest, "the file carries \(relative), which its manifest does not list (or lists once)")
            }
            guard ArchiveExtractor.entryHardlink(entry) == nil else { throw ApelinError(.badRequest, "\(relative) is a hard link") }
            let type = archive_entry_filetype(entry)
            switch member.kind {
            case .directory:
                guard type == S_IFDIR else { throw ApelinError(.badRequest, "\(relative) is not the folder the manifest lists") }
                _ = try extractor.makeDirectories(components, under: root)
            case .link:
                guard type == S_IFLNK else { throw ApelinError(.badRequest, "\(relative) is not the link the manifest lists") }
                guard let target = ArchiveExtractor.entrySymlink(entry), target == member.target else {
                    throw ApelinError(.badRequest, "\(relative) does not link where the manifest says")
                }
                let parent = try extractor.makeDirectories(Array(components.dropLast()), under: root)
                guard symlink(target, parent.appendingPathComponent(components.last!).path) == 0 else { throw ArchiveExtractor.posix("link \(relative)") }
            case .file:
                guard type == S_IFREG, let size = member.size, archive_entry_size(entry) == size else {
                    throw ApelinError(.badRequest, "\(relative) is not the file the manifest lists")
                }
                let parent = try extractor.makeDirectories(Array(components.dropLast()), under: root)
                var hash = SHA256()
                let count = try ArchiveExtractor.extractRegularFile(
                    from: archive, to: parent.appendingPathComponent(components.last!),
                    executable: member.executable == true, relative: relative, buffer: buffer, reporter: reporter,
                ) { chunk, fileBytes in
                    guard fileBytes <= size else { throw ApelinError(.badRequest, "\(relative) is longer than the manifest says") }
                    hash.update(bufferPointer: chunk)
                    written += Int64(chunk.count)
                    if throttle.shouldEmit() {
                        reporter.progress("reading", completed: written, total: total, detail: relative)
                    }
                }
                guard count == size, TransferDigest.hex(hash.finalize()) == member.sha256 else {
                    throw ApelinError(.badRequest, "This file is damaged or was changed after it was exported (\(relative)). Export it again.")
                }
            }
        }
        if let missing = expected.keys.sorted().first {
            throw ApelinError(.badRequest, "the file lacks \(missing), which its manifest lists")
        }
        reporter.progress("reading", completed: written, total: total, detail: "\(manifest.members.count) members")
    }
}

enum TransferDigest {
    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isHex(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    static func file(_ url: URL, inside root: URL? = nil, progress: (Int64) throws -> Void = { _ in }) throws -> (sha256: String, size: Int64) {
        let input = try openFile(url, inside: root)
        defer { close(input) }
        return try stream(input, name: url.lastPathComponent, writingTo: nil, progress: progress)
    }

    /// Copies a regular file (inside `root`, no symlinks) to a new `O_EXCL | O_NOFOLLOW` file while hashing.
    static func copyHashing(_ source: URL, inside root: URL? = nil, to destination: URL, progress: (Int64) throws -> Void = { _ in }) throws -> (sha256: String, size: Int64) {
        let input = try openFile(source, inside: root)
        defer { close(input) }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ArchiveExtractor.posix("create \(destination.lastPathComponent)") }
        do {
            let result = try stream(input, name: source.lastPathComponent, writingTo: output, progress: progress)
            close(output)
            return result
        } catch {
            close(output); unlink(destination.path); throw error
        }
    }

    private static func stream(_ input: Int32, name: String, writingTo output: Int32?, progress: (Int64) throws -> Void) throws -> (sha256: String, size: Int64) {
        var hash = SHA256(), size: Int64 = 0
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let read = Darwin.read(input, buffer, 1 << 20)
            if read < 0, errno == EINTR {
                continue
            }
            guard read >= 0 else { throw ArchiveExtractor.posix("read \(name)") }
            if read == 0 {
                break
            }
            size += Int64(read)
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: read))
            try progress(size)
            if let output {
                try ArchiveExtractor.writeAll(buffer, count: read, to: output, label: name)
            }
        }
        return (hex(hash.finalize()), size)
    }

    /// Verifies the opened descriptor is a regular file whose actual path (`F_GETPATH`) stays inside `root`.
    static func openFile(_ url: URL, inside root: URL?) throws -> Int32 {
        guard !CanonicalPath.containsNUL(url.path) else { throw ApelinError(.badRequest, "a file path contains NUL") }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ArchiveExtractor.posix("open \(url.lastPathComponent)") }
        do {
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw ApelinError(.conflict, "\(url.lastPathComponent) is no longer a regular file")
            }
            if let root {
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard let canonicalRoot = CanonicalPath.resolve(root.path),
                      fcntl(descriptor, F_GETPATH, &path) == 0,
                      let canonical = CanonicalPath.resolve(String(cString: path)),
                      CanonicalPath.isCanonical(canonical, inside: canonicalRoot)
                else { throw ApelinError(.conflict, "\(url.lastPathComponent) moved outside the export folder") }
            }
            return descriptor
        } catch { close(descriptor); throw error }
    }
}
