import ApelinDebian
import Foundation

public struct DebEntry: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case directory
        case file(FileContent)
        case symbolicLink(target: String)
    }

    public enum FileContent: Sendable, Hashable {
        case data(Data)
        case file(path: String)
    }

    public var path: String
    public var kind: Kind
    public var mode: UInt16
    public var modificationTime: Int64?

    public init(path: String, kind: Kind, mode: UInt16, modificationTime: Int64? = nil) {
        self.path = path
        self.kind = kind
        self.mode = mode
        self.modificationTime = modificationTime
    }

    public static func directory(_ path: String, mode: UInt16 = 0o755) -> DebEntry {
        DebEntry(path: path, kind: .directory, mode: mode)
    }

    public static func file(_ path: String, contents: Data, mode: UInt16 = 0o644) -> DebEntry {
        DebEntry(path: path, kind: .file(.data(contents)), mode: mode)
    }

    public static func file(_ path: String, copying sourcePath: String, mode: UInt16 = 0o644) -> DebEntry {
        DebEntry(path: path, kind: .file(.file(path: sourcePath)), mode: mode)
    }

    public static func symbolicLink(_ path: String, target: String) -> DebEntry {
        DebEntry(path: path, kind: .symbolicLink(target: target), mode: 0o755)
    }

    public static func tree(fromDirectory sourceDirectory: String, at packagePath: String) throws -> [DebEntry] {
        _ = try PackagePath.components(ofAbsolute: packagePath)
        var entries: [DebEntry] = []
        try walk(sourceDirectory, packagePath: packagePath, into: &entries)
        return entries
    }

    private static func walk(_ source: String, packagePath: String, into entries: inout [DebEntry]) throws {
        var status = stat()
        guard lstat(source, &status) == 0 else { throw PackageFormatError.system(errno: errno, "lstat \(source)") }
        let mode = UInt16(status.st_mode & 0o7777)
        switch status.st_mode & S_IFMT {
        case S_IFDIR:
            entries.append(DebEntry(path: packagePath, kind: .directory, mode: mode))
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: source).sorted() } catch {
                throw PackageFormatError.system(errno: EIO, "list \(source)")
            }
            for name in names {
                guard PackagePath.isValidComponent(name) else { throw PackageFormatError.invalidPath("\(source)/\(name)".debugDescription) }
                let child = packagePath == "/" ? "/" + name : packagePath + "/" + name
                try walk(source + "/" + name, packagePath: child, into: &entries)
            }
        case S_IFREG:
            entries.append(DebEntry(path: packagePath, kind: .file(.file(path: source)), mode: mode))
        case S_IFLNK:
            let target: String
            do { target = try FileManager.default.destinationOfSymbolicLink(atPath: source) } catch {
                throw PackageFormatError.system(errno: EIO, "readlink \(source)")
            }
            entries.append(DebEntry(path: packagePath, kind: .symbolicLink(target: target), mode: mode))
        default:
            throw PackageFormatError.invalidEntry("\(source) is not a file, directory or symbolic link")
        }
    }
}

public enum MaintainerScript: String, Sendable, Hashable, CaseIterable, Comparable {
    case preinst, postinst, prerm, postrm
    case extrainst = "extrainst_"

    public static func < (lhs: MaintainerScript, rhs: MaintainerScript) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Deterministic Debian binary package writer (`debian-binary`, `control.tar.<ext>`, `data.tar.<ext>`).
public struct DebPackageWriter: Sendable {
    public var control: DebianControlFile
    public var entries: [DebEntry] = []
    public var maintainerScripts: [MaintainerScript: Data] = [:]
    public var controlFiles: [String: Data] = [:]
    public var compression: DebCompression = .zstd
    public var controlCompression: DebCompression?
    public var modificationTime: Int64 = 0

    public init(control: DebianControlFile) {
        self.control = control
    }

    public func data() throws -> Data {
        let sink = MemorySink()
        try write(into: sink)
        return sink.data
    }

    public func write(toPath path: String) throws {
        guard !path.isEmpty, !path.utf8.contains(0) else { throw PackageFormatError.invalidPath(path.debugDescription) }
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent().path
        var template = Array((directory + "/." + url.lastPathComponent + ".XXXXXX").utf8CString)
        let descriptor = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard descriptor >= 0 else { throw PackageFormatError.system(errno: errno, "create \(directory)") }
        let temporary = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var renamed = false
        defer {
            close(descriptor)
            if !renamed {
                unlink(temporary)
            }
        }
        try write(into: DescriptorSink(descriptor: descriptor))
        guard fchmod(descriptor, 0o644) == 0 else { throw PackageFormatError.system(errno: errno, "chmod") }
        guard fsync(descriptor) == 0 else { throw PackageFormatError.system(errno: errno, "fsync") }
        guard rename(temporary, path) == 0 else { throw PackageFormatError.system(errno: errno, "rename to \(path)") }
        renamed = true
    }

    public func installedSize() throws -> Int64 {
        try Self.installedSize(of: normalizedEntries())
    }

    private func write(into sink: PatchableSink) throws {
        let entries = try normalizedEntries()
        var control = control
        control["Installed-Size"] = try String(Self.installedSize(of: entries))
        let members = try controlMembers(control.rendered())

        let ar = try ArWriter(sink: sink, modificationTime: modificationTime)
        try ar.addMember(name: "debian-binary", contents: Data("2.0\n".utf8))
        let controlCodec = controlCompression ?? compression
        try ar.addMember(name: "control.tar" + controlCodec.memberSuffix) { member in
            try writeTar(into: member, compression: controlCodec) { tar in
                try tar.writeHeader(name: "./", kind: .directory, mode: 0o755, modificationTime: modificationTime)
                for (name, mode, contents) in members {
                    try writeFile(contents, as: "./" + name, mode: mode, modificationTime: modificationTime, to: tar)
                }
            }
        }
        try ar.addMember(name: "data.tar" + compression.memberSuffix) { member in
            try writeTar(into: member, compression: compression) { tar in
                for entry in entries {
                    try write(entry, to: tar)
                }
            }
        }
    }

    private func controlMembers(_ controlText: String) throws -> [(String, UInt16, Data)] {
        var members: [(String, UInt16, Data)] = [("control", 0o644, Data(controlText.utf8))]
        for script in maintainerScripts.keys.sorted() {
            members.append((script.rawValue, 0o755, maintainerScripts[script]!))
        }
        let reserved = Set(["control"] + MaintainerScript.allCases.map(\.rawValue))
        for name in controlFiles.keys.sorted() {
            guard PackagePath.isValidComponent(name), name.utf8.count <= 250, !reserved.contains(name) else {
                throw PackageFormatError.invalidEntry("control member \(name.debugDescription)")
            }
            members.append((name, 0o644, controlFiles[name]!))
        }
        return members
    }

    private func writeTar(into member: ByteSink, compression: DebCompression, _ body: (TarWriter) throws -> Void) throws {
        let compressor = try compression == .none ? nil : CompressingSink(compression: compression, into: member)
        let tar = TarWriter(sink: compressor ?? member)
        try body(tar)
        try tar.finish()
        try compressor?.finish()
    }

    private func write(_ entry: NormalizedEntry, to tar: TarWriter) throws {
        let time = entry.entry.modificationTime ?? modificationTime
        let mode = entry.entry.mode
        switch entry.entry.kind {
        case .directory:
            try tar.writeHeader(name: entry.tarName, kind: .directory, mode: mode, modificationTime: time)
        case let .symbolicLink(target):
            try tar.writeHeader(name: entry.tarName, kind: .symbolicLink(target: target), mode: 0o777, modificationTime: time)
        case let .file(.data(contents)):
            try writeFile(contents, as: entry.tarName, mode: mode, modificationTime: time, to: tar)
        case let .file(.file(source)):
            try streamFile(source, as: entry.tarName, mode: mode, modificationTime: time, to: tar)
        }
    }

    private func writeFile(_ contents: Data, as name: String, mode: UInt16, modificationTime: Int64, to tar: TarWriter) throws {
        try tar.writeHeader(name: name, kind: .file(size: Int64(contents.count)), mode: mode, modificationTime: modificationTime)
        try contents.withUnsafeBytes { try tar.writeContents($0) }
        try tar.finishContents(size: Int64(contents.count))
    }

    private func streamFile(_ source: String, as name: String, mode: UInt16, modificationTime: Int64, to tar: TarWriter) throws {
        let descriptor = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw PackageFormatError.system(errno: errno, "open \(source)") }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw PackageFormatError.system(errno: errno, "stat \(source)") }
        guard status.st_mode & S_IFMT == S_IFREG else { throw PackageFormatError.invalidEntry("\(source) is not a regular file") }
        let size = Int64(status.st_size)
        try tar.writeHeader(name: name, kind: .file(size: size), mode: mode, modificationTime: modificationTime)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 16)
        defer { buffer.deallocate() }
        var remaining = size
        while remaining > 0 {
            let got = read(descriptor, buffer.baseAddress, min(buffer.count, Int(remaining)))
            if got < 0 {
                if errno == EINTR {
                    continue
                }
                throw PackageFormatError.system(errno: errno, "read \(source)")
            }
            guard got > 0 else { throw PackageFormatError.invalidEntry("\(source) shrank while it was being packaged") }
            try tar.writeContents(UnsafeRawBufferPointer(rebasing: buffer[0 ..< got]))
            remaining -= Int64(got)
        }
        guard read(descriptor, buffer.baseAddress, 1) == 0 else {
            throw PackageFormatError.invalidEntry("\(source) grew while it was being packaged")
        }
        try tar.finishContents(size: size)
    }

    private struct NormalizedEntry {
        var components: [String]
        var entry: DebEntry

        var tarName: String {
            let joined = components.joined(separator: "/")
            if case .directory = entry.kind {
                return joined.isEmpty ? "./" : "./" + joined + "/"
            }
            return "./" + joined
        }
    }

    private func normalizedEntries() throws -> [NormalizedEntry] {
        var byPath: [[String]: NormalizedEntry] = [:]
        for entry in entries {
            let components = try PackagePath.components(ofAbsolute: entry.path)
            guard entry.mode & ~0o7777 == 0 else { throw PackageFormatError.invalidEntry("\(entry.path) has mode bits outside 0o7777") }
            switch entry.kind {
            case let .symbolicLink(target):
                guard !target.isEmpty, !target.utf8.contains(0), !target.utf8.contains(0x0A) else {
                    throw PackageFormatError.invalidEntry("\(entry.path) has an invalid link target")
                }
                guard !components.isEmpty else { throw PackageFormatError.invalidEntry("the root cannot be a link") }
            case .file:
                guard !components.isEmpty else { throw PackageFormatError.invalidEntry("the root cannot be a file") }
            case .directory: break
            }
            guard byPath[components] == nil else { throw PackageFormatError.invalidEntry("\(entry.path) is listed twice") }
            byPath[components] = NormalizedEntry(components: components, entry: entry)
        }
        for components in Array(byPath.keys) {
            for depth in 0 ..< components.count {
                let parent = Array(components[0 ..< depth])
                if let existing = byPath[parent] {
                    guard case .directory = existing.entry.kind else {
                        throw PackageFormatError.invalidEntry("\(existing.entry.path) holds entries but is not a directory")
                    }
                    continue
                }
                byPath[parent] = NormalizedEntry(components: parent, entry: .directory("/" + parent.joined(separator: "/")))
            }
        }
        byPath[[]] = byPath[[]] ?? NormalizedEntry(components: [], entry: .directory("/"))
        return byPath.values.sorted { lhs, rhs in
            for (left, right) in zip(lhs.components, rhs.components) where left != right {
                return left.utf8.lexicographicallyPrecedes(right.utf8)
            }
            return lhs.components.count < rhs.components.count
        }
    }

    private static func installedSize(of entries: [NormalizedEntry]) throws -> Int64 {
        var kibibytes: Int64 = 0
        for entry in entries where !entry.components.isEmpty {
            switch entry.entry.kind {
            case .directory, .symbolicLink: kibibytes += 1
            case let .file(.data(contents)): kibibytes += (Int64(contents.count) + 1023) / 1024
            case let .file(.file(source)):
                var status = stat()
                guard lstat(source, &status) == 0 else { throw PackageFormatError.system(errno: errno, "lstat \(source)") }
                kibibytes += (Int64(status.st_size) + 1023) / 1024
            }
        }
        return kibibytes
    }
}
