import ApelinCore
import Foundation

public enum FeedbackRules {
    public static let repository = "owngoal-dev/Apelin"
    public static let maximumTitleLength = 120
    public static let maximumBodyBytes = 16 * 1024
    static let longestShown = 100

    public enum PrivateKind: Sendable, Equatable, CaseIterable {
        case tokenOrKey, homeOrInstallPath, deviceName, localNetwork, deviceIdentifier

        public var reason: String {
            switch self {
            case .tokenOrKey: "a token or key"
            case .homeOrInstallPath: "a home or install path (write ~ for mobile's home)"
            case .deviceName: "this device's name"
            case .localNetwork: "a local network address or name"
            case .deviceIdentifier: "what looks like a device identifier (a UDID, serial number or MAC address; a commit hash reads the same, so shorten it)"
            }
        }

        public var label: String {
            switch self {
            case .tokenOrKey: "a token or key"
            case .homeOrInstallPath: "a home or install path"
            case .deviceName: "this device's name"
            case .localNetwork: "a local network address or name"
            case .deviceIdentifier: "reads as a device identifier"
            }
        }
    }

    public struct Match: Sendable, Equatable {
        public enum Place: Sendable, Equatable { case title, body(line: Int) }

        public var kind: PrivateKind
        public var place: Place
        public var shown: String
        public var note: String?

        public init(kind: PrivateKind, place: Place, shown: String, note: String? = nil) {
            self.kind = kind; self.place = place; self.shown = shown; self.note = note
        }

        public var description: String {
            let details = [kind.label, note].compactMap(\.self).joined(separator: "; ")
            let location = switch place {
            case .title: "in the title"
            case let .body(line): "on line \(line) of the body"
            }
            return "`\(shown)` (\(details)) \(location)"
        }
    }

    public struct Refusal: Sendable, Equatable {
        public static let maximumNamed = 8
        public var reason: String
        public var matches: [Match]

        public init(_ reason: String, matches: [Match] = []) {
            self.reason = reason; self.matches = matches
        }

        public var explanation: String {
            guard !matches.isEmpty else { return reason }
            var named = matches.prefix(Self.maximumNamed).map(\.description)
            if matches.count > Self.maximumNamed {
                named.append("and \(matches.count - Self.maximumNamed) more")
            }
            return reason + ". What matched: " + named.joined(separator: "; ")
        }
    }

    public struct IssueBody: Sendable, Equatable {
        public var text: String
        public var footer: String?
        public var tail: String

        public func replacingText(_ text: String) -> String {
            tail.isEmpty ? text : FeedbackRules.trimmingTrailingWhitespace(text) + tail
        }
    }

    public static func problem(title: String, body: String, paths: [String] = [], names: [String] = []) -> String? {
        refusal(title: title, body: body, paths: paths, names: names)?.reason
    }

    public static func refusal(title: String, body: String, paths: [String] = [], names: [String] = []) -> Refusal? {
        textRefusal(title: title, body: body, paths: paths, names: names)
    }

    public static func editProblem(title: String?, body: String?, paths: [String] = [], names: [String] = []) -> String? {
        editRefusal(title: title, body: body, paths: paths, names: names)?.reason
    }

    public static func editRefusal(title: String?, body: String?, paths: [String] = [], names: [String] = []) -> Refusal? {
        guard title != nil || body != nil else { return Refusal("it changes neither the title nor the body") }
        if let body, split(issueBody: body).footer != nil {
            return Refusal("the body ends with the line Apelin adds below it, which stays as it is: leave it out")
        }
        return textRefusal(title: title, body: body, paths: paths, names: names)
    }

    private static func textRefusal(title: String?, body: String?, paths: [String], names: [String]) -> Refusal? {
        var parts: [String] = []
        var titleLength: Int?
        if let title {
            let heading = title.trimmingCharacters(in: .whitespaces)
            guard !heading.isEmpty else { return Refusal("the title is empty") }
            guard heading.count <= maximumTitleLength, !heading.contains(where: \.isNewline) else {
                return Refusal("the title is one line of at most \(maximumTitleLength) characters")
            }
            parts.append(heading)
            titleLength = heading.utf16.count
        }
        if let body {
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Refusal("the body is empty") }
            guard body.utf8.count <= maximumBodyBytes else { return Refusal("the body is at most \(maximumBodyBytes / 1024) KB") }
            parts.append(body)
        }
        let text = parts.joined(separator: "\n")
        guard !text.unicodeScalars.contains("\0") else { return Refusal("the title or body holds a NUL character") }
        let matches = privateMatches(in: text, titleLength: titleLength, paths: paths, names: names)
        guard let kind = matches.first?.kind else { return nil }
        return Refusal(
            "the title or body holds \(kind.reason), which a public issue must not carry: leave it out and send again",
            matches: matches.sorted { $0.offset < $1.offset }.map(\.match),
        )
    }

    public static func footer(appVersion: String?, appBuild: String?, osVersion: String, bootstrap: BuildBootstrap) -> String {
        var apelin = "Apelin " + (appVersion ?? "(version unknown)")
        if appVersion != nil, let appBuild {
            apelin += " (\(appBuild))"
        }
        return "Sent with \(apelin) · iOS \(osVersion) · \(bootstrap.rawValue)"
    }

    public static func issueBody(_ body: String, footer: String) -> String {
        trimmingTrailingWhitespace(body) + "\n\n---\n" + footer
    }

    public static func split(issueBody body: String) -> IssueBody {
        guard let match = footerPattern.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
              let whole = Range(match.range, in: body), let line = Range(match.range(at: 1), in: body)
        else { return IssueBody(text: body, footer: nil, tail: "") }
        return IssueBody(text: String(body[..<whole.lowerBound]), footer: String(body[line]), tail: String(body[whole]))
    }

    private static let footerPattern = try! NSRegularExpression(
        pattern: #"(?:\r?\n){2}---[ \t]*\r?\n(Sent with Apelin [^\r\n]* · iOS [^\r\n]* · (?:"#
            + BuildBootstrap.allCases.map(\.rawValue).joined(separator: "|")
            + #"))[ \t\r\n]*\z"#,
    )

    static func trimmingTrailingWhitespace(_ text: String) -> String {
        var text = text
        while text.last?.isWhitespace == true {
            text.removeLast()
        }
        return text
    }

    public static func privateData(in text: String, paths: [String] = [], names: [String] = []) -> String? {
        privateMatches(in: text, titleLength: nil, paths: paths, names: names).first?.kind.reason
    }

    public static func privateDataMatches(in text: String, paths: [String] = [], names: [String] = []) -> [Match] {
        privateMatches(in: text, titleLength: nil, paths: paths, names: names).sorted { $0.offset < $1.offset }.map(\.match)
    }

    struct Found {
        var match: Match
        var offset: Int
        var kind: PrivateKind {
            match.kind
        }
    }

    static func privateMatches(in text: String, titleLength: Int?, paths: [String], names: [String]) -> [Found] {
        let nsText = text as NSString
        var found: [Found] = []
        var taken: [NSRange] = []
        func add(_ kind: PrivateKind, _ ranges: [NSRange], shown: (String) -> (String, String?)) {
            for range in ranges.sorted(by: { $0.location < $1.location }) {
                guard !taken.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { continue }
                taken.append(range)
                let (quote, note) = shown(nsText.substring(with: range))
                found.append(Found(match: Match(kind: kind, place: place(of: range.location, in: nsText, titleLength: titleLength), shown: quote, note: note), offset: range.location))
            }
        }
        func ranges(_ expression: NSRegularExpression) -> [NSRange] {
            PrivateShapes.ranges(expression, in: text)
        }
        add(.tokenOrKey, ranges(PrivateShapes.credential), shown: tokenShown)
        add(.tokenOrKey, ranges(PrivateShapes.bearer), shown: bearerShown)
        add(.tokenOrKey, ranges(PrivateShapes.privateKey), shown: privateKeyShown)
        let ownPaths = paths.filter { $0.count > 1 && $0 != "/var/jb" }
        add(.homeOrInstallPath, ranges(PrivateShapes.homePath) + ownPaths.flatMap { occurrences(of: $0, in: text) }, shown: wholeShown)
        let ownNames = names.filter(PrivateShapes.isOwnName)
        add(.deviceName, ownNames.flatMap { PrivateShapes.ranges(ofWord: $0, in: text) }, shown: wholeShown)
        add(.localNetwork, ranges(PrivateShapes.localName) + ranges(PrivateShapes.localIPv6) + PrivateShapes.localIPv4(in: text), shown: wholeShown)
        add(.deviceIdentifier, ranges(PrivateShapes.deviceIdentifier), shown: identifierShown)
        return found
    }

    private static func place(of offset: Int, in text: NSString, titleLength: Int?) -> Match.Place {
        if let titleLength, offset < titleLength {
            return .title
        }
        let start = titleLength.map { $0 + 1 } ?? 0
        let before = text.substring(with: NSRange(location: start, length: max(0, offset - start)))
        return .body(line: before.utf16.filter { $0 == 0x0A }.count + 1)
    }

    private static func occurrences(of path: String, in text: String) -> [NSRange] {
        var ranges: [NSRange] = [], searched = text.startIndex ..< text.endIndex
        while let found = text.range(of: path, options: .caseInsensitive, range: searched) {
            ranges.append(NSRange(found, in: text))
            searched = found.upperBound ..< text.endIndex
        }
        return ranges
    }

    private static func wholeShown(_ matched: String) -> (String, String?) {
        (matched.count > longestShown ? String(matched.prefix(longestShown - 1)) + "…" : matched, nil)
    }

    private static func tokenShown(_ matched: String) -> (String, String?) {
        (String(matched.prefix(4)) + "…", "\(matched.count) characters; only its start is shown")
    }

    private static func bearerShown(_ matched: String) -> (String, String?) {
        let word = matched.prefix { !$0.isWhitespace }
        let credential = matched.dropFirst(word.count).drop(while: \.isWhitespace)
        return ("\(word) …", "a credential of \(credential.count) characters after it, not shown")
    }

    private static func privateKeyShown(_ matched: String) -> (String, String?) {
        (matched.range(of: "PRIVATE KEY-----").map { String(matched[..<$0.upperBound]) } ?? "-----BEGIN", "the key after it is not shown")
    }

    private static func identifierShown(_ matched: String) -> (String, String?) {
        let note: String? = if matched.count == 40, matched.allSatisfy(\.isHexDigit) {
            "40 hex digits, as a commit hash is written: give a commit by its first 7 to 12"
        } else if matched.count <= 12, !matched.contains(where: { $0 == ":" || $0 == "-" }) {
            "10 to 12 capital letters and digits, as an Apple serial number is written"
        } else {
            nil
        }
        return (matched, note)
    }
}
