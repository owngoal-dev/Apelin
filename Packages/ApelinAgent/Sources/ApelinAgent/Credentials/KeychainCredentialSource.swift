import Foundation
import KWWKAI
import Security

enum KeychainCredentialError: Error, Equatable, LocalizedError {
    case status(OSStatus), undecodable(String)

    var errorDescription: String? {
        switch self {
        case let .status(status): "keychain error \(status)"
        case let .undecodable(providerID): "Unable to read the saved sign-in for \(providerID). Sign in again."
        }
    }
}

/// Apelin-owned generic-password items under `wiki.qaq.apelin.agent` (this-device-only, unsynchronised).
struct KeychainCredentialSource: CredentialSource {
    static let service = "wiki.qaq.apelin.agent"
    let accessGroup: String?

    init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    func providerIds() async -> [String] {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    func credentials(for providerId: String) async throws -> OAuthCredentials? {
        var query = itemQuery(providerId)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else { throw KeychainCredentialError.status(status) }
        guard let data = result as? Data, let credentials = try? JSONDecoder().decode(OAuthCredentials.self, from: data) else { throw KeychainCredentialError.undecodable(providerId) }
        return credentials
    }

    func store(_ credentials: OAuthCredentials, for providerID: String) async throws {
        let update = try writeAttributes(JSONEncoder().encode(credentials))
        let status = SecItemUpdate(itemQuery(providerID) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess {
            return
        }
        guard status == errSecItemNotFound else { throw KeychainCredentialError.status(status) }
        let added = SecItemAdd(itemQuery(providerID).merging(update) { _, new in new } as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainCredentialError.status(added) }
    }

    func remove(_ providerID: String) async throws {
        let status = SecItemDelete(itemQuery(providerID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainCredentialError.status(status) }
    }

    func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any, kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    func writeAttributes(_ data: Data) -> [String: Any] {
        [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    }

    func itemQuery(_ providerID: String) -> [String: Any] {
        var query = baseQuery(); query[kSecAttrAccount as String] = providerID; return query
    }
}
