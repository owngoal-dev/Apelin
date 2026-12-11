import Darwin
import Foundation

/// Bounded breadth-first project listing for the first message; never follows symlinks and skips
/// `.git`, `.DS_Store`, top-level `Builds`, Apelin temp files, and `.gitignore` matches (showing `Attachments/` unopened).
struct ProjectTree {
    static let maximumEntries = 200
    static let maximumDepth = 6
    static let maximumNamesPerFolder = 2000
    static let maximumExamined = 20000

    let lines: [String]
    let truncated: Bool

    private final class Node {
        enum Kind { case file, folder, link }
        let name: String
        let kind: Kind
        var children: [Node] = []
        @objc dynamic var opened = false
        @objc dynamic var complete = true
        init(name: String, kind: Kind) {
            self.name = name; self.kind = kind
        }
    }

    init(root: String) {
        let top = Node(name: "", kind: .folder)
        var queue: [(node: Node, relative: String, depth: Int, rules: [IgnoreRules])] = [(top, "", 0, [])]
        var (listed, examined, next, truncated) = (0, 0, 0, false)
        while next < queue.count, !truncated {
            let (node, relative, depth, inherited) = queue[next]
            next += 1
            let folder = relative.isEmpty ? root : root + "/" + relative
            let (names, complete) = Self.names(in: folder)
            node.opened = true
            node.complete = complete
            var rules = inherited
            if let local = IgnoreRules.read(folder: folder, relative: relative) {
                rules.append(local)
            }
            for name in names where !Self.skipped(name, atTop: depth == 0) {
                examined += 1
                guard examined <= Self.maximumExamined else { node.complete = false; truncated = true; break }
                let childRelative = relative.isEmpty ? name : relative + "/" + name
                var metadata = stat()
                guard lstat(folder + "/" + name, &metadata) == 0 else { continue }
                let kind: Node.Kind = switch metadata.st_mode & S_IFMT {
                case S_IFDIR: .folder
                case S_IFLNK: .link
                default: .file
                }
                if IgnoreRules.ignores(childRelative, isFolder: kind == .folder, rules) {
                    continue
                }
                guard listed < Self.maximumEntries else { node.complete = false; truncated = true; break }
                let child = Node(name: name, kind: kind)
                node.children.append(child)
                listed += 1
                if kind == .folder, depth + 1 < Self.maximumDepth, !(depth == 0 && name == "Attachments") {
                    queue.append((child, childRelative, depth + 1, rules))
                }
            }
        }
        var lines: [String] = []
        Self.render(top, depth: 0, into: &lines)
        self.lines = lines
        self.truncated = truncated
    }

    private static func render(_ node: Node, depth: Int, into lines: inout [String]) {
        let indent = String(repeating: "  ", count: depth)
        for child in node.children {
            let suffix = switch child.kind {
            case .folder: child.opened ? "/" : "/ …"
            case .link: "@"
            case .file: ""
            }
            lines.append(indent + printable(child.name) + suffix)
            if child.opened {
                render(child, depth: depth + 1, into: &lines)
            }
        }
        if node.opened, !node.complete {
            lines.append(indent + "…")
        }
    }

    private static func skipped(_ name: String, atTop: Bool) -> Bool {
        name == ".git" || name == ".DS_Store" || (atTop && name == "Builds")
            || name.hasPrefix(".apelin-metadata-") || (name.hasPrefix(".") && name.contains(".apelin-"))
    }

    private static func names(in folder: String) -> ([String], Bool) {
        // O_NOFOLLOW prevents following a folder swapped for a symlink after listing.
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return ([], true) }
        guard let directory = fdopendir(descriptor) else { close(descriptor); return ([], true) }
        defer { closedir(directory) }
        var names: [String] = []
        var complete = true
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name == "." || name == ".." {
                continue
            }
            guard names.count < maximumNamesPerFolder else { complete = false; break }
            names.append(name)
        }
        return (names.sorted(), complete)
    }

    /// Replaces control characters (including newlines) with `?` so a name stays on one line.
    static func printable(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { $0.properties.generalCategory == .control ? "?" : $0 }))
    }
}

/// Lightweight `.gitignore` matcher used only to keep `ProjectTree` concise (git remains authoritative).
struct IgnoreRules {
    struct Rule {
        var expression: NSRegularExpression
        var negated: Bool
        var foldersOnly: Bool
        var anchored: Bool
    }

    static let maximumFileBytes = 64 * 1024
    static let maximumRules = 512

    let base: String
    let rules: [Rule]

    static func read(folder: String, relative: String) -> IgnoreRules? {
        let descriptor = open(folder + "/.gitignore", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: maximumFileBytes)
        else { return nil }
        let rules = parse(String(decoding: data, as: UTF8.self))
        return rules.isEmpty ? nil : IgnoreRules(base: relative, rules: rules)
    }

    static func parse(_ text: String) -> [Rule] {
        var rules: [Rule] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = String(raw)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            while line.hasSuffix(" "), !line.hasSuffix("\\ ") {
                line.removeLast()
            }
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let negated = line.hasPrefix("!")
            if negated || line.hasPrefix("\\!") || line.hasPrefix("\\#") {
                line.removeFirst()
            }
            let foldersOnly = line.hasSuffix("/")
            if foldersOnly {
                line.removeLast()
            }
            let anchored = line.contains("/")
            if line.hasPrefix("/") {
                line.removeFirst()
            }
            guard !line.isEmpty, let expression = try? NSRegularExpression(pattern: regularExpression(line)) else { continue }
            rules.append(Rule(expression: expression, negated: negated, foldersOnly: foldersOnly, anchored: anchored))
            if rules.count == maximumRules {
                break
            }
        }
        return rules
    }

    static func ignores(_ path: String, isFolder: Bool, _ sets: [IgnoreRules]) -> Bool {
        var ignored = false
        let name = path.split(separator: "/").last.map(String.init) ?? path
        for set in sets {
            let inside = set.base.isEmpty ? path : String(path.dropFirst(set.base.count + 1))
            for rule in set.rules where !rule.foldersOnly || isFolder {
                let subject = rule.anchored ? inside : name
                if rule.expression.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil {
                    ignored = !rule.negated
                }
            }
        }
        return ignored
    }

    static func regularExpression(_ glob: String) -> String {
        let chars = Array(glob)
        var pattern = "^"
        var index = 0
        while index < chars.count {
            let char = chars[index]
            switch char {
            case "*":
                let double = index + 1 < chars.count && chars[index + 1] == "*"
                let atStart = index == 0 || chars[index - 1] == "/"
                if double, atStart, index + 2 < chars.count, chars[index + 2] == "/" {
                    pattern += "(?:.*/)?"
                    index += 3
                } else if double, atStart, index + 2 == chars.count {
                    pattern += ".*"
                    index += 2
                } else {
                    pattern += "[^/]*"
                    index += double ? 2 : 1
                }
            case "?": pattern += "[^/]"; index += 1
            case "[":
                if let close = chars[(index + 1)...].firstIndex(of: "]"), close > index + 1 {
                    var set = String(chars[(index + 1) ..< close])
                    if set.hasPrefix("!") {
                        set = "^" + set.dropFirst()
                    }
                    pattern += "[" + set.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[") + "]"
                    index = close + 1
                } else {
                    pattern += "\\["; index += 1
                }
            case "\\" where index + 1 < chars.count:
                pattern += NSRegularExpression.escapedPattern(for: String(chars[index + 1])); index += 2
            default:
                pattern += NSRegularExpression.escapedPattern(for: String(char)); index += 1
            }
        }
        return pattern + "$"
    }
}
