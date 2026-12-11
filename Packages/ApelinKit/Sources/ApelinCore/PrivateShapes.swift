import Foundation

/// Linear-time patterns for credentials, install paths, local addresses/names, and device IDs.
public enum PrivateShapes {
    public static let credential = pattern(
        #"(?<![A-Za-z0-9_-])(?:gh[pousr]_[A-Za-z0-9]{16,255}|github_pat_[A-Za-z0-9_]{16,255}"#
            + #"|sk-[A-Za-z0-9_-]{12,255}|[sr]k_(?:live|test)_[A-Za-z0-9]{16,255}|oc_sk_[A-Za-z0-9_-]{8,255}"#
            + #"|xai-[A-Za-z0-9]{20,255}|glpat-[A-Za-z0-9_-]{20,255}|hf_[A-Za-z0-9]{20,255}|gsk_[A-Za-z0-9]{20,255}"#
            + #"|npm_[A-Za-z0-9]{30,255}|AKIA[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,255}|AIza[0-9A-Za-z_-]{35}"#
            + #"|eyJ[A-Za-z0-9_-]{10,4096}\.[A-Za-z0-9_-]{10,4096}\.[A-Za-z0-9_-]{0,4096})"#,
    )
    public static let bearer = pattern(#"(?i)(?<![A-Za-z0-9_-])(bearer|basic)([ \t]{1,4})[A-Za-z0-9._~+/=-]{12,4096}"#)
    public static let privateKey = pattern(#"-----BEGIN [A-Z ]{0,32}PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]{0,32}PRIVATE KEY-----|$)"#)
    public static let homePath = pattern(#"/var/(?:mobile|root)(?![\w.-])|/var/containers/|\.jbroot-|/private/preboot/|/Users/[^/\s]{1,255}|/home/[^/\s]{1,255}"#)
    public static let localName = pattern(#"(?i)(?<![A-Za-z0-9.-])[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63}){0,8}\.(?:local|lan|home\.arpa)(?![\w-]|\.[\w-])"#)
    public static let localIPv6 = pattern(#"(?i)(?<![0-9a-f:])(?:fe80|f[cd][0-9a-f]{2})(?::{1,2}[0-9a-f]{0,4}){1,8}(?:%[A-Za-z0-9]{1,16})?"#)
    public static let ipv4 = pattern(#"(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\d|\.\d)"#)
    public static let deviceIdentifier = pattern(
        #"(?<![0-9A-Fa-f])[0-9A-Fa-f]{40}(?![0-9A-Fa-f])|(?<![0-9A-Fa-f-])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}(?![0-9A-Fa-f-])"#
            + #"|(?<![A-Za-z0-9_-])(?=(?:[A-Z]{0,12}[0-9]){2})(?=(?:[0-9]{0,12}[A-Z]){2})[A-Z0-9]{10,12}(?![A-Za-z0-9_-])"#
            + #"|(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:])"#,
    )

    public static func localIPv4(in text: String) -> [NSRange] {
        ipv4.matches(in: text, range: NSRange(text.startIndex..., in: text)).filter { match in
            let octets = (1 ... 4).compactMap { Range(match.range(at: $0), in: text).flatMap { Int(text[$0]) } }
            return octets.count == 4 && isLocal(octets)
        }.map(\.range)
    }

    public static func isLocalHost(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if name.isEmpty || name == "localhost" || name == "::1" || !name.contains(where: { $0 == "." || $0 == ":" }) {
            return true
        }
        if [".local", ".lan", ".home.arpa", ".localhost", ".internal"].contains(where: name.hasSuffix) {
            return true
        }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        if octets.count == 4, name.split(separator: ".", omittingEmptySubsequences: false).count == 4 {
            return octets[0] == 127 || isLocal(octets)
        }
        return matches(localIPv6, name)
    }

    public static func isOwnName(_ name: String) -> Bool {
        name.count >= 3 && !["localhost", "iphone", "ipad", "ipod", "ipod-touch"].contains(name.lowercased())
    }

    public static func ranges(ofWord word: String, in text: String) -> [NSRange] {
        let escaped = NSRegularExpression.escapedPattern(for: word)
        guard let expression = try? NSRegularExpression(pattern: #"(?i)(?<![\w-])"# + escaped + #"(?![\w-])"#) else { return [] }
        return ranges(expression, in: text)
    }

    public static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public static func ranges(_ expression: NSRegularExpression, in text: String) -> [NSRange] {
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }

    public static func currentHostName() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buffer, buffer.count) == 0 else { return nil }
        var name = String(cString: buffer)
        if name.lowercased().hasSuffix(".local") {
            name.removeLast(".local".count)
        }
        return name.isEmpty ? nil : name
    }

    private static func isLocal(_ octets: [Int]) -> Bool {
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return false }
        return switch (octets[0], octets[1]) {
        case (10, _), (192, 168), (169, 254), (172, 16 ... 31), (100, 64 ... 127): true
        default: false
        }
    }

    static func pattern(_ text: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: text)
    }
}
