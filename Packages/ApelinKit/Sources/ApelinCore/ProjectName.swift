public enum ProjectName {
    public enum Problem: String, Codable, Sendable, Equatable {
        case empty, tooLong, containsSlash, containsNUL, containsControlCharacter, dotName, leadingDot

        public var reason: String {
            switch self {
            case .empty: "Enter a project name."
            case .tooLong: "The project name is too long. Use a shorter name."
            case .containsSlash: "The project name cannot contain “/”."
            case .leadingDot, .dotName: "The project name cannot start with a dot."
            case .containsNUL, .containsControlCharacter: "The project name contains a character that is not allowed."
            }
        }
    }

    public static let maximumLength = 255

    public static func validate(_ name: String) -> Problem? {
        if name.isEmpty {
            return .empty
        }
        if name.utf8.contains(0) {
            return .containsNUL
        }
        if name.utf8.count > maximumLength {
            return .tooLong
        }
        if name.contains("/") {
            return .containsSlash
        }
        if name == "." || name == ".." {
            return .dotName
        }
        if name.hasPrefix(".") {
            return .leadingDot
        }
        if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return .containsControlCharacter
        }
        return nil
    }
}
