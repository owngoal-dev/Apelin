import ApelinProtocol
import Foundation
import Security

struct SavedPasscode: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case verified
        /// Written before each unlock attempt; finding it on read means an unfinished attempt (crash/kill), so it is dropped.
        case attempting
    }

    var passcode: String
    var stage: Stage
}

protocol DevicePasscodeStore: Sendable {
    func read() throws -> SavedPasscode?
    func write(_ saved: SavedPasscode) throws
    func remove() throws
}

/// Keychain storage scoped to apelin-diagnostics's access group, AfterFirstUnlockThisDeviceOnly, never synced.
struct KeychainDevicePasscodeStore: DevicePasscodeStore {
    static let service = "wiki.qaq.apelin.device-passcode"
    static let accessGroup = "wiki.qaq.apelin.device-passcode"
    static let account = "device"

    func read() throws -> SavedPasscode? {
        var query = Self.query()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else { throw Self.failure(status) }
        // persisted-read: an item that does not decode is no usable passcode; the caller removes it
        return try? JSONDecoder().decode(SavedPasscode.self, from: data)
    }

    func write(_ saved: SavedPasscode) throws {
        let data = try JSONEncoder().encode(saved)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(Self.query() as CFDictionary, update as CFDictionary)
        if status == errSecSuccess {
            return
        }
        guard status == errSecItemNotFound else { throw Self.failure(status) }
        var add = Self.query()
        add.merge(update) { _, new in new }
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.failure(added) }
    }

    func remove() throws {
        let status = SecItemDelete(Self.query() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure(status) }
    }

    private static func query() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private static func failure(_ status: OSStatus) -> ApelinError {
        ApelinError(.unavailable, "Unable to access the keychain (error \(status)). Try again.")
    }
}
