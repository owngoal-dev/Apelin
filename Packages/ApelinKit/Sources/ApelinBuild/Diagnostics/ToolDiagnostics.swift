import ApelinProtocol
import Foundation

/// Structured diagnostics out of clang, swiftc and linker output; paths under `projectRoot` come back relative.
enum ToolDiagnostics {
    private static let located = try! NSRegularExpression(pattern: #"^(.+?):(\d+):(?:(\d+):)? (fatal error|error|warning|note|remark): (.*)$"#)
    private static let unlocated = try! NSRegularExpression(pattern: #"^(ld|clang|swiftc|swift-frontend|lipo|strip|dsymutil|error|warning)(?:\([^)]*\))?: (?:(fatal error|error|warning|note)\s*: )?(.*)$"#)

    static func parse(_ output: String, tool: String, projectRoot: String) -> [ProjectDiagnostic] {
        output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { parseLine(String($0), tool: tool, projectRoot: projectRoot) }
    }

    static func parseLine(_ line: String, tool: String, projectRoot: String) -> ProjectDiagnostic? {
        let range = NSRange(line.startIndex..., in: line)
        let group: (NSTextCheckingResult, Int) -> String? = { Range($0.range(at: $1), in: line).map { String(line[$0]) } }
        if let match = located.firstMatch(in: line, range: range) {
            let sev = severity(group(match, 4) ?? "")
            return ProjectDiagnostic(code: "\(tool).\(sev.rawValue)", severity: sev, message: group(match, 5) ?? line, file: relative(group(match, 1) ?? "", to: projectRoot), line: group(match, 2).flatMap(Int.init), column: group(match, 3).flatMap(Int.init))
        }
        if let match = unlocated.firstMatch(in: line, range: range) {
            let source = group(match, 1) ?? tool
            var kind = group(match, 2)
            var message = group(match, 3) ?? line
            if kind == nil, let candidate = ["error", "warning", "note"].first(where: { message.hasPrefix($0 + ": ") }) {
                kind = candidate
                message = String(message.dropFirst(candidate.count + 2))
            }
            if source == "error" || source == "warning" {
                kind = source
            }
            // `ld: library 'x' not found`: a tool that names no severity is telling why it stopped.
            let sev = severity(kind ?? "error")
            return ProjectDiagnostic(code: "\(tool).\(sev.rawValue)", severity: sev, message: message)
        }
        guard line.hasPrefix("Undefined symbols for architecture") else { return nil }
        return ProjectDiagnostic(code: "\(tool).error", severity: .error, message: line)
    }

    private static func severity(_ text: String) -> DiagnosticSeverity {
        switch text {
        case "error", "fatal error": .error
        case "warning": .warning
        default: .note
        }
    }

    private static func relative(_ path: String, to root: String) -> String {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return path.hasPrefix("./") ? String(path.dropFirst(2)) : path
    }
}
