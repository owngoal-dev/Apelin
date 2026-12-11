import ApelinCore
import ApelinGit
import ApelinProtocol
import Foundation
import Security

/// Per-host HTTPS git credentials keyed by `GitCredentialHost.key` (lowercased host, optional `:port`).
public protocol GitCredentialStore: Sendable {
    func summaries() throws -> [GitCredentialSummary]
    func credential(forHost host: String) throws -> GitCredential?
    func save(_ credential: GitCredential, forHost host: String) throws
    func remove(host: String) throws
}

/// Keychain-backed store (`wiki.qaq.apelin.git`, device-only, readable after first unlock).
public struct KeychainGitCredentialStore: GitCredentialStore {
    public static let service = "wiki.qaq.apelin.git"
    public static let accessGroup = "wiki.qaq.apelin.git"

    public init() {}

    public func summaries() throws -> [GitCredentialSummary] {
        guard let raw = try copyMatching(baseQuery(), returnKey: kSecReturnAttributes, limit: kSecMatchLimitAll) else { return [] }
        guard let items = raw as? [[String: Any]] else { throw Self.failure(errSecSuccess) }
        let hosts = items.compactMap { $0[kSecAttrAccount as String] as? String }
        // Skip unreadable entries individually (issue #33); only keychain-level failures propagate.
        return try hosts.sorted().compactMap { host in
            do {
                // persisted-read: caught per item below; only the keychain's own failure goes on
                return try credential(forHost: host).map { GitCredentialSummary(host: host, username: $0.username) }
            } catch let error as ApelinError where error.code != .unavailable {
                return nil
            }
        }
    }

    public func credential(forHost host: String) throws -> GitCredential? {
        guard let raw = try copyMatching(itemQuery(host), returnKey: kSecReturnData, limit: kSecMatchLimitOne) else { return nil }
        guard let data = raw as? Data else { throw Self.failure(errSecSuccess) }
        guard let item = try? JSONDecoder().decode(Item.self, from: data) else {
            throw ApelinError(.internal, "The saved credential for \(host) could not be read. Save it again.")
        }
        return GitCredential(username: item.username, token: item.token)
    }

    private func copyMatching(_ base: [String: Any], returnKey: CFString, limit: CFString) throws -> CFTypeRef? {
        var query = base
        query[returnKey as String] = true
        query[kSecMatchLimit as String] = limit
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess else { throw Self.failure(status) }
        return result
    }

    public func save(_ credential: GitCredential, forHost host: String) throws {
        let data = try JSONEncoder().encode(Item(username: credential.username, token: credential.token))
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(itemQuery(host) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess {
            return
        }
        guard status == errSecItemNotFound else { throw Self.failure(status) }
        var add = itemQuery(host)
        add.merge(update) { _, new in new }
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.failure(added) }
    }

    public func remove(host: String) throws {
        let status = SecItemDelete(itemQuery(host) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure(status) }
    }

    private struct Item: Codable { var username, token: String }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: Self.accessGroup,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private func itemQuery(_ host: String) -> [String: Any] {
        var query = baseQuery()
        query[kSecAttrAccount as String] = host
        return query
    }

    private static func failure(_ status: OSStatus) -> ApelinError {
        ApelinError(.unavailable, "Unable to access the keychain (error \(status)). Try again.")
    }
}

/// In-memory credential store for tests and the harness.
public final class MemoryGitCredentialStore: GitCredentialStore, @unchecked Sendable {
    private let lock = PthreadLock()
    private var items: [String: GitCredential] = [:]

    public init() {}

    public func summaries() throws -> [GitCredentialSummary] {
        lock.withLock { items.keys.sorted().map { GitCredentialSummary(host: $0, username: items[$0]!.username) } }
    }

    public func credential(forHost host: String) throws -> GitCredential? {
        lock.withLock { items[host] }
    }

    public func save(_ credential: GitCredential, forHost host: String) throws {
        lock.withLock { items[host] = credential }
    }

    @objc public dynamic func remove(host: String) throws {
        lock.withLock { items[host] = nil }
    }
}
