import ApelinProtocol
import Foundation

/// Sidebar metadata for one conversation.
struct ChatSummary: Hashable, Codable, Sendable {
    var id = UUID()
    var title: String
    /// Updated only by reader-initiated chat creation or sends (serialized as `updated`).
    var lastInteraction: Date
    var projectName: String?
    var isPinned = false
    var isWorking = false
    var isUnread = false
    /// When true, agent-suggested titles no longer overwrite `title`.
    var isNamedByReader: Bool?
    var modelProvider: AgentProvider?
    var modelName: String?

    static func untitled(lastInteraction: Date, projectName: String?) -> ChatSummary {
        ChatSummary(title: "", lastInteraction: lastInteraction, projectName: projectName)
    }

    var isUntitled: Bool {
        title.isEmpty
    }

    var displayTitle: String {
        isUntitled ? String(localized: "New Chat") : title
    }

    @discardableResult
    mutating func rename(to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        title = trimmed
        isNamedByReader = true
        return true
    }

    mutating func suggestTitle(_ suggestion: String) {
        guard isNamedByReader != true, !suggestion.isEmpty else { return }
        title = suggestion
    }

    mutating func nameAfterFirstMessage(text: String, attachmentName: String?) {
        guard isUntitled else { return }
        suggestTitle(String((text.isEmpty ? attachmentName ?? "" : text).prefix(80)))
    }
}

extension ChatSummary {
    private enum CodingKeys: String, CodingKey {
        case id, title, projectName, isPinned, isWorking, isUnread, isNamedByReader, modelProvider, modelName
        case lastInteraction = "updated"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        lastInteraction = try c.decode(Date.self, forKey: .lastInteraction)
        projectName = try c.decodeIfPresent(String.self, forKey: .projectName)
        isPinned = try c.decode(Bool.self, forKey: .isPinned)
        isWorking = try c.decode(Bool.self, forKey: .isWorking)
        isUnread = try c.decodeIfPresent(Bool.self, forKey: .isUnread) ?? false
        isNamedByReader = try c.decodeIfPresent(Bool.self, forKey: .isNamedByReader)
        modelProvider = try c.decodeIfPresent(AgentProvider.self, forKey: .modelProvider)
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
        // Migrate legacy localized "New Chat" placeholders to empty untitled strings.
        if isNamedByReader != true, Self.savedPlaceholders.contains(title) {
            title = ""
        }
    }

    private static let savedPlaceholders = placeholderTitles(in: .main)

    static func placeholderTitles(in bundle: Bundle) -> Set<String> {
        let key = "New Chat"
        return Set([key] + bundle.localizations.compactMap {
            bundle.path(forResource: $0, ofType: "lproj").flatMap(Bundle.init(path:))?.localizedString(forKey: key, value: key, table: nil)
        })
    }
}
