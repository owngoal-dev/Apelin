@testable import ApelinEnvironment
import Foundation
import XCTest

final class KeychainGitCredentialStoreTests: XCTestCase {
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func stripLineComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                if let comment = line.range(of: "//") {
                    return line[..<comment.lowerBound]
                }
                return line
            }
            .joined(separator: "\n")
    }

    private static func matches(_ pattern: String, in text: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    func testGitCredentialStoreQueryAttributesAreNonSynchronizableAndDeviceOnly() throws {
        XCTAssertEqual(KeychainGitCredentialStore.service, "wiki.qaq.apelin.git")
        XCTAssertEqual(KeychainGitCredentialStore.accessGroup, "wiki.qaq.apelin.git")

        let sourcesRoot = Self.packageRoot.appendingPathComponent("Sources", isDirectory: true)
        let storeFile = sourcesRoot.appendingPathComponent("ApelinEnvironment/Git/GitCredentialStore.swift")
        let storeCode = try Self.stripLineComments(String(contentsOf: storeFile, encoding: .utf8))

        XCTAssertTrue(try Self.matches(#"kSecClass\s+as\s+String\s*:\s*kSecClassGenericPassword\b"#, in: storeCode))
        XCTAssertTrue(try Self.matches(#"kSecAttrService\s+as\s+String\s*:\s*Self\.service\b"#, in: storeCode))
        XCTAssertTrue(try Self.matches(#"kSecAttrAccessGroup\s+as\s+String\s*:\s*Self\.accessGroup\b"#, in: storeCode))
        XCTAssertTrue(
            try Self.matches(#"kSecAttrSynchronizable\s+as\s+String\s*:\s*(?:kCFBooleanFalse(?:\s+as\s+Any)?|false)\b"#, in: storeCode),
            "KeychainGitCredentialStore must explicitly set kSecAttrSynchronizable to false",
        )
        XCTAssertFalse(try Self.matches(#"kSecAttrSynchronizable\s+as\s+String\s*:\s*(?:kCFBooleanTrue|true|kSecAttrSynchronizableAny)\b"#, in: storeCode))
        XCTAssertFalse(storeCode.contains("kSecAttrSynchronizableAny"))
        XCTAssertTrue(
            try Self.matches(#"kSecAttrAccessible\s+as\s+String\s*:\s*kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly\b"#, in: storeCode),
            "KeychainGitCredentialStore must use AfterFirstUnlockThisDeviceOnly",
        )
        XCTAssertTrue(try Self.matches(#"kSecUseDataProtectionKeychain\s+as\s+String\s*:\s*(?:true|kCFBooleanTrue(?:\s+as\s+Any)?)\b"#, in: storeCode))

        for api in ["SecItemCopyMatching", "SecItemUpdate", "SecItemAdd", "SecItemDelete"] {
            XCTAssertTrue(storeCode.contains(api), "expected \(api) in GitCredentialStore.swift")
        }

        // Every Swift source in ApelinKit that touches SecItem APIs must explicitly disable iCloud sync.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil))
        var keychainFiles = 0
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let code = try Self.stripLineComments(String(contentsOf: file, encoding: .utf8))
            guard code.contains("SecItem") else { continue }
            keychainFiles += 1
            XCTAssertTrue(
                try Self.matches(#"kSecAttrSynchronizable\s+as\s+String\s*:\s*(?:kCFBooleanFalse(?:\s+as\s+Any)?|false)\b"#, in: code),
                "\(file.lastPathComponent) calls SecItem without kSecAttrSynchronizable = false",
            )
            XCTAssertFalse(code.contains("kSecAttrSynchronizableAny"), "\(file.lastPathComponent) must not use kSecAttrSynchronizableAny")
        }
        XCTAssertEqual(keychainFiles, 1)
    }
}
