import Foundation

/// Escapes all Unicode line breaks as `\n` for single-line journal entries (Foundation-only for standalone harness builds).
public enum LogText {
    public static func oneLine(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        var line = ""
        line.reserveCapacity(text.utf8.count)
        for character in text {
            if character.isNewline {
                line += "\\n"
            } else {
                line.append(character)
            }
        }
        return line
    }
}
