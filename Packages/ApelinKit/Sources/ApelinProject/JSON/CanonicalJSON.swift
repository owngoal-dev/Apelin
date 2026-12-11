import CryptoKit
import Foundation

/// RFC 8785 (JCS) canonical JSON and SHA-256 digests for integer-only Apelin documents.
public enum CanonicalJSON {
    public static func data(_ value: JSONDocument) -> Data {
        Data(string(value).utf8)
    }

    public static func string(_ value: JSONDocument) -> String {
        JSONWriter.canonical(value)
    }

    public static func digest(_ value: JSONDocument) -> String {
        sha256Tag(data(value))
    }

    public static func sha256Tag(_ data: Data) -> String {
        "sha256:" + sha256Hex(data)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{8}": out += "\\b"
            case "\u{C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
