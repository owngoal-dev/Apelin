import ApelinCore
import ApelinProtocol
import Foundation

/// Display text and sections for a pending approval card, bound to what the host checks.
enum ApprovalCardText {
    struct Section: Hashable {
        var title: String?
        var text: String
        var isCode = false
    }

    static func isRoot(_ payload: JSONValue?) -> Bool {
        payload?["detail"]?[RunCodeApproval.rootCommandDetail] != nil
    }

    static func title(_ payload: JSONValue?) -> String? {
        payload?["detail"]?["forcePush"] != nil ? String(localized: "Force-push to the remote") : nil
    }

    static func sections(_ payload: JSONValue?, title: String, callReason: String?) -> [Section] {
        build(payload, title: title, callReason: callReason).sections
    }

    static func detail(_ payload: JSONValue?, title: String, callReason: String?) -> String {
        build(payload, title: title, callReason: callReason).detail
    }

    private static func build(_ payload: JSONValue?, title: String, callReason: String?) -> (sections: [Section], detail: String) {
        let root = isRoot(payload)
        var lines = [callReason, root ? nil : payload?["reason"]?.stringValue].compactMap(\.self).filter { !$0.isEmpty }
        var sections = lines.map { Section(text: $0) }
        if let diff = payload?["detail"]?["descriptionChanged"]?["diff"]?.stringValue, !diff.isEmpty {
            sections.append(Section(text: diff, isCode: true))
            lines.append(diff)
        }
        if let json = payload?["arguments"]?.stringValue {
            let shell = AgentToolName.canonical(payload?["tool"]?.stringValue ?? "") == .shellRun
            let detail = argumentsDetail(json, payload: payload, title: title, root: root)
            sections += detail.sections.map { part in
                let command = shell && ["argv", "command", "script"].contains(part.name ?? "")
                return Section(title: command ? String(localized: "Command") : part.name, text: part.value, isCode: command)
            }
            if !detail.text.isEmpty {
                lines.append(detail.text)
            }
        }
        return (sections, lines.joined(separator: "\n\n"))
    }

    private static func argumentsDetail(_ json: String, payload: JSONValue?, title: String, root: Bool) -> ToolCallDetail {
        if let bound = boundDetail(payload) {
            return ToolCallDetail(values: bound, title: title)
        }
        guard AgentToolName.canonical(payload?["tool"]?.stringValue ?? "") == .shellRun,
              case var .object(values)? = try? JSONCoding.decode(JSONValue.self, from: Data(json.utf8))
        else { return ToolCallDetail(detail: json, title: title) }
        if root {
            values["root"] = nil
        }
        if let bound = payload?["detail"]?[root ? RunCodeApproval.rootCommandDetail : "command"], let shown = boundCommand(bound) {
            ["argv", "command", "script", "interpreter"].forEach { values[$0] = nil }
            values.merge(shown) { _, bound in bound }
        } else if case let .array(items)? = values["argv"], let words = strings(items) {
            values["argv"] = .string(CommandLineText.quoted(words))
        }
        if let directory = payload?["workingDirectory"]?.stringValue {
            values["cwd"] = directory.isEmpty || directory == "." ? nil : .string(directory)
        }
        return ToolCallDetail(values: values, title: title)
    }

    private static func boundDetail(_ payload: JSONValue?) -> [String: JSONValue]? {
        guard let detail = payload?["detail"] else { return nil }
        if let pkg = detail["packagePublish"] ?? detail["packageRelease"],
           let repo = pkg["repository"]?.stringValue, case let .array(packages)? = pkg["packages"],
           var shown = packageEntries(packages)
        {
            shown["repository"] = .string(repo)
            if detail["packagePublish"] != nil {
                return shown
            }
            guard let tag = pkg["tag"]?.stringValue, let commit = pkg["commit"]?.stringValue else { return nil }
            shown.merge(["tag": .string(tag), "commit": .string(commit)]) { $1 }
            shown["notes"] = pkg["notes"]?.stringValue.map(JSONValue.string)
            return shown
        }
        if let edit = detail["feedbackEdit"], let repo = edit["repository"]?.stringValue,
           let number = edit["number"]?.doubleValue
        {
            var shown: [String: JSONValue] = ["repository": .string(repo), "issue": .string("#\(Int(number))")]
            shown["title"] = edit["title"]?.stringValue.map(JSONValue.string)
            shown["body"] = edit["body"]?.stringValue.map(JSONValue.string)
            return shown
        }
        if let fork = detail["repositoryFork"], let repo = fork["repository"]?.stringValue {
            var shown: [String: JSONValue] = ["repository": .string(repo)]
            shown["organization"] = fork["organization"]?.stringValue.map(JSONValue.string)
            shown["name"] = fork["name"]?.stringValue.map(JSONValue.string)
            if let only = fork["defaultBranchOnly"]?.boolValue {
                shown["default_branch_only"] = .bool(only)
            }
            return shown
        }
        if let comment = detail["issueComment"], let repo = comment["repository"]?.stringValue,
           let number = comment["issueNumber"]?.doubleValue, let body = comment["body"]?.stringValue
        {
            return ["repository": .string(repo), "issue": .string("#\(Int(number))"), "body": .string(body)]
        }
        if let dispatch = detail["workflowDispatch"], let repo = dispatch["repository"]?.stringValue,
           let workflow = dispatch["workflow"]?.stringValue, let ref = dispatch["ref"]?.stringValue
        {
            var shown: [String: JSONValue] = ["repository": .string(repo), "workflow": .string(workflow), "ref": .string(ref)]
            if let inputs = dispatch["inputs"] {
                shown["inputs"] = inputs
            }
            return shown
        }
        if let push = detail["forcePush"], let remote = push["remote"]?.stringValue,
           let branch = push["branch"]?.stringValue, let expected = push["expectedCommit"]?.stringValue,
           let local = push["localCommit"]?.stringValue, case let .array(lost)? = push["overwritten"],
           let count = push["overwrittenCount"]?.doubleValue
        {
            let subject = push["localSubject"]?.stringValue.map { " \($0)" } ?? ""
            var shown: [String: JSONValue] = [
                "remote": .string(remote), "branch": .string(branch),
                "expected_commit": .string(expected), "local_commit": .string(local + subject),
                "overwritten": .string(commitLines(lost)), "overwritten_count": .string(String(Int(count))),
            ]
            shown["url"] = push["url"]?.stringValue.map(JSONValue.string)
            return shown
        }
        if let squash = detail["squash"], let branch = squash["branch"]?.stringValue,
           let base = squash["base"]?.stringValue, let head = squash["expectedHead"]?.stringValue,
           let message = squash["message"]?.stringValue, case let .array(commits)? = squash["commits"],
           let count = squash["count"]?.doubleValue
        {
            return [
                "branch": .string(branch), "base": .string(base), "head": .string(head),
                "message": .string(message), "commits": .string(commitLines(commits)),
                "count": .string(String(Int(count))),
            ]
        }
        return nil
    }

    private static func packageEntries(_ packages: [JSONValue]) -> [String: JSONValue]? {
        var entries: [String: JSONValue] = [:]
        for package in packages {
            guard let id = package["packageID"]?.stringValue, let version = package["version"]?.stringValue,
                  let arch = package["architecture"]?.stringValue, let digest = package["digest"]?.stringValue
            else { return nil }
            entries["\(id) \(version) (\(arch))"] = .string(digest)
        }
        return entries
    }

    private static func commitLines(_ entries: [JSONValue]) -> String {
        entries.compactMap { entry in
            entry["commit"]?.stringValue.map { "\($0.prefix(7)) \(entry["subject"]?.stringValue ?? "")" }
        }.joined(separator: "\n")
    }

    private static func strings(_ items: [JSONValue]) -> [String]? {
        let words = items.compactMap(\.stringValue)
        return words.count == items.count ? words : nil
    }

    private static func boundCommand(_ invocation: JSONValue) -> [String: JSONValue]? {
        if case let .array(items)? = invocation["argv"]?["_0"], let words = strings(items) {
            return ["argv": .string(CommandLineText.quoted(words))]
        }
        if let text = invocation["shell"]?["_0"]?.stringValue {
            return ["command": .string(text)]
        }
        if let script = invocation["script"], let source = script["source"]?.stringValue,
           let interpreter = script["interpreter"]?.stringValue
        {
            return ["script": .string(source), "interpreter": .string(interpreter)]
        }
        return nil
    }
}

/// Unambiguous POSIX-shell quoting of an argv for display.
enum CommandLineText {
    static func quoted(_ argv: [String]) -> String {
        argv.map(word).joined(separator: " ")
    }

    static func word(_ word: String) -> String {
        if !word.isEmpty, word.unicodeScalars.allSatisfy({
            $0.isASCII && ($0.properties.isAlphabetic || ("0" ... "9").contains($0) || "-_./=:@+,%".unicodeScalars.contains($0))
        }) {
            return word
        }
        guard word.unicodeScalars.contains(where: isHidden) else {
            return "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        }
        var escaped = "$'"
        for scalar in word.unicodeScalars {
            switch scalar {
            case "\\", "'": escaped += "\\\(scalar)"
            case "\n": escaped += #"\n"#
            case "\t": escaped += #"\t"#
            case "\r": escaped += #"\r"#
            case _ where isHidden(scalar): escaped += String(format: scalar.value > 0xFFFF ? "\\U%08X" : "\\u%04X", scalar.value)
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped + "'"
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: true
        case .spaceSeparator: scalar != " "
        default: false
        }
    }
}
