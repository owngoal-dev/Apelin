import Compression
import CryptoKit
import CToolchainSystem
import Darwin
import Foundation

public struct ToolchainArchiveLimits: Sendable {
    public var expandedBytes: Int64 = 8 * 1024 * 1024 * 1024
    public var entries = 200_000, pathDepth = 64
    public init() {}
}

struct PackageArchive {
    let limits: ToolchainArchiveLimits

    static func readXarTOC(_ reader: BinaryReader, checkVersion: Bool) throws -> (headerSize: Int, packed: Data, expanded: UInt64) {
        let header = try reader.read(28)
        guard header.prefix(4) == Data("xar!".utf8), try !checkVersion || header.number(6, as: UInt16.self, big: true) == 1 else {
            throw ToolchainFailure("The package format is not supported. Choose another toolchain.")
        }
        let headerSize = try Int(header.number(4, as: UInt16.self, big: true))
        let compressed = try header.u64(8, big: true), expanded = try header.u64(16, big: true)
        guard compressed <= 16 * 1024 * 1024, !checkVersion || (headerSize >= 28 && expanded <= 64 * 1024 * 1024) else {
            throw ToolchainFailure("The package index is invalid or exceeds the size limit.")
        }
        try reader.seek(UInt64(headerSize))
        return try (headerSize, reader.read(Int(compressed)), expanded)
    }

    func extract(_ package: URL, to destination: URL) throws {
        let reader = try BinaryReader(package)
        let (headerSize, packed, expanded) = try Self.readXarTOC(reader, checkVersion: true)
        var xml = Data(count: Int(expanded)), size = uLongf(expanded)
        let status = xml.withUnsafeMutableBytes { out in packed.withUnsafeBytes { input in
            uncompress(out.bindMemory(to: UInt8.self).baseAddress!, &size, input.bindMemory(to: UInt8.self).baseAddress!, uLong(packed.count))
        } }
        guard status == Z_OK, size == expanded else { throw ToolchainFailure("The package index is damaged. Download the toolchain again.") }
        let toc = XarTOC()
        let parser = XMLParser(data: xml); parser.delegate = toc; parser.shouldResolveExternalEntities = false
        guard parser.parse(), let payload = toc.payload, payload.offset >= 0, payload.length > 12 else {
            throw ToolchainFailure("The package contains invalid or unsupported content.")
        }
        let start = UInt64(headerSize) + UInt64(packed.count) + UInt64(payload.offset)
        guard start <= reader.size, UInt64(payload.length) <= reader.size - start else {
            throw ToolchainFailure("The package index points beyond the end of the file.")
        }
        func hashPayload<H: HashFunction>(_: H.Type) throws -> String {
            try reader.seek(start)
            var remaining = payload.length, hasher = H()
            while remaining > 0 {
                try Task.checkCancellation()
                let data = try reader.read(Int(min(4 * 1024 * 1024, remaining)))
                hasher.update(data: data); remaining -= Int64(data.count)
            }
            return hex(hasher.finalize())
        }
        let actual = switch payload.algorithm {
        case "sha1": try hashPayload(Insecure.SHA1.self)
        case "sha256": try hashPayload(SHA256.self)
        default: throw ToolchainFailure("The package uses an unsupported integrity check.")
        }
        guard actual == payload.checksum else { throw ToolchainFailure("The package content failed its integrity check. Download the toolchain again.") }
        try reader.seek(start)
        let pbzx = try PBZXReader(reader: reader, end: start + UInt64(payload.length))
        try directory(destination)
        try extractCPIO(pbzx, root: canonical(destination))
    }

    func extractCPIO(_ stream: ByteReader, root: URL) throws {
        var count = 0, total: Int64 = 0, links: [(URL, String)] = [], seen = Set<String>()
        var hardlinks: [String: URL] = [:], deferredHardlinks: [(URL, String)] = []
        func num(_ data: Data, _ start: Int, _ len: Int, radix: Int) throws -> Int {
            guard let n = Int(String(decoding: data[start ..< start + len], as: UTF8.self), radix: radix), n >= 0 else {
                throw ToolchainFailure("The package contains invalid file metadata.")
            }
            return n
        }
        while true {
            try Task.checkCancellation()
            let magic = try stream.read(6)
            let headerSize, alignment, mode, bytes, nameSize, inode, linkCount: Int
            let device: String
            if magic == Data("070707".utf8) {
                let h = try stream.read(70); headerSize = 76; alignment = 1
                device = try String(num(h, 0, 6, radix: 8)); inode = try num(h, 6, 6, radix: 8)
                mode = try num(h, 12, 6, radix: 8); linkCount = try num(h, 30, 6, radix: 8)
                nameSize = try num(h, 53, 6, radix: 8); bytes = try num(h, 59, 11, radix: 8)
            } else if magic == Data("070701".utf8) {
                let h = try stream.read(104); headerSize = 110; alignment = 4
                inode = try num(h, 0, 8, radix: 16); mode = try num(h, 8, 8, radix: 16)
                linkCount = try num(h, 32, 8, radix: 16); bytes = try num(h, 48, 8, radix: 16)
                device = try "\(num(h, 56, 8, radix: 16)):\(num(h, 64, 8, radix: 16))"; nameSize = try num(h, 88, 8, radix: 16)
            } else {
                throw ToolchainFailure("The package uses an unsupported archive format.")
            }
            guard nameSize > 0, nameSize <= 4096, Int64(bytes) <= limits.expandedBytes - total else {
                throw ToolchainFailure("The package has an invalid file name or exceeds the size limit.")
            }
            let nameData = try stream.read(nameSize)
            guard nameData.last == 0, !nameData.dropLast().contains(0), let name = String(data: nameData.dropLast(), encoding: .utf8) else {
                throw ToolchainFailure("The package contains an invalid file path.")
            }
            _ = try stream.read((alignment - (headerSize + nameSize) % alignment) % alignment)
            guard name != "TRAILER!!!" else { break }
            count += 1; total += Int64(bytes)
            guard count <= limits.entries else { throw ToolchainFailure("The package contains too many files. Choose another toolchain.") }
            let parts = name.split(separator: "/").map(String.init).filter { $0 != "." }
            guard !name.hasPrefix("/"), !parts.contains(".."), parts.count <= limits.pathDepth else {
                throw ToolchainFailure("The package contains an unsafe or overly nested path.")
            }
            if parts.isEmpty {
                guard mode & 0o170000 == 0o040000, bytes == 0 else { throw ToolchainFailure("The package root is not a valid folder.") }
                continue
            }
            let relative = parts.joined(separator: "/")
            guard seen.insert(relative).inserted else { throw ToolchainFailure("The package contains a duplicate path: \(relative).") }
            let target = root.appendingPathComponent(relative)
            try directory(target.deletingLastPathComponent())
            guard try contained(canonical(target.deletingLastPathComponent()), in: root) else {
                throw ToolchainFailure("A package folder resolves outside the extraction folder.")
            }
            switch mode & 0o170000 {
            case 0o040000:
                guard bytes == 0 else { throw ToolchainFailure("The package contains a folder with invalid file data.") }
                try directory(target)
            case 0o100000:
                // Symlinks are deferred until the end, so extraction can never traverse through one.
                let key = "\(device):\(inode)"
                if linkCount > 1, bytes == 0 {
                    deferredHardlinks.append((target, key))
                } else {
                    let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(mode & 0o755))
                    guard fd >= 0 else { throw ToolchainFailure("Unable to extract a package file.") }
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    var remaining = bytes
                    while remaining > 0 {
                        try Task.checkCancellation()
                        let chunk = try stream.read(min(1024 * 1024, remaining)); try file.write(contentsOf: chunk); remaining -= chunk.count
                    }
                    try file.close()
                    if linkCount > 1 {
                        hardlinks[key] = target
                    }
                }
            case 0o120000:
                guard bytes > 0, bytes <= 4096, let link = try String(data: stream.read(bytes), encoding: .utf8),
                      !link.utf8.contains(0), !link.hasPrefix("/")
                else { throw ToolchainFailure("The package contains an unsafe symbolic link.") }
                guard resolveRelative(link, from: relative, allowRoot: true) != nil else {
                    throw ToolchainFailure("A package symbolic link points outside the extraction folder: \(relative) -> \(link).")
                }
                links.append((target, link))
            default: throw ToolchainFailure("The package contains an unsupported file type.")
            }
            _ = try stream.read((alignment - bytes % alignment) % alignment)
        }
        for (target, key) in deferredHardlinks {
            if let original = hardlinks[key] {
                try FileManager.default.linkItem(at: original, to: target)
            } else {
                guard FileManager.default.createFile(atPath: target.path, contents: Data(), attributes: [.posixPermissions: 0o644]) else {
                    throw ToolchainFailure("Unable to extract a linked package file.")
                }
                hardlinks[key] = target
            }
        }
        let linkMap = try Dictionary(uniqueKeysWithValues: links.map { try (relativePath($0.0, under: root), $0.1) })
        // Validate complete link chains before creating any link (missing in-tree targets are allowed).
        for name in linkMap.keys {
            var pending = name.split(separator: "/").map(String.init), resolved: [String] = [], hops = 0
            while !pending.isEmpty {
                let part = pending.removeFirst()
                guard part != "." else { continue }
                guard part != ".." else {
                    guard !resolved.isEmpty else { throw ToolchainFailure("A package symbolic link resolves outside the extraction folder.") }
                    resolved.removeLast(); continue
                }
                resolved.append(part)
                guard let destination = linkMap[resolved.joined(separator: "/")] else { continue }
                hops += 1; guard hops <= 40 else { throw ToolchainFailure("The package contains too many nested symbolic links.") }
                resolved.removeLast(); pending = destination.split(separator: "/").map(String.init) + pending
            }
        }
        for (target, link) in links {
            try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: link)
        }
        for (target, _) in links {
            guard let resolved = try? canonical(target), !contained(resolved, in: root) else { continue }
            throw ToolchainFailure("A package symbolic link resolves outside the extraction folder.")
        }
    }
}

protocol ByteReader { func read(_ count: Int) throws -> Data }

final class BinaryReader: ByteReader {
    let file: FileHandle
    let size: UInt64
    @objc dynamic var offset: UInt64 = 0

    init(_ url: URL) throws {
        file = try FileHandle(forReadingFrom: url); size = try file.seekToEnd(); try file.seek(toOffset: 0)
    }

    deinit { try? file.close() }

    @objc dynamic func seek(_ offset: UInt64) throws {
        guard offset <= size else { throw ToolchainFailure("The package points beyond the end of the file.") }
        try file.seek(toOffset: offset); self.offset = offset
    }

    func read(_ count: Int) throws -> Data {
        guard count >= 0, UInt64(count) <= size - offset else { throw ToolchainFailure("The package is incomplete.") }
        let data = try autoreleasepool { try file.read(upToCount: count) } ?? Data()
        guard data.count == count else { throw ToolchainFailure("The package is incomplete.") }
        offset += UInt64(count); return data
    }
}

/// Decodes up to `window` independent XZ/raw pbzx chunks concurrently and yields bytes in order.
final class PBZXReader: ByteReader {
    let reader: BinaryReader, end: UInt64, window: Int
    var buffer = Data()
    @objc dynamic var cursor = 0
    private var decoded: [Data] = []
    @objc dynamic static var defaultWindow: Int {
        min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
    }

    init(reader: BinaryReader, end: UInt64, window: Int = PBZXReader.defaultWindow) throws {
        self.reader = reader; self.end = end; self.window = max(1, window)
        guard try reader.read(4) == Data("pbzx".utf8) else { throw ToolchainFailure("The package uses an unsupported compression format.") }
        let chunkSize = try reader.read(8).u64(0, big: true)
        guard chunkSize > 0, chunkSize <= 64 * 1024 * 1024 else { throw ToolchainFailure("The package uses an unsupported compression block size.") }
    }

    func read(_ count: Int) throws -> Data {
        var result = Data(); result.reserveCapacity(count)
        while result.count < count {
            if cursor == buffer.count {
                try Task.checkCancellation()
                if decoded.isEmpty {
                    try fill()
                }
                buffer = decoded.removeFirst(); cursor = 0
            }
            let length = min(count - result.count, buffer.count - cursor)
            result.append(buffer[cursor ..< cursor + length]); cursor += length
        }
        return result
    }

    @objc private dynamic func fill() throws {
        var chunks: [(expanded: Int, input: Data)] = []
        repeat {
            guard reader.offset <= end, end - reader.offset >= 16 else {
                guard !chunks.isEmpty else { throw ToolchainFailure("The compressed package content is incomplete. Download the toolchain again.") }
                break
            }
            let h = try reader.read(16)
            let expanded = try h.u64(0, big: true), packed = try h.u64(8, big: true)
            guard expanded > 0, expanded <= 64 * 1024 * 1024, packed > 0, packed <= 64 * 1024 * 1024, packed <= end - reader.offset else {
                throw ToolchainFailure("A compressed package block is invalid or exceeds the size limit.")
            }
            try chunks.append((Int(expanded), reader.read(Int(packed))))
        } while chunks.count < window
        decoded = try concurrentMap(chunks) {
            try Self.decode($0.input, expanded: $0.expanded)
        }
    }

    static func decode(_ input: Data, expanded: Int) throws -> Data {
        guard input.count != expanded else { return input }
        var output = Data(count: expanded)
        let count = output.withUnsafeMutableBytes { out in input.withUnsafeBytes { src in
            compression_decode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count, src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZMA)
        } }
        guard count == expanded else { throw ToolchainFailure("The compressed package content is damaged.") }
        return output
    }
}

private final class XarTOC: NSObject, XMLParserDelegate {
    struct Payload { let offset, length: Int64; let checksum, algorithm: String }
    var payload: Payload?
    private var stack: [String] = [], text = "", fields: [String: String] = [:]
    @objc private dynamic var fileDepth = 0

    @objc dynamic func parser(_: XMLParser, didStartElement name: String, namespaceURI _: String?, qualifiedName _: String?, attributes: [String: String]) {
        stack.append(name); text = ""
        if name == "archived-checksum", fileDepth == 1 {
            fields["checksumAlgorithm"] = attributes["style"]
        }
        guard name == "file" else { return }
        fileDepth += 1; if fileDepth == 1 {
            fields = [:]
        }
    }

    @objc dynamic func parser(_: XMLParser, foundCharacters string: String) {
        text += string
    }

    @objc dynamic func parser(_: XMLParser, didEndElement name: String, namespaceURI _: String?, qualifiedName _: String?) {
        if fileDepth == 1 {
            fields[stack.suffix(2).joined(separator: "/")] = text
        }
        if name == "file" {
            if fileDepth == 1, fields["file/name"] == "Payload",
               let offset = Int64(fields["data/offset"] ?? ""), let length = Int64(fields["data/length"] ?? "")
            {
                payload = Payload(offset: offset, length: length, checksum: fields["data/archived-checksum"] ?? "", algorithm: fields["checksumAlgorithm"] ?? "")
            }
            fileDepth -= 1
        }
        stack.removeLast(); text = ""
    }
}
