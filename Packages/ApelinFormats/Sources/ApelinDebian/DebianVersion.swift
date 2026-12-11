// Copied from Irisin (MIT, OwnGoal Studio):
// Packages/IrisinKit/Sources/IrisinProtocol/Debian/DebianVersion.swift.
// Debian Policy §5.6.12 `[epoch:]upstream[-revision]` parsing and ordering.

import Foundation

public enum DebianVersion {
    public typealias Parsed = (epoch: Int, upstream: Substring, revision: Substring)

    public static func parse(_ string: String) -> Parsed? {
        let text = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        var epoch = 0
        var rest = text
        if let colon = text.firstIndex(of: ":") {
            // dpkg reads the epoch with strtol (accepts leading '+', rejects overflow past Int32).
            let digits = text[..<colon].first == "+" ? text[..<colon].dropFirst() : text[..<colon]
            guard !digits.isEmpty, digits.allSatisfy(\.isASCIIDigit), let value = Int(digits), value <= Int(Int32.max) else { return nil }
            epoch = value
            rest = text[text.index(after: colon)...]
            guard !rest.isEmpty else { return nil }
        }
        var upstream = rest
        var revision: Substring = ""
        if let hyphen = rest.lastIndex(of: "-") {
            upstream = rest[..<hyphen]
            revision = rest[rest.index(after: hyphen)...]
            guard !revision.isEmpty else { return nil }
        }
        return upstream.isEmpty ? nil : (epoch, upstream, revision)
    }

    public static func isValid(_ string: String) -> Bool {
        parse(string) != nil
    }

    public static func canonical(_ string: String) -> String? {
        guard let parsed = parse(string) else { return nil }
        let prefix = (parsed.epoch != 0 || parsed.upstream.contains(":") || parsed.revision.contains(":")) ? "\(parsed.epoch):" : ""
        let suffix = parsed.revision.isEmpty ? "" : "-" + parsed.revision
        return prefix + parsed.upstream + suffix
    }

    public static func compare(_ a: String, _ b: String) -> Int {
        guard let a = parse(a), let b = parse(b) else { return 0 }
        return compare(a, b)
    }

    public static func compare(_ a: Parsed, _ b: Parsed) -> Int {
        if a.epoch != b.epoch {
            return a.epoch < b.epoch ? -1 : 1
        }
        let upstream = compareFragment(a.upstream, b.upstream)
        return upstream != 0 ? upstream : compareFragment(a.revision, b.revision)
    }

    /// `~` sorts before end/digit (0), then ASCII letters, then other code points + 256.
    private static func weight(_ character: Character?) -> Int {
        guard let character, !character.isASCIIDigit else { return 0 }
        if character == "~" {
            return -1
        }
        if character.isASCIILetter {
            return Int(character.asciiValue!)
        }
        return Int(character.unicodeScalars.first!.value) + 256
    }

    private static func compareFragment(_ a: Substring, _ b: Substring) -> Int {
        var a = a[...], b = b[...]
        while !a.isEmpty || !b.isEmpty {
            while (a.first.map { !$0.isASCIIDigit } ?? false) || (b.first.map { !$0.isASCIIDigit } ?? false) {
                let diff = weight(a.first) - weight(b.first)
                if diff != 0 {
                    return diff
                }
                a = a.dropFirst(); b = b.dropFirst()
            }
            a = a.drop { $0 == "0" }; b = b.drop { $0 == "0" }
            var firstDiff = 0
            while let ca = a.first, let cb = b.first, ca.isASCIIDigit, cb.isASCIIDigit {
                if firstDiff == 0 {
                    firstDiff = Int(ca.asciiValue!) - Int(cb.asciiValue!)
                }
                a = a.dropFirst(); b = b.dropFirst()
            }
            if a.first?.isASCIIDigit ?? false {
                return 1
            }
            if b.first?.isASCIIDigit ?? false {
                return -1
            }
            if firstDiff != 0 {
                return firstDiff
            }
        }
        return 0
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        asciiValue.map { (48 ... 57).contains($0) } ?? false
    }

    var isASCIILetter: Bool {
        asciiValue.map { (65 ... 90).contains($0) || (97 ... 122).contains($0) } ?? false
    }
}
