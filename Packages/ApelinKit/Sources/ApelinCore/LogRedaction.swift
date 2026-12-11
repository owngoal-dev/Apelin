import Foundation

/// Redacts credentials, emails, install paths, local network addresses/names, and device IDs for diagnostic logs.
public struct LogRedaction: Sendable {
    private let places: [(path: String, placeholder: String)]
    private let names: [String]

    public static let redacted = "<redacted>"
    static let headRatio = 4

    public init(home: String?, installRoot: String?, names: [String] = []) {
        var places: [(String, String)] = []
        if let home, home.count > 1 {
            places += [(home, "~"), ("/private" + home, "~")]
        }
        if let installRoot, installRoot.count > 1, installRoot != "/var/jb" {
            places += [(installRoot, "<install root>"), ("/private" + installRoot, "<install root>")]
        }
        self.places = places.sorted { $0.0.count > $1.0.count }
        self.names = names.filter(PrivateShapes.isOwnName)
    }

    public func text(_ text: String, limit: Int) -> String {
        let total = text.utf8.count
        let head = Self.head(of: text, bytes: limit * Self.headRatio)
        let kept = redacted(head)
        guard kept.utf8.count > limit || head.utf8.count < total else { return kept }
        return Self.prefix(of: kept, bytes: limit) + Self.cut(from: total)
    }

    public func redacted(_ text: String) -> String {
        var text = Self.replacing(PrivateShapes.privateKey, in: text, with: "<private key>")
        text = Self.replacing(PrivateShapes.bearer, in: text, with: "$1$2" + Self.redacted)
        text = Self.maskingValues(in: text, after: Self.assignment, header: true)
        text = Self.maskingValues(in: text, after: Self.option, header: false)
        text = Self.maskingValues(in: text, after: Self.userOption, header: false, named: false)
        text = Self.replacing(PrivateShapes.credential, in: text, with: Self.redacted)
        text = Self.replacing(Self.userInfo, in: text, with: "$1" + Self.redacted + "@")
        text = Self.replacing(Self.email, in: text, with: "<email>")
        for place in places {
            text = text.replacingOccurrences(of: place.path, with: place.placeholder)
        }
        for rule in Self.pathRules {
            text = Self.replacing(rule.0, in: text, with: rule.1)
        }
        text = Self.replacing(PrivateShapes.deviceIdentifier, in: text, with: "<device id>")
        text = Self.replacing(PrivateShapes.localIPv6, in: text, with: "<local address>")
        text = Self.replacing(PrivateShapes.localIPv4(in: text), in: text, with: "<local address>")
        text = Self.replacing(PrivateShapes.localName, in: text, with: "<local name>")
        for name in names {
            text = Self.replacing(PrivateShapes.ranges(ofWord: name, in: text), in: text, with: "<device name>")
        }
        return text
    }

    public static func truncated(_ text: String, limit: Int) -> String {
        let total = text.utf8.count
        return total > limit ? prefix(of: text, bytes: limit) + cut(from: total) : text
    }

    public static func grouped(_ number: Int) -> String {
        let digits = String(number.magnitude)
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 {
                out.append(",")
            }
            out.append(digit)
        }
        return number < 0 ? "-" + out : out
    }

    private static let secretWords: Set<String> = [
        "token", "password", "passwd", "passphrase", "pwd", "pass", "secret", "secrets", "credential",
        "credentials", "cookie", "authorization", "auth", "apikey", "privatekey", "accesskey",
    ]

    public static func isSecretName(_ name: String) -> Bool {
        let words = words(of: name)
        guard let last = words.last else { return false }
        if words.count == 1, last == "access" || last == "refresh" {
            return true
        }
        return last == "key" || words.contains(where: secretWords.contains)
    }

    static func words(of name: String) -> [String] {
        var words: [String] = []
        var word = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                if !word.isEmpty {
                    words.append(word); word = ""
                }
                continue
            }
            if character.isUppercase, let previous = word.last {
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && next?.isLowercase == true) {
                    words.append(word)
                    word = ""
                }
            }
            word.append(character)
        }
        if !word.isEmpty {
            words.append(word)
        }
        return words.map { $0.lowercased() }
    }

    private static let assignment = PrivateShapes.pattern(#"(?<![A-Za-z0-9_.-])([A-Za-z][A-Za-z0-9_.-]{0,63})\\?["']?[ \t]{0,4}[:=][ \t]{0,4}"#)
    private static let option = PrivateShapes.pattern(#"(?<![A-Za-z0-9_-])--([A-Za-z][A-Za-z0-9_-]{0,63})(?:=|[ \t]{1,4})"#)
    private static let userOption = PrivateShapes.pattern(#"(?<![A-Za-z0-9_-])(?:-u|--user)[ \t]{1,4}["']?[^\s:"']{1,256}:"#)
    private static let credentialHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key", "api-key", "x-auth-token",
    ]
    private static let valueLimit = 4096

    private static func maskingValues(in text: String, after expression: NSRegularExpression, header: Bool, named: Bool = true) -> String {
        let source = text as NSString
        var masks: [NSRange] = []
        var after = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let start = match.range.location + match.range.length
            guard match.range.location >= after else { continue }
            let name = named ? source.substring(with: match.range(at: 1)) : ""
            if named, !isSecretName(name) {
                continue
            }
            let isHeader = header && credentialHeaders.contains(name.lowercased()) && source.substring(with: match.range).contains(":")
            guard let value = valueRange(in: source, at: start, toLineEnd: isHeader) else { continue }
            masks.append(value)
            after = value.location + value.length
        }
        return replacing(masks, in: text, with: Self.redacted)
    }

    private static func valueRange(in text: NSString, at start: Int, toLineEnd: Bool) -> NSRange? {
        let length = text.length
        guard start < length else { return nil }
        let first = text.character(at: start)
        let backslash: unichar = 0x5C, quote: unichar = 0x22, apostrophe: unichar = 0x27
        var open = start
        var closing: [unichar] = []
        if first == backslash, start + 1 < length, text.character(at: start + 1) == quote {
            open = start + 2
            closing = [backslash, quote]
        } else if first == quote || first == apostrophe {
            open = start + 1
            closing = [first]
        } else if [0x7B, 0x5B, 0x28].contains(first) {
            return nil
        } else if first == 0x3C, isPlaceholder(in: text, at: start) {
            return nil
        }
        let end = min(length, open + valueLimit)
        var index = open
        while index < end {
            let ch = text.character(at: index)
            if closing.isEmpty {
                if ch == 0x0A || ch == 0x0D || (toLineEnd ? isQuote(ch) : isValueEnd(ch)) {
                    break
                }
            } else if closing.count == 2 {
                if ch == backslash, index + 1 < length, text.character(at: index + 1) == quote {
                    break
                }
            } else if ch == closing[0], index == open || text.character(at: index - 1) != backslash {
                break
            }
            index += 1
        }
        return index > open ? NSRange(location: open, length: index - open) : nil
    }

    private static func isQuote(_ ch: unichar) -> Bool {
        ch == 0x22 || ch == 0x27 || ch == 0x5C
    }

    private static func isPlaceholder(in text: NSString, at start: Int) -> Bool {
        let window = text.substring(with: NSRange(location: start, length: min(32, text.length - start)))
        return window.range(of: #"^<[a-z][a-z ]{0,30}>"#, options: .regularExpression) != nil
    }

    private static func isValueEnd(_ ch: unichar) -> Bool {
        [0x20, 0x09, 0x22, 0x27, 0x2C, 0x3B, 0x26, 0x7D, 0x5D, 0x29, 0x3E, 0x5C].contains(ch)
    }

    private static let userInfo = PrivateShapes.pattern(#"(?i)(?<![a-z0-9+.-])([a-z][a-z0-9+.-]{0,31}://)[^/\s:@]{1,256}:[^/\s@]{1,256}@"#)
    private static let email = PrivateShapes.pattern(#"(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]{1,64}@[A-Za-z][A-Za-z0-9-]{0,62}(?:\.[A-Za-z0-9-]{1,63}){0,8}\.[A-Za-z]{2,24}"#)

    private static let pathRules: [(NSRegularExpression, String)] = [
        (PrivateShapes.pattern(#"(?:/private)?/var/mobile(?![\w.-])"#), "~"),
        (PrivateShapes.pattern(#"(?:/private)?/var/root(?![\w.-])"#), "<root home>"),
        (PrivateShapes.pattern(#"\.jbroot-[A-Za-z0-9]{1,64}"#), ".jbroot-<id>"),
        (PrivateShapes.pattern(#"(?:/private)?/preboot/[0-9A-Fa-f-]{16,64}"#), "/private/preboot/<id>"),
        (PrivateShapes.pattern(#"/((?:jb|dopamine)-)[A-Za-z0-9]{4,64}"#), "/$1<id>"),
        (PrivateShapes.pattern(#"(/var/containers/(?:Bundle|Data|Shared)/[A-Za-z]{1,32}/)[0-9A-Fa-f-]{36}"#), "$1<id>"),
        (PrivateShapes.pattern(#"/Users/[^/\s"']{1,255}"#), "/Users/<user>"),
        (PrivateShapes.pattern(#"/home/[^/\s"']{1,255}"#), "/home/<user>"),
    ]

    private static func replacing(_ expression: NSRegularExpression, in text: String, with template: String) -> String {
        expression.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }

    private static func replacing(_ ranges: [NSRange], in text: String, with replacement: String) -> String {
        guard !ranges.isEmpty else { return text }
        let utf16 = text.utf16
        let sorted = ranges.sorted { $0.location < $1.location }
        var out = ""
        out.reserveCapacity(text.utf8.count + sorted.count * replacement.utf8.count)
        var cursorOffset = 0
        var cursorIndex = utf16.startIndex
        for range in sorted where range.location >= cursorOffset {
            let start = utf16.index(cursorIndex, offsetBy: range.location - cursorOffset)
            let end = utf16.index(start, offsetBy: range.length)
            out.append(contentsOf: text[cursorIndex ..< start])
            out.append(replacement)
            cursorOffset = range.location + range.length
            cursorIndex = end
        }
        if cursorIndex < utf16.endIndex {
            out.append(contentsOf: text[cursorIndex...])
        }
        return out
    }

    private static func head(of text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let head = prefix(of: text, bytes: bytes)
        let half = head.index(head.startIndex, offsetBy: head.count / 2)
        guard let edge = head[half...].lastIndex(where: { $0.isWhitespace || ",;&\"'".contains($0) }) else { return head }
        return String(head[...edge])
    }

    private static func prefix(of text: String, bytes: Int) -> String {
        var kept = 0, end = text.startIndex
        for index in text.indices {
            let next = kept + text[index].utf8.count
            guard next <= bytes else { break }
            kept = next
            end = text.index(after: index)
        }
        return String(text[..<end])
    }

    private static func cut(from total: Int) -> String {
        "… [truncated from \(grouped(total)) bytes]"
    }
}
