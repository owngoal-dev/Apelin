import ApelinProtocol
import Foundation

extension Notification.Name {
    static let composerModelSelectionChanged = Notification.Name("wiki.qaq.apelin.composerModelSelectionChanged")
}

struct ComposerModelSelection: Codable, Equatable {
    var provider: AgentProvider
    var model: String
    var supportedEfforts: [AgentReasoningEffort]
    var supportedTiers: [AgentServiceTier]?

    var effort: AgentReasoningEffort? {
        ComposerModelPreferences.effort.flatMap { supportedEfforts.contains($0) ? $0 : nil }
            ?? [.high, .medium].first(where: supportedEfforts.contains) ?? supportedEfforts.last
    }

    var tier: AgentServiceTier? {
        ComposerModelPreferences.tier.flatMap { (supportedTiers ?? []).contains($0) ? $0 : nil }
    }

    var limits: AgentModelLimits? {
        ModelLimitsStore.limits(for: provider, model: model)
    }

    static let customReasoningEfforts: [AgentReasoningEffort] = [.off, .low, .medium, .high]

    /// The levels the provider lists for `model`, empty when it lists none to choose. Minimal is left out: kwwk
    /// lists it for every model whose provider says nothing of it, and many servers refuse it.
    static func catalogEfforts(for model: String, in account: AgentAccount, in defaults: UserDefaults = .standard) -> [AgentReasoningEffort] {
        let listed = LiveModelLevels.efforts(for: account.provider, model: model, in: defaults) ?? account.reasoningEfforts?[model] ?? []
        return listed.contains { $0 != .off } ? listed.filter { $0 != .minimal } : []
    }

    static func supportedEfforts(for model: String, in account: AgentAccount, limits: AgentModelLimits?, in defaults: UserDefaults = .standard) -> [AgentReasoningEffort] {
        if limits?.reasoning == false {
            return []
        }
        let catalog = catalogEfforts(for: model, in: account, in: defaults)
        if !catalog.isEmpty {
            return catalog
        }
        return limits?.reasoning == true ? customReasoningEfforts : []
    }

    static func selection(of model: String, in account: AgentAccount, in defaults: UserDefaults = .standard) -> Self {
        let limits = ModelLimitsStore.limits(for: account.provider, model: model, in: defaults)
        return Self(
            provider: account.provider,
            model: model,
            supportedEfforts: supportedEfforts(for: model, in: account, limits: limits, in: defaults),
            supportedTiers: account.serviceTiers?[model] ?? [],
        )
    }

    static func selection(provider: AgentProvider, model: String, in accounts: [AgentAccount]?, defaults: UserDefaults = .standard) -> Self {
        if let account = accounts?.first(where: { $0.provider == provider }) {
            return selection(of: model, in: account, in: defaults)
        }
        let limits = ModelLimitsStore.limits(for: provider, model: model, in: defaults)
        let listed = LiveModelLevels.efforts(for: provider, model: model, in: defaults) ?? []
        let catalog = listed.contains { $0 != .off } ? listed.filter { $0 != .minimal } : []
        let efforts: [AgentReasoningEffort] = if limits?.reasoning == false {
            []
        } else if !catalog.isEmpty {
            catalog
        } else {
            limits?.reasoning == true ? customReasoningEfforts : []
        }
        return Self(provider: provider, model: model, supportedEfforts: efforts, supportedTiers: [])
    }

    static var current: Self? {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } }
        set {
            ComposerModelPreferences.adoptLegacyPicks()
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
            NotificationCenter.default.post(name: .composerModelSelectionChanged, object: nil)
        }
    }

    static func forgetRetiredProvider(in defaults: UserDefaults = .standard) {
        struct Named: Decodable { var provider: String }
        guard let data = defaults.data(forKey: key),
              let named = try? JSONDecoder().decode(Named.self, from: data),
              AgentProvider.retired.contains(where: { $0.name == named.provider })
        else { return }
        ComposerModelPreferences.adoptLegacyPicks(in: defaults)
        defaults.removeObject(forKey: key)
    }

    fileprivate static let key = "composer.modelSelection"
}

enum ComposerModelPreferences {
    private static let effortKey = "composer.reasoningEffort"
    private static let tierKey = "composer.serviceTier"
    private static let standardTier = "standard"

    static var effort: AgentReasoningEffort? {
        get { UserDefaults.standard.string(forKey: effortKey).flatMap(AgentReasoningEffort.init(rawValue:)) ?? legacy(in: .standard)?.effort }
        set {
            UserDefaults.standard.set(newValue?.rawValue, forKey: effortKey)
            NotificationCenter.default.post(name: .composerModelSelectionChanged, object: nil)
        }
    }

    static var tier: AgentServiceTier? {
        get {
            guard let saved = UserDefaults.standard.string(forKey: tierKey) else { return legacy(in: .standard)?.tier }
            return AgentServiceTier(rawValue: saved)
        }
        set {
            UserDefaults.standard.set(newValue?.rawValue ?? standardTier, forKey: tierKey)
            NotificationCenter.default.post(name: .composerModelSelectionChanged, object: nil)
        }
    }

    private struct Legacy: Decodable {
        var effort: AgentReasoningEffort?
        var tier: AgentServiceTier?
    }

    private static func legacy(in defaults: UserDefaults) -> Legacy? {
        defaults.data(forKey: ComposerModelSelection.key).flatMap { try? JSONDecoder().decode(Legacy.self, from: $0) }
    }

    fileprivate static func adoptLegacyPicks(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: effortKey) == nil || defaults.object(forKey: tierKey) == nil,
              let legacy = legacy(in: defaults)
        else { return }
        if defaults.object(forKey: effortKey) == nil, let effort = legacy.effort {
            defaults.set(effort.rawValue, forKey: effortKey)
        }
        if defaults.object(forKey: tierKey) == nil {
            defaults.set(legacy.tier?.rawValue ?? standardTier, forKey: tierKey)
        }
    }
}
