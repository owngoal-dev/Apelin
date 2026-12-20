import ApelinProtocol
import Foundation
import KWWKAI

/// Caches live WorkBuddy reasoning efforts per store id for 10 min so account lists need no extra fetch.
final class WorkBuddyEffortCache: @unchecked Sendable {
    static let shared = WorkBuddyEffortCache()
    private let lock = NSLock(), lifetime: TimeInterval = 10 * 60
    private var entries: [String: (efforts: [String: [AgentReasoningEffort]], at: Date)] = [:]

    func efforts(for storeID: String) -> [String: [AgentReasoningEffort]]? {
        lock.withLock { entries[storeID].flatMap { Date().timeIntervalSince($0.at) < lifetime ? $0.efforts : nil } }
    }

    func store(_ efforts: [String: [AgentReasoningEffort]], for storeID: String) {
        lock.withLock { entries[storeID] = (efforts, Date()) }
    }
}

enum ProviderModels {
    static let signInMethodExtra = "apelinSignInMethod"

    static func usesAPIKey(_ provider: AgentProvider, credentials: OAuthCredentials) -> Bool {
        if case let .string(method)? = credentials.extras[signInMethodExtra] {
            return method == AgentSignInMethod.apiKey.rawValue
        }
        return provider.signInMethod == .apiKey
    }

    static func isDeepSeek(_ credentials: OAuthCredentials) -> Bool {
        DeepSeekProvider.isOfficial(credentials)
    }

    /// DeepSeek's Anthropic endpoint accepts Claude aliases but runs DeepSeek models.
    private static func catalogKey(_ provider: AgentProvider, credentials: OAuthCredentials) -> String? {
        provider == .deepSeek || isDeepSeek(credentials) ? "deepseek" : providerDescriptor(forStoreId: provider.kind.storeID)?.catalogKey
    }

    struct CatalogSummary: Sendable {
        var models: [String]
        var reasoningEfforts: [String: [AgentReasoningEffort]]
        var serviceTiers: [String: [AgentServiceTier]]
    }

    static func catalogSummary(_ provider: AgentProvider, credentials: OAuthCredentials) -> CatalogSummary {
        let catalogModels = catalogKey(provider, credentials: credentials).map { ModelsCatalog.models(for: $0) } ?? []
        return CatalogSummary(
            models: list(catalogModels: catalogModels, credentials: credentials),
            reasoningEfforts: reasoningEfforts(provider, catalogModels: catalogModels),
            serviceTiers: serviceTiers(catalogModels: catalogModels),
        )
    }

    static func list(_ provider: AgentProvider, credentials: OAuthCredentials) -> [String] {
        let catalogModels = catalogKey(provider, credentials: credentials).map { ModelsCatalog.models(for: $0) } ?? []
        return list(catalogModels: catalogModels, credentials: credentials)
    }

    static func reasoningEfforts(_ provider: AgentProvider, credentials: OAuthCredentials) -> [String: [AgentReasoningEffort]] {
        let catalogModels = catalogKey(provider, credentials: credentials).map { ModelsCatalog.models(for: $0) } ?? []
        return reasoningEfforts(provider, catalogModels: catalogModels)
    }

    static func serviceTiers(_ provider: AgentProvider, credentials: OAuthCredentials) -> [String: [AgentServiceTier]] {
        let catalogModels = catalogKey(provider, credentials: credentials).map { ModelsCatalog.models(for: $0) } ?? []
        return serviceTiers(catalogModels: catalogModels)
    }

    private static func list(catalogModels: [Model], credentials: OAuthCredentials) -> [String] {
        var models = catalogModels.map(\.id)
        if case let .string(model)? = credentials.extras[AgentSignInField.defaultModel.rawValue], !model.isEmpty {
            models.removeAll { $0 == model }; models.insert(model, at: 0)
        }
        return models
    }

    private static func reasoningEfforts(_ provider: AgentProvider, catalogModels: [Model]) -> [String: [AgentReasoningEffort]] {
        let live = WorkBuddyEffortCache.shared.efforts(for: provider.storeID) ?? [:]
        guard !catalogModels.isEmpty else { return live }
        let bundled = Dictionary(uniqueKeysWithValues: catalogModels.filter(\.reasoning).map {
            ($0.id, supportedThinkingLevels($0).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) })
        })
        return bundled.merging(live) { _, latest in latest }
    }

    private static func serviceTiers(catalogModels: [Model]) -> [String: [AgentServiceTier]] {
        Dictionary(uniqueKeysWithValues: catalogModels.compactMap { model in
            let tiers = (model.compat?.serviceTiers ?? []).compactMap { AgentServiceTier(rawValue: $0.rawValue) }
            return tiers.isEmpty ? nil : (model.id, tiers)
        })
    }

    static func automaticLimits(_ provider: AgentProvider, credentials: OAuthCredentials, models: [String]) async -> [String: AgentModelLimits] {
        let manager = OAuthManager(source: DeliveredCredentialSource([provider.storeID: credentials]))
        var limits: [String: AgentModelLimits] = [:]
        for model in models where limits[model] == nil && !model.isEmpty && model.count <= 256 {
            if let resolved = try? await ProviderRegistration.resolve(storeID: provider.storeID, manager: manager, modelOverride: model) {
                limits[model] = AgentModelLimits.automatic(of: resolved.model)
            }
        }
        return limits
    }

    static func fetch(_ provider: AgentProvider, credentials: OAuthCredentials) async throws -> [String] {
        if let site = TraeSite.site(id: provider.storeID) {
            return await (try? TraeModels.fetch(site: site, credentials: credentials))?.map(\.id) ?? list(provider, credentials: credentials)
        }
        if provider == .raccoon {
            return await (try? RaccoonModels.fetch(credentials: credentials))?.map(\.id) ?? list(provider, credentials: credentials)
        }
        if let site = WorkBuddySite.site(id: provider.storeID) {
            if let live = try? await WorkBuddyModels.fetch(site: site, credentials: credentials), !live.isEmpty {
                var levels: [String: [AgentReasoningEffort]] = [:]
                for listing in live where levels[listing.model.id] == nil {
                    levels[listing.model.id] = supportedThinkingLevels(listing.model).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) }
                }
                WorkBuddyEffortCache.shared.store(levels, for: provider.storeID)
                return live.map(\.model.id)
            }
            return list(provider, credentials: credentials)
        }
        guard usesAPIKey(provider, credentials: credentials), let request = modelRequest(provider, credentials: credentials) else { return list(provider, credentials: credentials) }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200, data.count <= 4 * 1024 * 1024,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = (root["data"] ?? root["models"]) as? [[String: Any]] else { throw ApelinError(.unavailable, "The provider did not return a model list.") }
            let ids = models.compactMap { ($0["id"] ?? $0["name"]) as? String }.map { $0.hasPrefix("models/") ? String($0.dropFirst(7)) : $0 }.filter { !$0.isEmpty && $0.count <= 256 }
            return Array(Set(ids)).sorted()
        } catch is CancellationError { throw CancellationError() }
        catch { throw ApelinError(.unavailable, "Unable to fetch models. You can retry or add a model ID manually.") }
    }

    static func modelRequest(_ provider: AgentProvider, credentials: OAuthCredentials) -> URLRequest? {
        // OpenCode keys go only to opencode.ai regardless of any imported baseUrl.
        if let plan = OpenCodePlan.plan(id: provider.storeID) {
            guard let url = URL(string: plan.rootURL + "/v1/models") else { return nil }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
            return request
        }
        let configured: String? = if case let .string(value)? = credentials.extras[AgentSignInField.baseURL.rawValue] {
            value
        } else {
            nil
        }
        let defaultURL = provider.keyFields.first { $0.field == .baseURL }?.defaultValue ?? (provider == .openRouter ? "https://openrouter.ai/api/v1" : nil)
        guard let base = configured ?? defaultURL, var url = URLComponents(string: base) else { return nil }
        if url.host?.lowercased() == "api.deepseek.com" {
            url.path = "/models"
        } else if provider == .anthropic {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            url.path = ("/" + path + (path.hasSuffix("v1") ? "/models" : "/v1/models")).replacingOccurrences(of: "//", with: "/")
        } else if [.openAI, .openAICompatible, .openRouter, .deepSeek].contains(provider.kind) {
            var segments = url.path.split(separator: "/")
            if provider.kind == .openAICompatible, segments.last == "responses" {
                segments.removeLast()
            }
            let path = segments.joined(separator: "/")
            url.path = "/" + (path.isEmpty ? "v1" : path) + "/models"
        } else if provider == .google {
            url.path = "/v1beta/models"
        } else {
            return nil
        }
        guard let endpoint = url.url else { return nil }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        if provider == .anthropic, !isDeepSeek(credentials) {
            request.setValue(credentials.access, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if provider == .google {
            request.setValue(credentials.access, forHTTPHeaderField: "x-goog-api-key")
        } else {
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
