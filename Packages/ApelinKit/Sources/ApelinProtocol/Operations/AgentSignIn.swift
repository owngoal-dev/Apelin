import Foundation

public struct AgentCredentialImportRequest: OperationRequest {
    public typealias Response = AgentCredentialImportResponse
    public static let operation = AppOperation.agentCredentialImport
    public init() {}
}

public struct AgentCredentialImportResponse: Codable, Sendable, Equatable {
    public var stored: [String]
    public var rejected: [String]
    public var available: [String]

    public init(stored: [String] = [], rejected: [String] = [], available: [String] = []) {
        self.stored = stored; self.rejected = rejected; self.available = available
    }
}

public enum AgentSignInMethod: String, Codable, Sendable { case deviceCode, browser, apiKey }

public enum AgentOpenAICompatibleAPI: String, Codable, Sendable, CaseIterable {
    case chatCompletions
    case responses
}

public enum AgentSignInField: String, Codable, Sendable, CaseIterable {
    case apiKey
    case baseURL = "baseUrl"
    case defaultModel, callbackURL, apiFormat
}

public struct AgentAccount: Codable, Sendable, Equatable {
    public var provider: AgentProvider
    public var method: AgentSignInMethod
    public var alternativeMethods: [AgentSignInMethod]?
    public var signedIn: Bool
    public var account: String?
    public var expiresAt: Date?
    public var models: [String]?
    public var usesAPIKey: Bool?
    public var reasoningEfforts: [String: [AgentReasoningEffort]]?
    public var serviceTiers: [String: [AgentServiceTier]]?
    public var isAPIKeyAccount: Bool {
        usesAPIKey ?? (method == .apiKey)
    }

    public init(
        provider: AgentProvider, method: AgentSignInMethod, alternativeMethods: [AgentSignInMethod]? = nil,
        signedIn: Bool, account: String? = nil, expiresAt: Date? = nil, models: [String]? = nil,
        usesAPIKey: Bool? = nil, reasoningEfforts: [String: [AgentReasoningEffort]]? = nil,
        serviceTiers: [String: [AgentServiceTier]]? = nil,
    ) {
        self.provider = provider; self.method = method; self.alternativeMethods = alternativeMethods
        self.signedIn = signedIn; self.account = account; self.expiresAt = expiresAt; self.models = models
        self.usesAPIKey = usesAPIKey; self.reasoningEfforts = reasoningEfforts; self.serviceTiers = serviceTiers
    }
}

public struct AgentAccountListRequest: OperationRequest {
    public typealias Response = AgentAccountListResponse
    public static let operation = AppOperation.agentAccountList
    public init() {}
}

public struct AgentAccountListResponse: Codable, Sendable, Equatable {
    public var accounts: [AgentAccount]
    public init(accounts: [AgentAccount] = []) {
        self.accounts = accounts
    }
}

public struct AgentAPIConfigurationRequest: OperationRequest {
    public typealias Response = AgentAPIConfigurationResponse
    public static let operation = AppOperation.agentAPIConfiguration
    public var provider: AgentProvider
    public init(provider: AgentProvider) {
        self.provider = provider
    }
}

public struct AgentAPIConfigurationResponse: Codable, Sendable {
    public var values: [String: String]
    public init(values: [String: String]) {
        self.values = values
    }
}

public struct AgentModelListRequest: OperationRequest {
    public typealias Response = AgentModelListResponse
    public static let operation = AppOperation.agentModelList
    public static let maximumLimitsAsked = 256
    public var provider: AgentProvider
    public var limitsFor: [String]?
    public init(provider: AgentProvider, limitsFor: [String]? = nil) {
        self.provider = provider; self.limitsFor = limitsFor
    }
}

public struct AgentModelListResponse: Codable, Sendable {
    public var models: [String]
    public var limits: [String: AgentModelLimits]?
    /// The levels of each model in a roster read live from the account, empty for a model that offers none;
    /// nil when `models` is the bundled list or an API key's.
    public var reasoningEfforts: [String: [AgentReasoningEffort]]?
    public init(models: [String], limits: [String: AgentModelLimits]? = nil, reasoningEfforts: [String: [AgentReasoningEffort]]? = nil) {
        self.models = models; self.limits = limits; self.reasoningEfforts = reasoningEfforts
    }
}

public struct AgentModelActivateRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.agentModelActivate
    public var provider: AgentProvider
    public var models: [String]
    public init(provider: AgentProvider, models: [String]) {
        self.provider = provider; self.models = models
    }
}

public struct AgentSignInRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.agentSignIn
    public static let timeoutSeconds = 15 * 60
    public var provider: AgentProvider
    public var method: AgentSignInMethod?
    public init(provider: AgentProvider, method: AgentSignInMethod? = nil) {
        self.provider = provider; self.method = method
    }
}

public struct AgentSignInRespondRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentSignInRespond
    public var taskID: TaskID
    public var values: [String: String]
    public var verifyModel: Bool?

    public init(taskID: TaskID, values: [String: String], verifyModel: Bool? = nil) {
        self.taskID = taskID; self.values = values; self.verifyModel = verifyModel
    }

    public init(taskID: TaskID, fields: [AgentSignInField: String], verifyModel: Bool? = nil) {
        self.init(taskID: taskID, values: Dictionary(uniqueKeysWithValues: fields.map { ($0.key.rawValue, $0.value) }), verifyModel: verifyModel)
    }
}

public enum AgentSignInCancelTag: TaskOperationTag { public static let operation = AppOperation.agentSignInCancel }
public typealias AgentSignInCancelRequest = TaskCancel<AgentSignInCancelTag>

public struct AgentSignOutRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentSignOut
    public var provider: AgentProvider
    public init(provider: AgentProvider) {
        self.provider = provider
    }
}

public extension ApelinService {
    func agentAccountList() async throws -> AgentAccountListResponse {
        try await send(AgentAccountListRequest())
    }

    func agentAPIConfiguration(provider: AgentProvider) async throws -> AgentAPIConfigurationResponse {
        try await send(AgentAPIConfigurationRequest(provider: provider))
    }

    func agentModelList(provider: AgentProvider, limitsFor: [String]? = nil) async throws -> AgentModelListResponse {
        try await send(AgentModelListRequest(provider: provider, limitsFor: limitsFor))
    }

    func agentModelActivate(provider: AgentProvider, models: [String]) async throws -> TaskHandle {
        try await send(AgentModelActivateRequest(provider: provider, models: models))
    }

    func agentSignIn(provider: AgentProvider, method: AgentSignInMethod? = nil) async throws -> TaskHandle {
        try await send(AgentSignInRequest(provider: provider, method: method))
    }

    func agentSignInRespond(taskID: TaskID, fields: [AgentSignInField: String], verifyModel: Bool? = nil) async throws {
        _ = try await send(AgentSignInRespondRequest(taskID: taskID, fields: fields, verifyModel: verifyModel))
    }

    func agentSignInCancel(taskID: TaskID) async throws {
        _ = try await send(AgentSignInCancelRequest(taskID: taskID))
    }

    func agentSignOut(provider: AgentProvider) async throws {
        _ = try await send(AgentSignOutRequest(provider: provider))
    }
}
