import ApelinProtocol
import Foundation

/// Per-model context window / max output overrides for API-key accounts (#68).
enum ModelLimitsStore {
    private static let contextWindowKey = "contextWindow"
    private static let maxOutputKey = "maxOutputTokens"
    private static func key(_ provider: AgentProvider) -> String {
        "modelLimits.\(provider.rawValue)"
    }

    static func limits(for provider: AgentProvider, model: String) -> AgentModelLimits? {
        guard let entry = UserDefaults.standard.dictionary(forKey: key(provider))?[model] as? [String: Any] else { return nil }
        let limits = AgentModelLimits(contextWindow: entry[contextWindowKey] as? Int, maxOutputTokens: entry[maxOutputKey] as? Int)
        return limits.isAutomatic ? nil : limits
    }

    static func save(_ limits: AgentModelLimits?, for provider: AgentProvider, model: String) {
        let defaults = UserDefaults.standard
        if let unreadable = defaults.object(forKey: key(provider)), !(unreadable is [String: Any]) {
            defaults.set(unreadable, forKey: key(provider) + ".unreadable")
        }
        var entries = defaults.dictionary(forKey: key(provider)) ?? [:]
        if let limits, !limits.isAutomatic {
            var entry: [String: Int] = [:]
            entry[contextWindowKey] = limits.contextWindow
            entry[maxOutputKey] = limits.maxOutputTokens
            entries[model] = entry
        } else {
            entries[model] = nil
        }
        defaults.set(entries.isEmpty ? nil : entries, forKey: key(provider))
    }

    static func remove(forName name: String, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: "modelLimits.\(name)")
        defaults.removeObject(forKey: "modelLimits.\(name).unreadable")
    }
}
