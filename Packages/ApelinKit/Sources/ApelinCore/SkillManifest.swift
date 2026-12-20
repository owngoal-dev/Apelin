import Darwin
import Foundation

/// Parses and validates `SKILL.md` frontmatter matching kwwk's loader (standalone for harness compilation).
public struct SkillManifest: Sendable, Equatable {
    public static let maximumNameLength = 64
    public static let maximumDescriptionLength = 1024
    public static let defaultHeaderBytes = 8192

    public enum NameProblem: Sendable, Equatable {
        case length, characters, hyphens
    }

    public let fields: [String: String]
    public let body: String

    public init(_ text: String) {
        (fields, body) = Self.parse(text)
    }

    public func name(inFolderNamed folder: String) -> String {
        fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? folder
    }

    public var description: String? {
        guard let value = fields["description"], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    public var describesInBlock: Bool {
        guard let value = description, let first = value.first, first == ">" || first == "|" else { return false }
        return value.dropFirst().allSatisfy { "+-0123456789".contains($0) }
    }

    public var disablesModelInvocation: Bool {
        fields["disable-model-invocation"]?.lowercased() == "true"
    }

    public static func nameProblem(_ name: String) -> NameProblem? {
        if name.isEmpty || name.count > maximumNameLength {
            return .length
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        if name.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            return .characters
        }
        if name.hasPrefix("-") || name.hasSuffix("-") || name.contains("--") {
            return .hyphens
        }
        return nil
    }

    static func parse(_ content: String) -> (fields: [String: String], body: String) {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard normalized.hasPrefix("---"),
              let end = normalized.range(of: "\n---", range: normalized.index(normalized.startIndex, offsetBy: 3) ..< normalized.endIndex)
        else { return ([:], normalized) }
        let start = normalized.index(normalized.startIndex, offsetBy: 4)
        guard start <= end.lowerBound else { return ([:], normalized) }
        let bodyStart = normalized[end.upperBound...].firstIndex(of: "\n").map { normalized.index(after: $0) } ?? normalized.endIndex
        let body = String(normalized[bodyStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        var fields: [String: String] = [:]
        for raw in normalized[start ..< end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw), trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            fields[key] = unquote(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
        return (fields, body)
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2,
              (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'"))
        else { return value }
        return String(value.dropFirst().dropLast())
    }
}

public extension SkillManifest {
    /// Reads only the leading prefix of a `SKILL.md` file so metadata scans avoid loading full bodies.
    static func readHeader(at url: URL, maxBytes: Int = defaultHeaderBytes) -> String? {
        readHeaderChunk(at: url, maxBytes: maxBytes)?.text
    }

    /// Reads at most `maxBytes` from `url` and reports whether the read reached EOF.
    static func readHeaderChunk(at url: URL, maxBytes: Int = defaultHeaderBytes) -> (text: String, reachedEOF: Bool)? {
        guard maxBytes > 0, maxBytes < Int.max else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        if info.st_size == 0 {
            return ("", true)
        }
        let want = maxBytes + 1
        var buffer = [UInt8](repeating: 0, count: want)
        let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return -1 }
            var total = 0
            while total < want {
                let n = Darwin.read(fd, base.advanced(by: total), want - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return -1
                }
            }
            return total
        }
        guard bytesRead >= 0 else { return nil }
        let reachedEOF = bytesRead <= maxBytes
        let byteCount = min(bytesRead, maxBytes)
        let validCount = reachedEOF ? byteCount : utf8CompletePrefixCount(buffer, count: byteCount)
        guard let text = String(bytes: buffer[..<validCount], encoding: .utf8) else { return nil }
        return (text, reachedEOF)
    }

    private static func utf8CompletePrefixCount(_ bytes: [UInt8], count: Int) -> Int {
        guard count > 0 else { return 0 }
        var idx = count - 1
        let floor = max(0, count - 4)
        while idx > floor, (bytes[idx] & 0xC0) == 0x80 {
            idx -= 1
        }
        let lead = bytes[idx]
        if (lead & 0x80) == 0 {
            return count
        }
        let expected: Int
        if (lead & 0xE0) == 0xC0 {
            expected = 2
        } else if (lead & 0xF0) == 0xE0 {
            expected = 3
        } else if (lead & 0xF8) == 0xF0 {
            expected = 4
        } else {
            return count
        }
        return (count - idx) < expected ? idx : count
    }

    /// Empty frontmatter (`---\n---`) traps kwwk's loader; reject before saving.
    static func stopsKwwkLoader(_ text: String) -> Bool {
        let unmarked = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        return unmarked.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").hasPrefix("---\n---")
    }

    static func stopsKwwkLoader(fileAt url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        try? handle.close()
        guard stopsKwwkLoader(String(decoding: head, as: UTF8.self)),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return false }
        return stopsKwwkLoader(text)
    }

    static let deepestWalk = 32

    static func filesStoppingKwwk(in root: URL) -> [String] {
        let manager = FileManager.default
        var found: [String] = []
        func check(_ path: String, _ relative: String) {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  stopsKwwkLoader(fileAt: URL(fileURLWithPath: path)) else { return }
            found.append(relative)
        }
        func walk(_ path: String, _ relative: String, depth: Int) {
            guard depth <= deepestWalk, let entries = try? manager.contentsOfDirectory(atPath: path) else { return }
            if entries.contains("SKILL.md") {
                check(path + "/SKILL.md", relative + "SKILL.md"); return
            }
            for entry in entries.sorted() where !entry.hasPrefix(".") && entry != "node_modules" {
                let full = path + "/" + entry
                var isDirectory: ObjCBool = false
                guard manager.fileExists(atPath: full, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    walk(full, relative + entry + "/", depth: depth + 1)
                } else if depth == 0, entry.hasSuffix(".md") {
                    check(full, relative + entry)
                }
            }
        }
        walk(root.path, "", depth: 0)
        return found
    }
}
