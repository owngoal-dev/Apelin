import enum ApelinCore.CanonicalPath
import ApelinProtocol
import Foundation
import KWWKAI

/// Classifies `shell_run` into `.argv` only for a single unexpanded command; any shell
/// metacharacter, quote expansion, or leading `NAME=value` stays `.shell` so no preset matches.
enum CommandClassifier {
    private static let metacharacters: Set<Character> = [";", "&", "|", "<", ">", "(", ")", "$", "`", "*", "?", "[", "]", "{", "}", "~", "#", "!", "\\", "\n", "\r"]

    static func classify(_ arguments: JSONValue) throws -> RunCodeInvocation {
        // Reject ambiguous multi-form arguments so callers never run an unintended form.
        if case let .object(fields) = arguments, ["argv", "command", "script"].count(where: { fields[$0] != nil }) > 1 {
            throw ToolArgumentError("Pass one of argv, command or script, not several.")
        }
        if let argv = arguments.argStrings("argv") {
            guard let first = argv.first, !first.isEmpty else { throw ToolArgumentError("argv is empty") }
            return .argv(argv)
        }
        if let script = arguments.argString("script") {
            return .script(interpreter: arguments.argString("interpreter") ?? "sh", source: script)
        }
        if let command = arguments.argString("command") {
            return plainWords(command).flatMap { $0.isEmpty ? nil : RunCodeInvocation.argv($0) } ?? .shell(command)
        }
        throw ToolArgumentError("shell_run needs argv, command or script")
    }

    static func plainWords(_ text: String) -> [String]? {
        var words: [String] = [], current = "", inWord = false, index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            switch character {
            case " ", "\t":
                guard inWord else { break }
                words.append(current)
                current = ""
                inWord = false
            case "'", "\"":
                let after = text.index(after: index)
                guard let close = text[after...].firstIndex(of: character) else { return nil }
                let inner = text[after ..< close]
                guard character == "'" || !inner.contains(where: { $0 == "$" || $0 == "`" || $0 == "\\" || $0 == "!" }) else { return nil }
                current += inner
                inWord = true
                index = close
            case _ where metacharacters.contains(character): return nil
            default:
                current.append(character)
                inWord = true
            }
            index = text.index(after: index)
        }
        if inWord {
            words.append(current)
        }
        // `NAME=value cmd` mutates the child environment.
        if let first = words.first, let equals = first.firstIndex(of: "="), equals != first.startIndex, first[..<equals].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
            return nil
        }
        return words
    }
}

struct CommandPreset: Sendable, Hashable, Codable {
    var name, executable: String
    var argumentPrefix: [String] = []
    var allowsFurtherArguments = true
    var pathArgumentsStayInProject = true

    func matches(_ argv: [String], root: ScopedRoot, workingDirectory: String = ".") -> Bool {
        guard let executable = argv.first, executable == self.executable, !executable.contains("/") else { return false }
        let rest = Array(argv.dropFirst())
        guard rest.count >= argumentPrefix.count, Array(rest.prefix(argumentPrefix.count)) == argumentPrefix else { return false }
        let further = Array(rest.dropFirst(argumentPrefix.count))
        guard allowsFurtherArguments || further.isEmpty, !further.contains(where: { $0.contains("\0") }) else { return false }
        let directory = workingDirectory.isEmpty ? "." : workingDirectory
        // Apply the session host's own option/path rule so presets never run options the host would refuse.
        guard root.mayReach(directory), let paths = RunCodePresetRule.pathArguments(further, executable: executable, subcommand: executable == "git" ? argumentPrefix.first : nil) else { return false }
        return !pathArgumentsStayInProject || paths.allSatisfy { root.mayReach($0.hasPrefix("/") ? $0 : (directory as NSString).appendingPathComponent($0)) }
    }
}

extension ScopedRoot {
    /// True when the longest existing ancestor canonicalises inside the root and the remainder has no `..`.
    func mayReach(_ argument: String) -> Bool {
        guard !argument.hasPrefix("~") else { return false }
        let joined = argument.hasPrefix("/") ? argument : (path as NSString).appendingPathComponent(argument)
        let parts = Self.split(joined)
        for count in stride(from: parts.count, through: 0, by: -1) {
            let prefix = "/" + parts.prefix(count).joined(separator: "/")
            guard let real = CanonicalPath.resolve(prefix) else {
                var info = stat()
                guard lstat(prefix, &info) != 0 else { return false } // Reject dangling symlinks.
                continue
            }
            return !parts.dropFirst(count).contains("..") && contains(real)
        }
        return false
    }
}
