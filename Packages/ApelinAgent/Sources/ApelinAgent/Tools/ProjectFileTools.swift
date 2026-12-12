import struct ApelinProtocol.ArchiveExtractResult
import Foundation
import KWWKAI

/// File tools running as mobile against a `ScopedRoot` (project root or read-only root).
struct ProjectFileTools: Sendable {
    let root: ScopedRoot
    /// Displayed prefix for read-only roots outside the project; nil for project-relative paths.
    var shownRoot: String?

    static let maxReadBytes = 512 * 1024
    static let maxImageFileBytes = AgentSession.maximumAttachmentBytes
    static let maxGrepFileBytes = 2 * 1024 * 1024
    static let maxWalkEntries = 20000
    static let maxExtractedNames = 200
    static let unreadableHint = "file_read shows a PNG, JPEG, GIF, HEIC, WebP, TIFF or BMP image as a picture; for a video, extract frames as image files first (ffmpeg through shell_run, where it is installed) and read those; for an archive, unpack it with file_extract"

    // MARK: - Writes

    func writeFile(_ arguments: JSONValue) throws -> String {
        let path = try arguments.requireString("path"), content = try arguments.requireString("content")
        let target = try root.resolveForWrite(path)
        let original = target.exists ? (try? readText(target.finalPath)) ?? "" : ""
        try target.commit(Data(content.utf8), exclusive: false)
        return "\(target.exists ? "Replaced" : "Created") \(root.relative(target.finalPath)) (\(content.utf8.count) bytes, \(LineDiff.counts(old: original, new: content)))"
    }

    func createFile(_ arguments: JSONValue) throws -> String {
        let path = try arguments.requireString("path"), content = try arguments.requireString("content")
        let target = try root.resolveForWrite(path)
        guard !target.exists else { throw PathPolicyError.alreadyExists(path) }
        try target.commit(Data(content.utf8), exclusive: true)
        return "Created \(root.relative(target.finalPath)) (\(content.utf8.count) bytes, \(LineDiff.counts(old: "", new: content)))"
    }

    func patchFile(_ arguments: JSONValue) throws -> String {
        let path = try arguments.requireString("path")
        let oldText = try arguments.requireString("old_text"), newText = try arguments.requireString("new_text")
        let replaceAll = arguments.argBool("replace_all") ?? false
        guard !oldText.isEmpty else { throw ToolArgumentError("old_text is empty") }
        let target = try root.resolveForWrite(path)
        guard target.exists else { throw PathPolicyError.notFound(path) }
        let original = try readText(target.finalPath)
        let occurrences = original.components(separatedBy: oldText).count - 1
        guard occurrences > 0 else { throw ToolArgumentError("old_text does not occur in \(path)") }
        guard occurrences == 1 || replaceAll else {
            throw ToolArgumentError("old_text occurs \(occurrences) times in \(path); give more context or set replace_all")
        }
        let updated = replaceAll ? original.replacingOccurrences(of: oldText, with: newText) : original.replacingCharacters(in: original.range(of: oldText)!, with: newText)
        try target.commit(Data(updated.utf8), exclusive: false)
        let relative = root.relative(target.finalPath)
        let count = replaceAll ? occurrences : 1
        return "Patched \(relative) (\(count) replacement\(count > 1 ? "s" : ""), \(LineDiff.counts(old: original, new: updated)))\n\(LineDiff.unified(old: original, new: updated, path: relative))"
    }

    // MARK: - Archives

    /// The archive and the new folder a `file_extract` call names, as project-relative paths.
    func archiveToExtract(_ arguments: JSONValue) throws -> (path: String, destination: String) {
        let archive = try root.resolveExisting(arguments.requireString("path"))
        let requested = try arguments.requireString("destination")
        let target: WriteTarget
        do { target = try root.resolveForWrite(requested) }
        catch PathPolicyError.notAFile { throw PathPolicyError.alreadyExists(requested) }
        guard !target.exists else { throw PathPolicyError.alreadyExists(requested) }
        return (root.relative(archive), root.relative(target.finalPath))
    }

    func extracted(_ result: ArchiveExtractResult, path: String, destination: String) throws -> String {
        var summary = "Unpacked \(path) into \(destination) (\(result.extracted) entries)."
        if result.skipped > 0 {
            summary += " Left out \(result.skipped) entries of a git directory."
        }
        let names = try list(["path": .string(destination), "depth": 3]).components(separatedBy: "\n")
        let more = names.count > Self.maxExtractedNames ? ["… \(names.count - Self.maxExtractedNames) more lines; list the folder with file_list"] : []
        return ([summary] + names.prefix(Self.maxExtractedNames) + more).joined(separator: "\n")
    }

    // MARK: - Reads

    func readFile(_ arguments: JSONValue) throws -> String {
        let path = try arguments.requireString("path")
        let real = try root.resolveExisting(path)
        let text: String
        do { text = try readText(real) } catch let refusal as ToolArgumentError {
            throw ToolArgumentError("\(refusal.message); \(Self.unreadableHint)")
        }
        let lines = text.components(separatedBy: "\n")
        let offset = max(1, arguments.argInt("offset") ?? 1), limit = max(1, arguments.argInt("limit") ?? 2000)
        guard offset <= max(lines.count, 1) else { return "(\(path) has \(lines.count) lines)" }
        let end = min(lines.count, offset - 1 + limit)
        var output = lines[(offset - 1) ..< end].enumerated().map { "\(offset + $0.offset)\t\($0.element)\n" }.joined()
        if end < lines.count {
            output += "… \(lines.count - end) more lines; continue with offset \(offset + limit)\n"
        }
        return output
    }

    func readImage(_ arguments: JSONValue) throws -> FileImage? {
        let real = try root.resolveExisting(arguments.requireString("path"))
        let file = try openRegularFile(real)
        defer { close(file.descriptor) }
        let handle = FileHandle(fileDescriptor: file.descriptor, closeOnDealloc: false)
        let head = try handle.read(upToCount: FileImage.sniffedBytes) ?? Data()
        guard let format = FileImage.format(of: head) else { return nil }
        let name = shown(real)
        guard file.size <= Self.maxImageFileBytes else {
            throw ToolArgumentError("\(name) is a \(format) image of \(file.size) bytes, over the \(Self.maxImageFileBytes)-byte limit")
        }
        let data = head + handle.readDataToEndOfFile()
        if let image = try FileImage.read(data, frame: arguments.argInt("frame"), name: name) {
            return image
        }
        // Text starting with image magic bytes falls back to readFile; binary fails as corrupt image.
        guard !data.prefix(8192).contains(0) else {
            throw ToolArgumentError("\(name) begins as a \(format) image does, but it could not be decoded")
        }
        return nil
    }

    func list(_ arguments: JSONValue) throws -> String {
        let path = arguments.argString("path") ?? ".", depth = min(4, max(1, arguments.argInt("depth") ?? 1))
        let real = try root.resolveExisting(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PathPolicyError.notADirectory(path)
        }
        var lines: [String] = []
        walk(real, depth: depth, prefix: "") { entry, isDir, indent in
            lines.append("\(indent)\(entry)\(isDir ? "/" : "")")
            return lines.count < 2000
        }
        return lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
    }

    func find(_ arguments: JSONValue) throws -> String {
        let pattern = try arguments.requireString("pattern"), path = arguments.argString("path") ?? "."
        let maxResults = min(2000, max(1, arguments.argInt("max_results") ?? 200))
        let real = try root.resolveExisting(path)
        var results: [String] = []
        enumerateFiles(under: real) { file in
            if fnmatch(pattern, (file as NSString).lastPathComponent, 0) == 0 {
                results.append(shown(file))
            }
            return results.count < maxResults
        }
        return results.isEmpty ? "(no matches)" : results.joined(separator: "\n")
    }

    func grep(_ arguments: JSONValue) throws -> String {
        let pattern = try arguments.requireString("pattern"), path = arguments.argString("path") ?? "."
        let glob = arguments.argString("glob"), maxResults = min(1000, max(1, arguments.argInt("max_results") ?? 100))
        let options: NSRegularExpression.Options = (arguments.argBool("ignore_case") ?? false) ? [.caseInsensitive] : []
        let expression: NSRegularExpression
        do { expression = try NSRegularExpression(pattern: pattern, options: options) } catch {
            throw ToolArgumentError("invalid regular expression: \(pattern)")
        }
        let real = try root.resolveExisting(path)
        var results: [String] = []

        func search(_ file: String) {
            if let glob, fnmatch(glob, (file as NSString).lastPathComponent, 0) != 0 {
                return
            }
            guard let text = try? readText(file, limit: Self.maxGrepFileBytes) else { return }
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                guard expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
                let excerpt = line.count > 300 ? String(line.prefix(300)) + "…" : line
                results.append("\(shown(file)):\(index + 1): \(excerpt)")
                if results.count >= maxResults {
                    return
                }
            }
        }

        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: real, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            enumerateFiles(under: real) { file in search(file); return results.count < maxResults }
        } else {
            search(real)
        }
        return results.isEmpty ? "(no matches)" : results.joined(separator: "\n")
    }

    // MARK: - Helpers

    func readText(_ canonical: String, limit: Int = maxReadBytes) throws -> String {
        let data = try readData(canonical, limit: limit)
        guard !data.prefix(8192).contains(0) else { throw ToolArgumentError("\(shown(canonical)) is a binary file") }
        return String(decoding: data, as: UTF8.self)
    }

    func readData(_ canonical: String, limit: Int) throws -> Data {
        let file = try openRegularFile(canonical)
        defer { close(file.descriptor) }
        guard file.size <= limit else { throw ToolArgumentError("\(shown(canonical)) is \(file.size) bytes, over the \(limit)-byte limit") }
        // Read limit + 1 to catch files growing since fstat.
        let data = FileHandle(fileDescriptor: file.descriptor, closeOnDealloc: false).readData(ofLength: limit + 1)
        guard data.count <= limit else { throw ToolArgumentError("\(shown(canonical)) grew past the \(limit)-byte limit while it was read") }
        return data
    }

    private func openRegularFile(_ canonical: String) throws -> (descriptor: Int32, size: Int) {
        guard root.contains(canonical) else { throw PathPolicyError.outsideRoot(canonical) }
        let fd = open(canonical, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PathPolicyError.io("could not open \(shown(canonical)): \(String(cString: strerror(errno)))") }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw PathPolicyError.notAFile(shown(canonical))
        }
        return (fd, Int(info.st_size))
    }

    private func shown(_ canonical: String) -> String {
        let relative = root.relative(canonical)
        guard let shownRoot else { return relative }
        return relative == "." ? shownRoot : (shownRoot as NSString).appendingPathComponent(relative)
    }

    /// Walks regular files under `directory` without following symlinks, skipping `.git`, `.build`, `.apelin`.
    private func enumerateFiles(under directory: String, _ body: (String) -> Bool) {
        var visited = 0, stack = [directory]
        while let current = stack.popLast() {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: current) else { continue }
            for entry in entries.sorted() {
                visited += 1
                guard visited <= Self.maxWalkEntries else { return }
                if entry == ".git" || entry == ".build" || entry == ".apelin" {
                    continue
                }
                let full = (current as NSString).appendingPathComponent(entry)
                var info = stat()
                guard lstat(full, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: stack.append(full)
                case S_IFREG: if !body(full) {
                        return
                    }
                default: continue
                }
            }
        }
    }

    private func walk(_ directory: String, depth: Int, prefix: String, _ body: (String, Bool, String) -> Bool) {
        guard depth > 0, let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for entry in entries.sorted() {
            let full = (directory as NSString).appendingPathComponent(entry)
            var info = stat()
            guard lstat(full, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT, isDirectory = kind == S_IFDIR
            if !body(kind == S_IFLNK ? "\(entry) -> (link)" : entry, isDirectory, prefix) {
                return
            }
            if isDirectory {
                walk(full, depth: depth - 1, prefix: prefix + "  ", body)
            }
        }
    }
}

enum LineDiff {
    static func counts(old: String, new: String) -> String {
        let a = lines(old), b = lines(new)
        let (prefix, suffix) = span(a, b)
        return "+\(b.count - prefix - suffix) -\(a.count - prefix - suffix)"
    }

    private static func span<T: Equatable>(_ a: [T], _ b: [T]) -> (prefix: Int, suffix: Int) {
        var prefix = 0, suffix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] {
            prefix += 1
        }
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        return (prefix, suffix)
    }

    private static func lines(_ text: String) -> [Substring] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    static func unified(old: String, new: String, path: String) -> String {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        let (prefix, suffix) = span(a, b)
        let context = 3, start = max(0, prefix - context)
        let aEnd = a.count - suffix, bEnd = b.count - suffix, aContextEnd = min(a.count, aEnd + context)
        let lines = [
            "--- a/\(path)",
            "+++ b/\(path)",
            "@@ -\(start + 1),\(aContextEnd - start) +\(start + 1),\(min(b.count, bEnd + context) - start) @@",
        ] + a[start ..< prefix].map { " \($0)" } + a[prefix ..< aEnd].map { "-\($0)" } + b[prefix ..< bEnd].map { "+\($0)" } + a[aEnd ..< aContextEnd].map { " \($0)" }
        return lines.count > 400 ? lines.prefix(400).joined(separator: "\n") + "\n… diff truncated" : lines.joined(separator: "\n")
    }
}
