import ApelinCore
import Foundation

/// Word-level allowlist for Confirm-mode `shell_run` presets (`ls`, `cat`, `head`, `tail`, `wc`, `file`, `stat`, `plutil -p`, `git status|diff|log`).
public enum RunCodePresetRule {
    public static let fileTools: Set<String> = ["ls", "cat", "head", "tail", "wc", "file", "stat"]
    public static let gitSubcommands: Set<String> = ["status", "diff", "log"]
    public static let fileShortOptions: Set<Character> = ["b", "i", "L", "h", "k", "N", "0"]
    public static let fileLongOptions: Set<String> = [
        "--brief", "--mime", "--mime-type", "--mime-encoding", "--dereference", "--no-dereference",
        "--keep-going", "--no-pad", "--print0",
    ]

    public static func pathArguments(of argv: [String]) -> [String]? {
        guard let executable = argv.first, argv.allSatisfy({ !CanonicalPath.containsNUL($0) }) else { return nil }
        let arguments = Array(argv.dropFirst())
        if fileTools.contains(executable) {
            return pathArguments(arguments, executable: executable)
        }
        let rest = Array(arguments.dropFirst())
        if executable == "plutil" {
            return arguments.first == "-p" ? pathArguments(rest, executable: executable) : nil
        }
        guard executable == "git", let subcommand = arguments.first, gitSubcommands.contains(subcommand) else { return nil }
        return pathArguments(rest, executable: executable, subcommand: subcommand)
    }

    public static func pathArguments(_ arguments: [String], executable: String, subcommand: String? = nil) -> [String]? {
        var paths: [String] = []
        var options = true
        for argument in arguments {
            if options, argument == "--" {
                options = false; continue
            }
            if options, argument.hasPrefix("-"), argument != "-" {
                if refuses(executable, argument, subcommand: subcommand) {
                    return nil
                }
                if let equals = argument.firstIndex(of: "=") {
                    let value = String(argument[argument.index(after: equals)...])
                    if !value.isEmpty {
                        paths.append(value)
                    }
                }
                continue
            }
            if argument != "-" {
                paths.append(argument)
            }
        }
        return paths
    }

    public static func refuses(_ executable: String, _ argument: String, subcommand: String? = nil) -> Bool {
        let short = !argument.hasPrefix("--") && argument.hasPrefix("-")
        switch executable {
        case "git":
            let long = [
                "--ext-diff", "--textconv", "--no-index", "--output", "--exec-path", "--git-dir", "--work-tree",
                "--submodule", "--ignore-submodules", "--recurse-submodules", "--show-signature",
            ]
            if names(argument, oneOf: long) || formatVerifiesSignature(argument) {
                return true
            }
            guard short else { return false }
            if argument.count == 2 {
                guard let letter = argument.last, ["c", "o", "C", "O"].contains(letter) else { return false }
                return !gitValuelessFlags(subcommand).contains(letter)
            }
            return !gitAttachmentIsHarmless(argument) && !gitBundleIsValueless(argument, subcommand: subcommand)
        case "plutil":
            return argument.hasPrefix("-")
        case "file":
            return short ? !argument.dropFirst().allSatisfy(fileShortOptions.contains) : !fileLongOptions.contains(argument)
        default:
            if names(argument, oneOf: ["--files0-from", "--files-from"]) {
                return true
            }
            guard executable == "ls" else { return false }
            return names(argument, oneOf: ["--dereference", "--recursive"]) || (short && (argument.contains("L") || argument.contains("R")))
        }
    }

    public static func gitAttachmentIsHarmless(_ argument: String) -> Bool {
        let digits = Set("0123456789")
        let body = argument.dropFirst()
        if body.allSatisfy(digits.contains) {
            return true
        }
        guard let letter = body.first else { return false }
        let value = body.dropFirst()
        switch letter {
        case "U", "l", "n": return value.allSatisfy(digits.contains)
        case "M", "C": return value.allSatisfy(digits.union(".%").contains)
        case "B": return value.allSatisfy(digits.union(".%/").contains)
        case "G", "S": return true
        default: return false
        }
    }

    public static func formatVerifiesSignature(_ argument: String) -> Bool {
        var rest = argument[...]
        while let percent = rest.firstIndex(of: "%") {
            rest = rest[rest.index(after: percent)...]
            if rest.drop(while: { "+- ".contains($0) }).first == "G" {
                return true
            }
        }
        return false
    }

    public static func gitValuelessFlags(_ subcommand: String?) -> Set<Character> {
        let diff: Set<Character> = ["p", "s", "z", "w", "b", "R", "a", "M", "C"]
        switch subcommand {
        case "status": return ["s", "b", "z", "v", "u"]
        case "diff": return diff
        case "log": return diff.union(["c", "m"])
        default: return []
        }
    }

    public static func gitBundleIsValueless(_ argument: String, subcommand: String?) -> Bool {
        let flags = gitValuelessFlags(subcommand)
        var body = argument.dropFirst()
        while let letter = body.popFirst() {
            guard flags.contains(letter) else { return false }
            if letter == "u" {
                return ["", "no", "normal", "all"].contains(String(body))
            }
            if letter == "M" || letter == "C" {
                return body.isEmpty
            }
        }
        return true
    }

    public static func names(_ argument: String, oneOf options: [String]) -> Bool {
        guard argument.hasPrefix("--") else { return false }
        let name = argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
        return options.contains { name.hasPrefix($0) || (name.count > 2 && $0.hasPrefix(name)) }
    }
}
