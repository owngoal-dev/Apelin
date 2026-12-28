import ApelinProtocol
import Foundation
import KWWKAI

extension AgentProvider {
    static let signInOrder: [AgentProvider] = {
        let order: [AgentProvider] = [
            .openAICodex, .anthropicOAuth, .githubCopilot, .cursor,
            .workBuddyAI, .workBuddy, .trae, .traeIntl, .raccoon, .kimiCoding, .kimiCodingGlobal, .xai, .googleAIUltra, .openRouter,
            .zai, .zaiCodingCN, .qoder, .qoderCN, .kiro, .devin,
            .openAI, .deepSeek, .fireworksNexus, .openCodeGo, .openCodeZen, .google, .anthropic, .openAICompatible,
        ]
        return order + allCases.filter { !order.contains($0) }
    }()

    var storeID: String {
        switch self {
        case .githubCopilot: CredentialProviderID.githubCopilot
        case .anthropicOAuth: CredentialProviderID.anthropicOAuth
        case .anthropic: CredentialProviderID.anthropicAPIKey
        case .openAICompatible: CredentialProviderID.openAICompatible
        case let .openAICompatibleEndpoint(number): CredentialProviderID.openAICompatibleEndpoint(number)
        case .openAICodex: "openai-codex"
        case .cursor: "cursor"
        case .devin: "devin"
        case .kiro: "kiro"
        case .qoder: QoderSite.global.id
        case .qoderCN: QoderSite.cn.id
        case .workBuddy: WorkBuddySite.china.id
        case .workBuddyAI: WorkBuddySite.international.id
        case .trae: TraeSite.china.id
        case .traeIntl: TraeSite.international.id
        case .raccoon: RaccoonOAuth.providerId
        case .kimiCoding: KimiSite.china.id
        case .kimiCodingGlobal: KimiSite.global.id
        case .xai: "xai"
        case .googleAIUltra: GoogleAiUltraOAuth.providerId
        case .zai: ZaiSite.global.id
        case .zaiCodingCN: ZaiSite.china.id
        case .openRouter: "openrouter"
        case .openAI: "openai-api-key"
        case .google: "google-api-key"
        case .deepSeek: CredentialProviderID.deepSeek
        case .fireworksNexus: FireworksNexus.providerId
        case .openCodeGo: OpenCodePlan.go.id
        case .openCodeZen: OpenCodePlan.zen.id
        }
    }

    var signInMethod: AgentSignInMethod {
        switch self {
        case .githubCopilot, .kimiCoding, .kimiCodingGlobal, .xai: .deviceCode
        case .anthropicOAuth, .openAICodex, .cursor, .devin, .kiro, .qoder, .qoderCN, .workBuddy, .workBuddyAI,
             .googleAIUltra, .zai, .zaiCodingCN, .openRouter, .trae, .traeIntl, .raccoon: .browser
        case .anthropic, .openAICompatible, .openAICompatibleEndpoint, .openAI, .google, .deepSeek, .fireworksNexus,
             .openCodeGo, .openCodeZen: .apiKey
        }
    }

    var signInMethods: [AgentSignInMethod] {
        signInMethod != .apiKey && SignInKeyForms.fields(for: self) != nil ? [signInMethod, .apiKey] : [signInMethod]
    }

    var keyFields: [KeyField] {
        SignInKeyForms.fields(for: self) ?? []
    }
}

struct KeyField: Sendable, Equatable {
    var field: AgentSignInField
    var required: Bool
    var defaultValue, placeholder: String?
    var secure: Bool {
        field == .apiKey
    }
}

/// Mirror of KWWKCli's `.apiKey` login forms plus Apelin's DeepSeek form (KWWKCli is an executable target).
enum SignInKeyForms {
    struct Form: Sendable {
        var provider: AgentProvider
        var fields: [KeyField]
    }

    static let all: [Form] = [
        Form(provider: .anthropic, fields: [KeyField(field: .apiKey, required: true, placeholder: "sk-ant-api03-…"), KeyField(field: .baseURL, required: false, defaultValue: "https://api.anthropic.com")]),
        Form(provider: .openAI, fields: [KeyField(field: .apiKey, required: true, placeholder: "sk-proj-…"), KeyField(field: .baseURL, required: false, defaultValue: "https://api.openai.com")]),
        Form(provider: .google, fields: [KeyField(field: .apiKey, required: true, placeholder: "AIza…"), KeyField(field: .baseURL, required: false, defaultValue: "https://generativelanguage.googleapis.com")]),
        Form(provider: .deepSeek, fields: [KeyField(field: .apiKey, required: true, placeholder: "sk-…"), KeyField(field: .baseURL, required: false, defaultValue: DeepSeekProvider.baseURL)]),
        Form(provider: .fireworksNexus, fields: [KeyField(field: .apiKey, required: true, placeholder: "fw_…"), KeyField(field: .defaultModel, required: false, placeholder: FireworksNexus.defaultModelId)]),
        Form(provider: .openCodeGo, fields: [KeyField(field: .apiKey, required: true, placeholder: "oc_sk_…"), KeyField(field: .defaultModel, required: false, placeholder: "glm-5.3")]),
        Form(provider: .openCodeZen, fields: [KeyField(field: .apiKey, required: true, placeholder: "oc_sk_…"), KeyField(field: .defaultModel, required: false, placeholder: "claude-sonnet-5")]),
        Form(provider: .openRouter, fields: [KeyField(field: .apiKey, required: true, placeholder: "sk-or-v1-…"), KeyField(field: .defaultModel, required: false, placeholder: "anthropic/claude-sonnet-5")]),
        Form(provider: .openAICompatible, fields: [
            KeyField(field: .apiKey, required: true),
            KeyField(field: .baseURL, required: true, placeholder: "https://…"),
            KeyField(field: .defaultModel, required: true),
            KeyField(field: .apiFormat, required: false, defaultValue: AgentOpenAICompatibleAPI.chatCompletions.rawValue),
        ]),
    ]

    static func fields(for provider: AgentProvider) -> [KeyField]? {
        all.first { $0.provider == provider.kind }?.fields
    }
}

struct SignInOptions: Sendable, Equatable { var kimiIdentity: KimiDeviceIdentity? }

typealias SignInLogin = @Sendable (AgentProvider, OAuthLogin.Callbacks, SignInOptions) async throws -> OAuthCredentials

enum KWWKSignIn {
    static let login: SignInLogin = { provider, callbacks, options in
        try await OAuthSubscriptions.login(providerId: provider.storeID, callbacks: callbacks, kimiIdentity: options.kimiIdentity)
    }

    /// Posts Copilot's chat-policy endpoint; unlike kwwk's CLI helper, surfaces refusal so Settings never saves an unenabled model.
    static func enableCopilotModels(_ credentials: OAuthCredentials, models: [String]) async throws {
        var baseURL = URL(string: "https://api.individual.githubcopilot.com")!
        if case let .string(endpoint)? = credentials.extras["endpoint"], let url = URL(string: endpoint) {
            baseURL = url
        }
        for model in models {
            let url = baseURL.appendingPathComponent("models").appendingPathComponent(model).appendingPathComponent("policy")
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"state":"enabled"}"#.utf8)
            request.allHTTPHeaderFields = [
                "content-type": "application/json", "authorization": "Bearer \(credentials.access)",
                "editor-version": "vscode/1.107.0", "editor-plugin-version": "copilot-chat/0.35.0",
                "user-agent": "GitHubCopilotChat/0.35.0", "copilot-integration-id": "vscode-chat",
                "openai-intent": "chat-policy", "x-interaction-type": "chat-policy",
            ]
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, (200 ..< 300).contains(response.statusCode) else {
                throw ApelinError(.unavailable, "The Copilot account did not allow this model to be enabled.")
            }
        }
    }
}
