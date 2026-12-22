import ApelinProtocol
import Foundation
import KWWKAI

/// Model selection for a session. Credentials live in `CredentialSource` keyed by kwwk store ID.
enum ProviderConfiguration: Sendable, Hashable, Codable {
    case anthropic(model: String, oauth: Bool = false)
    case openAICompatible(model: String)
    case githubCopilot(model: String)
    case stored(storeID: String, model: String?)
    case registered(Model)

    var storeID: String? {
        switch self {
        case let .anthropic(_, oauth): oauth ? CredentialProviderID.anthropicOAuth : CredentialProviderID.anthropicAPIKey
        case .openAICompatible: CredentialProviderID.openAICompatible
        case .githubCopilot: CredentialProviderID.githubCopilot
        case let .stored(storeID, _): storeID
        case .registered: nil
        }
    }

    var modelID: String? {
        switch self {
        case let .anthropic(model, _), let .openAICompatible(model), let .githubCopilot(model): model
        case let .stored(_, model): model
        case let .registered(model): model.id
        }
    }
}

enum ProviderResolutionError: Error, Equatable, LocalizedError {
    case missingCredentials(String)
    case unresolved(message: String, reason: ApelinError.Reason?)

    var errorDescription: String? {
        switch self {
        case let .missingCredentials(id): "No saved sign-in for \(id). Sign in again in Apelin."
        case let .unresolved(message, _): message
        }
    }
}

struct ResolvedProvider: Sendable {
    var model: Model
    var authResolver: (@Sendable (Model, String?) async throws -> ResolvedProviderAuth?)?
    var credentials: OAuthCredentials?
}

enum ProviderResolver {
    /// Bounds token exchange/renewal so an unresponsive provider does not stall open for kwwk's 5-minute default.
    static let exchangeWait: Duration = .seconds(20)

    static func resolve(_ configuration: ProviderConfiguration, credentials: any CredentialSource, network: NetworkPath = .system, wait: Duration = exchangeWait, roster: WorkBuddyRoster = .shared) async throws -> ResolvedProvider {
        let stored = try await storedCredentials(configuration, in: credentials)
        guard let storeID = configuration.storeID else {
            guard case let .registered(model) = configuration else { preconditionFailure("unreachable") }
            return ResolvedProvider(model: model, authResolver: nil)
        }
        // In-memory refreshers only; Kimi's identity avoids reading ~/.kwwk.
        let manager = OAuthManager(source: credentials, providers: KimiIdentity.refreshers())
        let modelID = configuration.modelID
        let resolved: ResolvedAuth?
        do {
            resolved = try await Deadline.within(wait) { try await ProviderRegistration.resolve(storeID: storeID, manager: manager, modelOverride: modelID) }
        } catch is Deadline.Exceeded {
            throw ProviderResolutionError.unresolved(message: "The model provider did not answer in time.", reason: network.isSatisfied() ? .timeout : .offline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProviderResolutionError.unresolved(message: ErrorDescription.localized(error.localizedDescription), reason: FailureReason.of(error, hasRoute: network.isSatisfied()))
        }
        guard let resolved else { throw ProviderResolutionError.missingCredentials(storeID) }
        var model = resolved.model
        if let site = WorkBuddySite.site(id: storeID), let fresh = try? await credentials.credentials(for: storeID),
           let live = await roster.model(model.id, site: site, credentials: fresh)
        {
            model = live
        }
        return ResolvedProvider(model: model, authResolver: resolved.authResolver, credentials: stored)
    }

    static func storedCredentials(_ configuration: ProviderConfiguration, in credentials: any CredentialSource) async throws -> OAuthCredentials? {
        guard let storeID = configuration.storeID else { return nil }
        guard let stored = try await credentials.credentials(for: storeID) else { throw ProviderResolutionError.missingCredentials(storeID) }
        return stored
    }
}

/// WorkBuddy's live models per sign-in, kept ten minutes. kwwk resolves a session against its bundled rows, which
/// give most of these models no levels, so the level picked in the composer would be dropped on the way out (#121).
final class WorkBuddyRoster: @unchecked Sendable {
    typealias Fetch = @Sendable (WorkBuddySite, OAuthCredentials) async throws -> [Model]

    static let shared = WorkBuddyRoster()
    static let lifetime: TimeInterval = 10 * 60
    /// A gate that does not answer leaves the bundled row rather than holding up the chat.
    static let wait: Duration = .seconds(5)

    private let lock = NSLock()
    private var entries: [String: (models: [Model], at: Date)] = [:]
    private let read: Fetch

    init(read: @escaping Fetch = { try await WorkBuddyModels.fetch(site: $0, credentials: $1).map(\.model) }) {
        self.read = read
    }

    /// The models a fetch read in the last ten minutes, without a request.
    func kept(for storeID: String) -> [Model]? {
        lock.withLock { entries[storeID].flatMap { Date().timeIntervalSince($0.at) < Self.lifetime ? $0.models : nil } }
    }

    func fetch(site: WorkBuddySite, credentials: OAuthCredentials) async throws -> [Model] {
        let models = try await read(site, credentials)
        if !models.isEmpty {
            lock.withLock { entries[site.id] = (models, Date()) }
        }
        return models
    }

    /// The live row of `id`, from the last list read when the gate does not answer now.
    func model(_ id: String, site: WorkBuddySite, credentials: OAuthCredentials) async -> Model? {
        var models = kept(for: site.id)
        if models == nil {
            models = try? await Deadline.within(Self.wait) { try await self.fetch(site: site, credentials: credentials) }
        }
        return (models ?? lock.withLock { entries[site.id]?.models })?.first { $0.id == id }
    }
}

/// Shared provider registration for account verification and sessions (adds DeepSeek & numbered OpenAI-compatible endpoints).
enum ProviderRegistration {
    static func resolve(storeID: String, manager: OAuthManager, modelOverride: String? = nil) async throws -> ResolvedAuth? {
        guard let credentials = try await manager.credentials(for: storeID) else { return nil }
        if storeID == CredentialProviderID.deepSeek {
            let id = modelOverride ?? DeepSeekProvider.extra("defaultModel", in: credentials) ?? DeepSeekProvider.defaultModel
            let base = DeepSeekProvider.extra("baseUrl", in: credentials) ?? DeepSeekProvider.baseURL
            let model = DeepSeekProvider.applyingCatalog(to: Model(id: id, api: "openai-completions", provider: "deepseek", baseURL: base))
            await APIRegistry.shared.register(OpenAICompletionsProvider(), scope: model.provider)
            return ResolvedAuth(model: model, modelLabel: "\(model.name) from DeepSeek", authResolver: { _, _ in ResolvedProviderAuth(token: credentials.access, scheme: .bearer) })
        }
        if CredentialProviderID.isOpenAICompatible(storeID), openAICompatibleAPI(in: credentials) == .responses {
            return try await registerOpenAICompatibleResponses(credentials: credentials, modelOverride: modelOverride)
        }
        let registered: ResolvedAuth? = if CredentialProviderID.endpointNumber(storeID) != nil {
            // Register numbered endpoints through kwwk's single openai-compatible slot; bind key below.
            try await registerStored(
                storeId: CredentialProviderID.openAICompatible,
                manager: OAuthManager(source: DeliveredCredentialSource([CredentialProviderID.openAICompatible: credentials])),
                modelOverride: modelOverride,
            )
        } else {
            try await registerStored(storeId: storeID, manager: manager, modelOverride: modelOverride)
        }
        guard let resolved = registered else { return nil }
        guard CredentialProviderID.isOpenAICompatible(storeID) else { return resolved }
        // Bind the key per resolution so concurrent verifications cannot clobber the shared transport's key.
        return ResolvedAuth(
            model: DeepSeekProvider.isOfficial(credentials) ? DeepSeekProvider.applyingCatalog(to: resolved.model) : resolved.model,
            modelLabel: resolved.modelLabel,
            authResolver: { _, _ in ResolvedProviderAuth(token: credentials.access, scheme: .bearer) },
            providerSlots: resolved.providerSlots,
            authResolvers: resolved.authResolvers,
        )
    }

    static func openAICompatibleAPI(in credentials: OAuthCredentials) -> AgentOpenAICompatibleAPI {
        guard let raw = DeepSeekProvider.extra(AgentSignInField.apiFormat.rawValue, in: credentials),
              let format = AgentOpenAICompatibleAPI(rawValue: raw)
        else { return .chatCompletions }
        return format
    }

    static func responsesURL(baseURL: String, fallback: URL) -> URL {
        var base = baseURL.isEmpty ? fallback.absoluteString : baseURL
        while base.hasSuffix("/") {
            base.removeLast()
        }
        let path = URLComponents(string: base)?.path ?? ""
        let lastSegment = path.split(separator: "/").last ?? ""
        if lastSegment == "responses" {
            return URL(string: base) ?? fallback.appendingPathComponent("v1/responses")
        }
        let alreadyVersioned = lastSegment.count > 1
            && lastSegment.first == "v"
            && lastSegment.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
        let target = alreadyVersioned ? "\(base)/responses" : "\(base)/v1/responses"
        return URL(string: target) ?? fallback.appendingPathComponent("v1/responses")
    }

    private static func registerOpenAICompatibleResponses(
        credentials: OAuthCredentials,
        modelOverride: String?,
    ) async throws -> ResolvedAuth {
        guard let baseURL = DeepSeekProvider.extra(AgentSignInField.baseURL.rawValue, in: credentials) else {
            throw AuthResolveError.unsupportedProvider("openai-compatible (missing baseUrl)")
        }
        guard let modelID = modelOverride ?? DeepSeekProvider.extra(AgentSignInField.defaultModel.rawValue, in: credentials),
              !modelID.isEmpty
        else {
            throw AuthResolveError.unsupportedProvider("openai-compatible (missing defaultModel)")
        }
        await APIRegistry.shared.register(
            OpenAIResponsesProvider(
                api: "openai-responses",
                webSocketClient: nil,
                urlBuilder: { model, _, fallback in
                    Self.responsesURL(baseURL: model.baseURL, fallback: fallback)
                },
            ),
            scope: CredentialProviderID.openAICompatible,
        )
        var compat = compatExtra(credentials, "compat") ?? ModelCompat()
        if compat.maxImagesPerRequest == nil {
            compat.maxImagesPerRequest = 90
        }
        let baseModel = Model(
            id: modelID,
            name: modelID,
            api: "openai-responses",
            provider: CredentialProviderID.openAICompatible,
            baseURL: baseURL,
            reasoning: boolExtra(credentials, "reasoning") ?? false,
            input: inputExtra(credentials) ?? [.text, .image],
            contextWindow: intExtra(credentials, "contextWindow") ?? 131_072,
            maxTokens: intExtra(credentials, "maxTokens") ?? 32000,
            compat: compat,
        )
        let model = DeepSeekProvider.isOfficial(credentials) ? DeepSeekProvider.applyingCatalog(to: baseModel) : baseModel
        return ResolvedAuth(
            model: model,
            modelLabel: "\(modelID) from \(baseURL)",
            authResolver: { _, _ in ResolvedProviderAuth(token: credentials.access, scheme: .bearer) },
        )
    }

    private static func boolExtra(_ credentials: OAuthCredentials, _ key: String) -> Bool? {
        guard case let .bool(value)? = credentials.extras[key] else { return nil }
        return value
    }

    private static func intExtra(_ credentials: OAuthCredentials, _ key: String) -> Int? {
        guard case let .int(value)? = credentials.extras[key], value > 0 else { return nil }
        return value
    }

    private static func inputExtra(_ credentials: OAuthCredentials) -> [InputModality]? {
        if case let .array(items)? = credentials.extras["input"] {
            let parsed = items.compactMap { item -> InputModality? in
                guard case let .string(raw) = item else { return nil }
                return InputModality(rawValue: raw)
            }
            return parsed.isEmpty ? [.text] : parsed
        }
        if let imageInput = boolExtra(credentials, "imageInput") {
            return imageInput ? [.text, .image] : [.text]
        }
        return nil
    }

    private static func compatExtra(_ credentials: OAuthCredentials, _ key: String) -> ModelCompat? {
        guard let raw = credentials.extras[key],
              let data = try? JSONEncoder().encode(raw)
        else { return nil }
        return try? JSONDecoder().decode(ModelCompat.self, from: data)
    }
}

enum DeepSeekProvider {
    static let baseURL = "https://api.deepseek.com"
    static let defaultModel = "deepseek-flash"

    static func isOfficial(_ credentials: OAuthCredentials) -> Bool {
        extra("baseUrl", in: credentials).flatMap { URLComponents(string: $0)?.host?.lowercased() } == "api.deepseek.com"
    }

    /// Inherits Flash catalog capabilities for documented aliases while preserving the original wire ID and transport fields.
    static func applyingCatalog(to original: Model) -> Model {
        let catalogID = ["deepseek-v4-flash", "deepseek-v4-flash-vision-exp"].contains(original.id) ? defaultModel : original.id
        guard var model = ModelsCatalog.model(provider: "deepseek", id: catalogID) else { return original }
        model.id = original.id
        model.api = original.api
        model.provider = original.provider
        model.baseURL = original.baseURL
        model.headers = original.headers
        return model
    }

    static func extra(_ key: String, in credentials: OAuthCredentials) -> String? {
        guard case let .string(value)? = credentials.extras[key], !value.isEmpty else { return nil }
        return value
    }
}
