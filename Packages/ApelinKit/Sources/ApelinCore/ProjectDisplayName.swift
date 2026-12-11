import Foundation

public enum ProjectDisplayName {
    public static let maximumLength = 80

    public static func candidate(_ text: String) -> String? {
        let words = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        let value = String(words.prefix(8).joined(separator: " ").prefix(maximumLength)).trimmingCharacters(in: .whitespaces)
        return isValid(value) ? value : nil
    }

    public static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.count <= maximumLength
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}
