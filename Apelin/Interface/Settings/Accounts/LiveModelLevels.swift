import ApelinProtocol
import Foundation

/// Thinking levels read from a sign-in's own model list, kept so the pickers need no request (#121).
/// They replace the bundled ones, which name no level for most WorkBuddy models.
enum LiveModelLevels {
    private static let effortsKey = "efforts"
    private static let readAtKey = "readAt"
    private static let lifetime: TimeInterval = 24 * 60 * 60
    private static func key(_ name: String) -> String {
        "liveModelLevels.\(name)"
    }

    /// The levels last read for `model`, empty when it offers none; nil when the list was not read or lacks it.
    static func efforts(for provider: AgentProvider, model: String, in defaults: UserDefaults = .standard) -> [AgentReasoningEffort]? {
        let efforts = defaults.dictionary(forKey: key(provider.rawValue))?[effortsKey] as? [String: [String]]
        return efforts?[model]?.compactMap(AgentReasoningEffort.init(rawValue:))
    }

    static func save(_ efforts: [String: [AgentReasoningEffort]], for provider: AgentProvider, in defaults: UserDefaults = .standard) {
        let key = key(provider.rawValue), names = efforts.mapValues { $0.map(\.rawValue) }
        let changed = defaults.dictionary(forKey: key)?[effortsKey] as? [String: [String]] != names
        defaults.set([effortsKey: names, readAtKey: Date()] as [String: Any], forKey: key)
        if changed {
            NotificationCenter.default.post(name: ModelLimitsStore.didChangeNotification, object: nil)
        }
    }

    /// Whether the levels are worth a request of their own: only WorkBuddy's list tells more than the bundled one.
    static func needsReading(for provider: AgentProvider, in defaults: UserDefaults = .standard) -> Bool {
        guard [.workBuddy, .workBuddyAI].contains(provider) else { return false }
        guard let readAt = defaults.dictionary(forKey: key(provider.rawValue))?[readAtKey] as? Date else { return true }
        return abs(readAt.timeIntervalSinceNow) > lifetime
    }

    static func remove(forName name: String, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(name))
    }
}
