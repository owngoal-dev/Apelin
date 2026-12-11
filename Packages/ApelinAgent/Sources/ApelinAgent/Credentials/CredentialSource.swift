import Foundation
import KWWKAI

/// Provider credentials (`OAuthCredentialSource`): keychain or in-memory delivered store.
/// Never travels in argv, env, logs, or session files.
protocol CredentialSource: OAuthCredentialSource {
    func store(_ credentials: OAuthCredentials, for providerID: String) async throws
    func remove(_ providerID: String) async throws
}

enum CredentialProviderID {
    static let anthropicAPIKey = "anthropic-api-key"
    static let anthropicOAuth = "anthropic"
    static let openAICompatible = "openai-compatible"
    static let githubCopilot = "github-copilot"
    static let deepSeek = "deepseek-api-key"
    static let endpointNumbers = 2 ... 99

    static func openAICompatibleEndpoint(_ number: Int) -> String {
        "\(openAICompatible).\(number)"
    }

    static func endpointNumber(_ storeID: String) -> Int? {
        let prefix = openAICompatible + "."
        guard storeID.hasPrefix(prefix), let number = Int(storeID.dropFirst(prefix.count)),
              endpointNumbers.contains(number), openAICompatibleEndpoint(number) == storeID
        else { return nil }
        return number
    }

    static func isOpenAICompatible(_ storeID: String) -> Bool {
        storeID == openAICompatible || endpointNumber(storeID) != nil
    }
}

actor DeliveredCredentialSource: CredentialSource {
    private var entries: [String: OAuthCredentials]
    init(_ entries: [String: OAuthCredentials] = [:]) {
        self.entries = entries
    }

    func providerIds() -> [String] {
        entries.keys.sorted()
    }

    func credentials(for providerId: String) -> OAuthCredentials? {
        entries[providerId]
    }

    func store(_ credentials: OAuthCredentials, for providerID: String) {
        entries[providerID] = credentials
    }

    func remove(_ providerID: String) {
        entries.removeValue(forKey: providerID)
    }
}

/// Kimi device fingerprint stored in keychain credential extras (never `~/.kwwk/kimi-device-id`).
enum KimiIdentity {
    static let deviceIDExtra = "deviceId"

    static func identity(recordedIn credentials: OAuthCredentials?) -> KimiDeviceIdentity {
        if case let .string(recorded)? = credentials?.extras[deviceIDExtra], !recorded.isEmpty {
            return .host(deviceId: recorded)
        }
        return .host(deviceId: newDeviceID())
    }

    static func newDeviceID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func refreshers() -> [any OAuthProvider] {
        OAuthSubscriptions.refreshers(kimiIdentity: .host(deviceId: newDeviceID())) + [DevinOAuthProvider()]
    }
}
