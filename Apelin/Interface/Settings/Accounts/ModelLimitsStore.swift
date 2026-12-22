import ApelinProtocol
import Foundation

/// Per-model context window, max output, reasoning, and image overrides (#68, #91, #121).
enum ModelLimitsStore {
    static let didChangeNotification = Notification.Name("wiki.qaq.apelin.modelLimitsDidChange")

    private static let contextWindowKey = "contextWindow"
    private static let maxOutputKey = "maxOutputTokens"
    private static let reasoningKey = "reasoning"
    private static let imagesKey = "images"
    private static func key(_ provider: AgentProvider) -> String {
        "modelLimits.\(provider.rawValue)"
    }

    static func limits(for provider: AgentProvider, model: String, in defaults: UserDefaults = .standard) -> AgentModelLimits? {
        guard let entry = defaults.dictionary(forKey: key(provider))?[model] as? [String: Any] else { return nil }
        let limits = AgentModelLimits(
            contextWindow: entry[contextWindowKey] as? Int,
            maxOutputTokens: entry[maxOutputKey] as? Int,
            reasoning: entry[reasoningKey] as? Bool,
            images: entry[imagesKey] as? Bool,
        )
        return limits.isAutomatic ? nil : limits
    }

    static func save(_ limits: AgentModelLimits?, for provider: AgentProvider, model: String, in defaults: UserDefaults = .standard) {
        if let unreadable = defaults.object(forKey: key(provider)), !(unreadable is [String: Any]) {
            defaults.set(unreadable, forKey: key(provider) + ".unreadable")
        }
        var entries = defaults.dictionary(forKey: key(provider)) ?? [:]
        if let limits, !limits.isAutomatic {
            var entry: [String: Any] = [:]
            if let contextWindow = limits.contextWindow {
                entry[contextWindowKey] = contextWindow
            }
            if let maxOutputTokens = limits.maxOutputTokens {
                entry[maxOutputKey] = maxOutputTokens
            }
            if let reasoning = limits.reasoning {
                entry[reasoningKey] = reasoning
            }
            if let images = limits.images {
                entry[imagesKey] = images
            }
            entries[model] = entry
        } else {
            entries[model] = nil
        }
        defaults.set(entries.isEmpty ? nil : entries, forKey: key(provider))
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func remove(forName name: String, in defaults: UserDefaults = .standard) {
        let primary = "modelLimits.\(name)"
        let unreadable = primary + ".unreadable"
        let hadValue = defaults.object(forKey: primary) != nil || defaults.object(forKey: unreadable) != nil
        defaults.removeObject(forKey: primary)
        defaults.removeObject(forKey: unreadable)
        if hadValue {
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }
}
