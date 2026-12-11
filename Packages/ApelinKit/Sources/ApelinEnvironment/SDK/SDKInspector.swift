import ApelinCore
import ApelinMachO
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// SDK metadata read from its own files (never folder names; e.g. Theos's `iPhoneOS16.5.sdk` is 16.4).
public struct SDKIdentity: Sendable, Equatable {
    public var canonicalName: String
    public var version: String
    public var targets: [String]
    public var swiftCompilerVersion: String?
    public var warnings: [String]
}

public struct SDKInspection: Sendable {
    public var identity: SDKIdentity
    public var digest: String
    public var fileCount: Int
    public var byteCount: Int64
    public var warnings: [String]
}

/// Validates and hashes an SDK tree: enforces symlink containment, rejects special files,
/// and restricts Mach-O files (including fat and static archive members) to link inputs only.
public struct SDKInspector: Sendable {
    public var maximumDepth = 64

    public init() {}

    /// Finds the unique folder (at most 3 levels deep) containing `SDKSettings.json`.
    public func locateRoot(in folder: URL) throws -> URL {
        var found: [URL] = []
        func search(_ url: URL, depth: Int) {
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else { return }
            if lstat(url.appendingPathComponent("SDKSettings.json").path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG {
                found.append(url); return
            }
            guard depth < 3, let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return }
            for name in names.sorted() where name != "__MACOSX" && !name.hasPrefix(".") {
                search(url.appendingPathComponent(name, isDirectory: true), depth: depth + 1)
            }
        }
        search(folder, depth: 0)
        guard let root = found.first else { throw ApelinError(.badRequest, "No SDK found. Choose an SDK folder or archive.") }
        guard found.count == 1 else {
            throw ApelinError(.badRequest, "Multiple SDKs found: \(found.map(\.lastPathComponent).joined(separator: ", ")). Import one SDK at a time.")
        }
        return root
    }

    // MARK: Identity

    public func identify(_ root: URL) throws -> SDKIdentity {
        let settingsURL = root.appendingPathComponent("SDKSettings.json")
        try requireInside(settingsURL, root: root)
        guard let data = FileManager.default.contents(atPath: settingsURL.path), data.count < 4 << 20,
              let settings = try? JSONCoding.decode(JSONValue.self, from: data)
        else { throw ApelinError(.badRequest, "The SDK settings file is damaged. Choose another SDK.") }
        guard let canonicalName = settings["CanonicalName"]?.stringValue, Self.isPlainName(canonicalName) else {
            throw ApelinError(.badRequest, "The SDK has no valid name. Choose another SDK.")
        }
        guard canonicalName.lowercased().hasPrefix("iphoneos") else {
            throw ApelinError(.badRequest, "\(canonicalName) is not an iPhoneOS SDK. Choose an iPhoneOS SDK.")
        }
        guard let version = settings["Version"]?.stringValue, !version.isEmpty, Self.isPlainName(version) else {
            throw ApelinError(.badRequest, "The SDK has no valid version. Choose another SDK.")
        }

        var warnings: [String] = []
        let tbd = root.appendingPathComponent("System/Library/Frameworks/Foundation.framework/Foundation.tbd")
        try requireInside(tbd, root: root)
        guard let tbdData = FileManager.default.contents(atPath: tbd.path), tbdData.count < 64 << 20 else {
            throw ApelinError(.badRequest, "The SDK is missing its Foundation framework. Choose another SDK.")
        }
        let targets = Self.tbdTargets(String(decoding: tbdData, as: UTF8.self))
        guard !targets.isEmpty else { throw ApelinError(.badRequest, "The SDK's Foundation framework is damaged. Choose another SDK.") }
        if !targets.contains("arm64-ios") {
            // Community 27.0 SDK lists arm64e/arm64e.x1 only, though ld still links arm64 against it.
            warnings.append("Foundation.tbd lists no arm64-ios target (\(targets.joined(separator: ", "))); arm64 links are unverified")
        }
        return SDKIdentity(canonicalName: canonicalName, version: version, targets: targets, swiftCompilerVersion: swiftCompilerVersion(root), warnings: warnings)
    }

    /// Parses targets from TBD v5 JSON, v4 YAML (`targets:`), or v3 YAML (`archs:` + `platform:`).
    static func tbdTargets(_ text: String) -> [String] {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
           let json = try? JSONCoding.decode(JSONValue.self, from: Data(text.utf8)),
           case let .array(infos)? = json["target_info"]
        {
            return infos.compactMap { $0["target"]?.stringValue }
        }
        if let targets = yamlList("targets:", in: text) {
            return targets
        }
        guard let archs = yamlList("\narchs:", in: text), let platformKey = text.range(of: "\nplatform:") else { return [] }
        let platform = text[platformKey.upperBound...].prefix { $0 != "\n" }
            .trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return platform.isEmpty ? [] : archs.map { "\($0)-\(platform)" }
    }

    private static func yamlList(_ key: String, in text: String) -> [String]? {
        guard let found = text.range(of: key) else { return nil }
        let rest = text[found.upperBound...]
        guard let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") else { return nil }
        return rest[rest.index(after: open) ..< close].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
            .filter { !$0.isEmpty }
    }

    private func swiftCompilerVersion(_ root: URL) -> String? {
        let swift = root.appendingPathComponent("usr/lib/swift")
        for folder in [swift.appendingPathComponent("Swift.swiftmodule"), swift] {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names.sorted() where name.hasSuffix(".swiftinterface") {
                let file = folder.appendingPathComponent(name)
                guard (try? requireInside(file, root: root)) != nil, let handle = FileHandle(forReadingAtPath: file.path) else { continue }
                defer { try? handle.close() }
                let head = String(decoding: handle.readData(ofLength: 4096), as: UTF8.self)
                for line in head.split(separator: "\n") where line.hasPrefix("// swift-compiler-version:") {
                    return line.dropFirst("// swift-compiler-version:".count).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    // MARK: Inspection

    public func inspect(_ root: URL, reporter: TaskReporter = .silent) throws -> SDKInspection {
        let identity = try identify(root)
        guard let canonicalRoot = CanonicalPath.resolve(root.path) else { throw ApelinError(.notFound, "the SDK folder no longer exists") }
        var walk = Walk(root: URL(fileURLWithPath: canonicalRoot, isDirectory: true), reporter: reporter)
        try walk.directory("", depth: 0, maximumDepth: maximumDepth)
        try walk.checkFiles()
        walk.lines.sort()
        var hash = SHA256()
        for line in walk.lines {
            hash.update(data: Data((line + "\n").utf8))
        }
        var warnings = identity.warnings
        if walk.danglingLinks > 0 {
            warnings.append("\(walk.danglingLinks) symbolic links inside the SDK lead nowhere")
        }
        return SDKInspection(identity: identity, digest: TransferDigest.hex(hash.finalize()), fileCount: walk.files.count, byteCount: walk.byteCount, warnings: warnings)
    }

    private struct Walk {
        let root: URL
        let reporter: TaskReporter
        var lines: [String] = [], files: [String] = []
        var byteCount: Int64 = 0, danglingLinks = 0
        let throttle = ProgressThrottle()

        mutating func directory(_ relative: String, depth: Int, maximumDepth: Int) throws {
            guard depth <= maximumDepth else { throw ApelinError(.badRequest, "\(relative) is nested too deep") }
            let url = relative.isEmpty ? root : root.appendingPathComponent(relative, isDirectory: true)
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                try reporter.checkCancelled()
                let path = relative.isEmpty ? name : relative + "/" + name
                let full = root.appendingPathComponent(path)
                var metadata = stat()
                guard lstat(full.path, &metadata) == 0 else { throw ArchiveExtractor.posix("read \(path)") }
                switch metadata.st_mode & S_IFMT {
                case S_IFDIR:
                    lines.append("d \(path)")
                    try directory(path, depth: depth + 1, maximumDepth: maximumDepth)
                case S_IFLNK:
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: full.path)
                    if let resolved = CanonicalPath.resolve(full.path) {
                        guard CanonicalPath.isCanonical(resolved, inside: root.path) else { throw ApelinError(.denied, "\(path) links outside the SDK (\(target))") }
                    } else {
                        // Dangling: refuse absolute targets or lexical escapes.
                        let lexical = full.deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL.path
                        guard !target.hasPrefix("/"), CanonicalPath.isCanonical(lexical, inside: root.path) else {
                            throw ApelinError(.denied, "\(path) links outside the SDK (\(target))")
                        }
                        danglingLinks += 1
                    }
                    lines.append("l \(path) \(target)")
                case S_IFREG:
                    files.append(path); byteCount += Int64(metadata.st_size)
                default:
                    throw ApelinError(.badRequest, "\(path) is a device, FIFO or socket")
                }
            }
        }

        /// Checks Mach-O policy and hashes each regular file in parallel, reporting the first failure in walk order.
        mutating func checkFiles() throws {
            let files = files, root = root, reporter = reporter, throttle = throttle
            let state = Locked<(slots: [Result<String, Error>?], failure: Int?)>((Array(repeating: nil, count: files.count), nil))
            let done = Locked(0)
            let workers = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                var index = worker
                while index < files.count {
                    if state.withLock({ $0.failure.map { $0 < index } == true }) {
                        return
                    }
                    let path = files[index], full = root.appendingPathComponent(path)
                    let result = Result {
                        try reporter.checkCancelled()
                        try MachOPolicy.check(full, relative: path)
                        return try "f \(path) \(TransferDigest.file(full) { _ in try reporter.checkCancelled() }.sha256)"
                    }
                    state.withLock {
                        $0.slots[index] = result
                        if case .failure = result, $0.failure.map({ index < $0 }) ?? true {
                            $0.failure = index
                        }
                    }
                    let count = done.withLock { $0 += 1; return $0 }
                    if throttle.shouldEmit() {
                        reporter.progress("inspecting", completed: Int64(count), detail: path)
                    }
                    index += workers
                }
            }
            let slots = state.withLock { $0.slots }
            for index in files.indices {
                guard let slot = slots[index] else { throw ApelinError(.internal, "file \(index) was not inspected") }
                try lines.append(slot.get())
            }
        }
    }

    private func requireInside(_ url: URL, root: URL) throws {
        guard let resolvedRoot = CanonicalPath.resolve(root.path) else { throw ApelinError(.notFound, "the SDK folder no longer exists") }
        guard let resolved = CanonicalPath.resolve(url.path) else { return }
        guard CanonicalPath.isCanonical(resolved, inside: resolvedRoot) else { throw ApelinError(.denied, "\(url.lastPathComponent) leads outside the SDK") }
    }

    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._-".unicodeScalars.contains($0) }
    }
}

/// Mach-O header policy for SDK link inputs (`MH_DYLIB`, `MH_DYLIB_STUB`, `MH_OBJECT` only).
enum MachOPolicy {
    static let maximumSliceBytes: Int64 = 1 << 30
    static let maximumArchiveMembers = 100_000
    private static let arMagic = Array("!<arch>\n".utf8)

    static func check(_ url: URL, relative: String) throws {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { throw ArchiveExtractor.posix("open \(relative)") }
        defer { try? handle.close() }
        let head = [UInt8](handle.readData(ofLength: 8))
        guard head.count >= 4 else { return }
        if head.starts(with: arMagic) {
            try checkArchive(handle, offset: 0, size: Int64(handle.seekToEndOfFile()), relative: relative)
        } else if isMachOMagic(head) {
            try checkMachO(relative: relative, damaged: "\(relative) is a damaged Mach-O file") { try MachOImage(contentsOfFile: url.path) }
        } else if head.prefix(4) == [0xCA, 0xFE, 0xBA, 0xBE] || head.prefix(4) == [0xCA, 0xFE, 0xBA, 0xBF] {
            try checkFat(handle: handle, sixtyFour: head[3] == 0xBF, relative: relative)
        }
    }

    static func isMachOMagic(_ bytes: [UInt8]) -> Bool {
        switch Array(bytes.prefix(4)) {
        case [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE]: true
        default: false
        }
    }

    private static func checkMachO(relative: String, damaged: String, _ load: () throws -> MachOImage) throws {
        let image: MachOImage
        do { image = try load() } catch { throw ApelinError(.denied, "\(damaged) (\(error))") }
        for slice in image.slices {
            switch slice.fileType {
            case .dynamicLibrary?, .dynamicLibraryStub?, .object?: continue
            case .executable?: throw ApelinError(.denied, "\(relative) is an executable (MH_EXECUTE, \(slice.architecture)); an SDK holds link inputs only")
            case .bundle?: throw ApelinError(.denied, "\(relative) is a loadable bundle (MH_BUNDLE, \(slice.architecture)); an SDK holds link inputs only")
            case let other?: throw ApelinError(.denied, "\(relative) is a Mach-O type an SDK does not carry (\(other), \(slice.architecture))")
            case nil: throw ApelinError(.denied, "\(relative) is a Mach-O file of an unknown type (\(slice.architecture))")
            }
        }
    }

    /// Checks fat binary slices (`0xCAFEBABE` with >64 "architectures" is a Java class file, ignored).
    private static func checkFat(handle: FileHandle, sixtyFour: Bool, relative: String) throws {
        handle.seek(toFileOffset: 4)
        let countBytes = [UInt8](handle.readData(ofLength: 4))
        guard countBytes.count == 4 else { return }
        let count = countBytes.reduce(0) { $0 << 8 | Int($1) }
        guard count > 0, count <= 64 else { return }
        let entrySize = sixtyFour ? 32 : 20
        let table = [UInt8](handle.readData(ofLength: count * entrySize))
        guard table.count == count * entrySize else { throw ApelinError(.denied, "\(relative) is a damaged fat file") }
        let fileSize = Int64(handle.seekToEndOfFile())
        func big(_ at: Int, _ width: Int) -> Int64 {
            table[at ..< at + width].reduce(0) { $0 << 8 | Int64($1) }
        }
        for index in 0 ..< count {
            let base = index * entrySize
            let offset = sixtyFour ? big(base + 8, 8) : big(base + 8, 4)
            let size = sixtyFour ? big(base + 16, 8) : big(base + 12, 4)
            guard offset > 0, size > 0, offset + size <= fileSize, size <= maximumSliceBytes else {
                throw ApelinError(.denied, "\(relative) is a damaged fat file")
            }
            handle.seek(toFileOffset: UInt64(offset))
            let magic = [UInt8](handle.readData(ofLength: 8))
            if magic.starts(with: arMagic) {
                try checkArchive(handle, offset: offset, size: size, relative: relative)
            } else if isMachOMagic(magic) {
                handle.seek(toFileOffset: UInt64(offset))
                try checkMachO(relative: relative, damaged: "\(relative) has a slice that is not Mach-O or is damaged") {
                    try MachOImage(data: handle.readData(ofLength: Int(size)))
                }
            } // Non-CPU slices such as fat `.metallib` (`MTLB`) cannot execute.
        }
    }

    /// Checks every Mach-O member of a BSD/SysV `ar` static archive is `MH_OBJECT`.
    private static func checkArchive(_ handle: FileHandle, offset start: Int64, size: Int64, relative: String) throws {
        var cursor = start + 8, members = 0
        let end = start + size
        while cursor + 60 <= end {
            handle.seek(toFileOffset: UInt64(cursor))
            let header = handle.readData(ofLength: 60)
            guard header.count == 60, header[header.startIndex + 58] == 0x60, header[header.startIndex + 59] == 0x0A else {
                throw ApelinError(.denied, "\(relative) is a damaged static archive")
            }
            let name = String(decoding: header.prefix(16), as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let sizeText = String(decoding: header[header.startIndex + 48 ..< header.startIndex + 58], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard let memberSize = Int64(sizeText), memberSize >= 0, cursor + 60 + memberSize <= end else {
                throw ApelinError(.denied, "\(relative) is a damaged static archive")
            }
            members += 1
            guard members <= maximumArchiveMembers else { throw ApelinError(.denied, "\(relative) has too many members") }
            var dataStart = cursor + 60, dataSize = memberSize, memberName = name
            if name.hasPrefix("#1/"), let nameLength = Int64(name.dropFirst(3)), nameLength <= memberSize {
                handle.seek(toFileOffset: UInt64(dataStart))
                memberName = String(decoding: handle.readData(ofLength: Int(nameLength)), as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                dataStart += nameLength; dataSize -= nameLength
            }
            if !memberName.hasPrefix("__.SYMDEF"), memberName != "/", memberName != "//", dataSize >= 4 {
                handle.seek(toFileOffset: UInt64(dataStart))
                if isMachOMagic([UInt8](handle.readData(ofLength: 4))) {
                    guard dataSize <= maximumSliceBytes else { throw ApelinError(.denied, "\(relative) has a member too large to check") }
                    handle.seek(toFileOffset: UInt64(dataStart))
                    let image: MachOImage
                    do { image = try MachOImage(data: handle.readData(ofLength: Int(dataSize))) }
                    catch { throw ApelinError(.denied, "\(relative)(\(memberName)) is a damaged Mach-O member (\(error))") }
                    for slice in image.slices where slice.fileType != .object {
                        let detail = slice.fileType == .executable ? "an executable (MH_EXECUTE)" : "not an object file"
                        throw ApelinError(.denied, "\(relative)(\(memberName)) is \(detail) inside a static archive")
                    }
                }
            }
            cursor += 60 + memberSize + (memberSize % 2)
        }
    }
}
