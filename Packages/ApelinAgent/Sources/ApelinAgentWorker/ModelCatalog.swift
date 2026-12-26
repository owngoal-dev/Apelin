import ApelinProtocol
import Foundation

/// Optional model override passed to `apelin_conversation_create` or `apelin_conversation_send`.
struct ModelSelectionRequest: Sendable, Equatable {
    var provider: String?
    var model: String?
    var reasoningEffort: String?
    var serviceTier: String?

    var isEmpty: Bool {
        provider == nil && model == nil && reasoningEffort == nil && serviceTier == nil
    }
}

/// Resolves enabled, signed-in models and strictly validates requested model selections without silent fallback.
enum ModelCatalog {
    static let customReasoningEfforts: [AgentReasoningEffort] = [.off, .low, .medium, .high]

    struct Entry: Sendable, Equatable {
        var provider: AgentProvider
        var account: String?
        var model: String
        var supportedEfforts: [AgentReasoningEffort]
        var supportedTiers: [AgentServiceTier]
        var limits: AgentModelLimits?
    }

    static func available(accounts: [AgentAccount], preferences: ModelCatalogPreferences.State?) -> [Entry] {
        var entries: [Entry] = []
        for account in accounts where account.signedIn {
            let providerState = preferences?.entry(for: account.provider)
            let models: [String]
            if preferences != nil {
                guard let enabled = providerState?.enabledModels, !enabled.isEmpty else { continue }
                if account.isAPIKeyAccount {
                    models = enabled
                } else {
                    let enabledSet = Set(enabled)
                    models = (account.models ?? []).filter { enabledSet.contains($0) }
                }
            } else {
                models = account.models ?? []
            }
            for model in models {
                let limits = providerState?.limits?[model]?.sanitized
                let efforts = supportedEfforts(for: model, in: account, providerState: providerState, limits: limits)
                let tiers = account.serviceTiers?[model] ?? []
                entries.append(Entry(
                    provider: account.provider,
                    account: account.account,
                    model: model,
                    supportedEfforts: efforts,
                    supportedTiers: tiers,
                    limits: limits,
                ))
            }
        }
        return entries
    }

    static func supportedEfforts(
        for model: String,
        in account: AgentAccount,
        providerState: ModelCatalogPreferences.ProviderState?,
        limits: AgentModelLimits?,
    ) -> [AgentReasoningEffort] {
        if limits?.reasoning == false {
            return []
        }
        let listed = providerState?.reasoningEfforts?[model] ?? account.reasoningEfforts?[model] ?? []
        let catalog = listed.contains { $0 != .off } ? listed.filter { $0 != .minimal } : []
        if !catalog.isEmpty {
            return catalog
        }
        return limits?.reasoning == true ? customReasoningEfforts : []
    }

    static func resolveForCreate(
        _ request: ModelSelectionRequest,
        current: SessionModelChoice.Choice,
        accounts: [AgentAccount],
        preferences: ModelCatalogPreferences.State?,
    ) throws -> SessionModelChoice.Choice {
        guard !request.isEmpty else { return current }
        let entries = available(accounts: accounts, preferences: preferences)

        if request.model == nil {
            if request.provider != nil {
                throw ToolArgumentError("Name model alongside provider; never guess which model to use.")
            }
            guard let currentProvider = current.provider, let currentModel = current.model else {
                throw ToolFailure(message: "This conversation has no explicit model recorded yet. Pass model (from apelin_model_list) to choose one.")
            }
            let matched = entries.first { $0.provider == currentProvider && $0.model == currentModel }
            let effort = try resolveEffort(request.reasoningEffort, entry: matched, fallback: current.reasoningEffort)
            let tier = try resolveTier(request.serviceTier, entry: matched, fallback: current.serviceTier)
            return SessionModelChoice.Choice(
                provider: currentProvider,
                model: currentModel,
                reasoningEffort: effort,
                serviceTier: tier,
                modelLimits: matched?.limits ?? current.modelLimits,
            )
        }

        let entry = try matchEntry(model: request.model!, provider: request.provider, in: entries)
        let sameAsCurrent = entry.provider == current.provider && entry.model == current.model
        let defaultEffort: AgentReasoningEffort? = if sameAsCurrent {
            current.reasoningEffort
        } else {
            [.high, .medium].first(where: entry.supportedEfforts.contains) ?? entry.supportedEfforts.last
        }
        let defaultTier: AgentServiceTier? = sameAsCurrent ? current.serviceTier : nil
        let effort = try resolveEffort(request.reasoningEffort, entry: entry, fallback: defaultEffort)
        let tier = try resolveTier(request.serviceTier, entry: entry, fallback: defaultTier)
        return SessionModelChoice.Choice(
            provider: entry.provider,
            model: entry.model,
            reasoningEffort: effort,
            serviceTier: tier,
            modelLimits: entry.limits,
        )
    }

    static func resolveForSend(
        _ request: ModelSelectionRequest,
        accounts: [AgentAccount],
        preferences: ModelCatalogPreferences.State?,
    ) throws -> SessionModelChoice.Choice? {
        guard !request.isEmpty else { return nil }
        guard let model = request.model else {
            throw ToolArgumentError("Name model when switching a conversation's model or effort/tier; never guess which model to use.")
        }
        let entries = available(accounts: accounts, preferences: preferences)
        let entry = try matchEntry(model: model, provider: request.provider, in: entries)
        let defaultEffort = [.high, .medium].first(where: entry.supportedEfforts.contains) ?? entry.supportedEfforts.last
        let effort = try resolveEffort(request.reasoningEffort, entry: entry, fallback: defaultEffort)
        let tier = try resolveTier(request.serviceTier, entry: entry, fallback: nil)
        return SessionModelChoice.Choice(
            provider: entry.provider,
            model: entry.model,
            reasoningEffort: effort,
            serviceTier: tier,
            modelLimits: entry.limits,
        )
    }

    private static func matchEntry(model rawModel: String, provider rawProvider: String?, in entries: [Entry]) throws -> Entry {
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw ToolArgumentError("model cannot be empty") }
        let parsedProvider: AgentProvider?
        if let rawProvider {
            let trimmed = rawProvider.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let provider = AgentProvider(rawValue: trimmed) else {
                throw ToolArgumentError("Unknown provider '\(trimmed)'. Call apelin_model_list to see available providers and models.")
            }
            parsedProvider = provider
        } else {
            parsedProvider = nil
        }

        let matches = entries.filter { entry in
            entry.model == model && (parsedProvider == nil || entry.provider == parsedProvider)
        }
        if matches.isEmpty {
            let target = parsedProvider.map { "\($0.rawValue)/\(model)" } ?? model
            throw ToolFailure(
                message: "Model '\(target)' is not available (not signed in or not enabled in Settings ▸ Models). Do not silently fall back to another model; pause and tell the user so they can enable it or pick another model. Call apelin_model_list to see what is available.",
            )
        }
        if matches.count > 1 {
            let providers = matches.map(\.provider.rawValue).joined(separator: ", ")
            throw ToolFailure(
                message: "Model '\(model)' is enabled on multiple providers (\(providers)). Pass provider to choose which one to use instead of guessing.",
            )
        }
        return matches[0]
    }

    private static func resolveEffort(_ raw: String?, entry: Entry?, fallback: AgentReasoningEffort?) throws -> AgentReasoningEffort? {
        guard let raw else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = AgentReasoningEffort(rawValue: trimmed) else {
            let valid = AgentReasoningEffort.allCases.filter { $0 != .minimal }.map(\.rawValue).joined(separator: ", ")
            throw ToolArgumentError("Unknown reasoning_effort '\(trimmed)'. Valid values: \(valid).")
        }
        guard let entry else { return parsed }
        guard !entry.supportedEfforts.isEmpty else {
            throw ToolFailure(message: "Model '\(entry.model)' on \(entry.provider.rawValue) does not expose configurable reasoning_effort levels.")
        }
        guard entry.supportedEfforts.contains(parsed) else {
            let supported = entry.supportedEfforts.map(\.rawValue).joined(separator: ", ")
            throw ToolFailure(message: "Model '\(entry.model)' on \(entry.provider.rawValue) does not support reasoning_effort '\(parsed.rawValue)'. Supported levels: \(supported).")
        }
        return parsed
    }

    private static func resolveTier(_ raw: String?, entry: Entry?, fallback: AgentServiceTier?) throws -> AgentServiceTier? {
        guard let raw else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = AgentServiceTier(rawValue: trimmed) else {
            let valid = AgentServiceTier.allCases.map(\.rawValue).joined(separator: ", ")
            throw ToolArgumentError("Unknown service_tier '\(trimmed)'. Valid values: \(valid).")
        }
        guard let entry else { return parsed }
        guard !entry.supportedTiers.isEmpty else {
            throw ToolFailure(message: "Model '\(entry.model)' on \(entry.provider.rawValue) does not support service_tier overrides.")
        }
        guard entry.supportedTiers.contains(parsed) else {
            let supported = entry.supportedTiers.map(\.rawValue).joined(separator: ", ")
            throw ToolFailure(message: "Model '\(entry.model)' on \(entry.provider.rawValue) does not support service_tier '\(parsed.rawValue)'. Supported tiers: \(supported).")
        }
        return parsed
    }
}
