import Foundation

protocol InstallService: Sendable {
    func serviceInfo() async throws -> InstallServiceInfo
    func submitInstall(transaction: UUID, descriptor: Int32, sha256: String) async throws -> InstallTransactionStatus
    func removePackage(transaction: UUID, packageID: String) async throws -> InstallTransactionStatus
    func respring(transaction: UUID) async throws -> InstallTransactionStatus
    func status(of transaction: UUID) async throws -> InstallTransactionStatus
    func events(of transaction: UUID, after: UInt64) async throws -> (status: InstallTransactionStatus, events: [InstallTransactionEvent])
    func reset()
}

extension InstallService {
    func reset() {}
}

struct InstallServiceInfo: Equatable, Sendable {
    var externalVersion: UInt64
    var capabilities: Set<String>
    var installRoot: String
}

enum InstallTransactionState: String, Codable, Sendable {
    case running, succeeded, failed, interrupted
    var isFinished: Bool {
        self != .running
    }
}

struct InstallTransactionStatus: Equatable, Sendable {
    var transaction: UUID
    var kind: String
    var state: InstallTransactionState
    var nextSequence: UInt64
    var exitStatus: Int64?
    var packageID: String?
    var version: String?
    var failure: String?
    var failureText: String?
    var duplicate: Bool
}

struct InstallTransactionEvent: Equatable, Sendable {
    var sequence: UInt64
    var kind: String
    var text: String
    var phase: String?
    var step: String?
    var packageID: String?
    var version: String?
    var completed: Int64?
    var total: Int64?
    var exitStatus: Int64?
    var problem: String?
}

struct InstallServiceError: Error, Equatable, CustomStringConvertible {
    enum Code: Equatable, Sendable {
        case unavailable, interrupted, noAnswer, tooOld, notFound, conflict, refused
    }

    var code: Code
    var message: String

    init(_ code: Code, _ message: String = "") {
        self.code = code
        self.message = message
    }

    var isTransient: Bool {
        code == .unavailable || code == .interrupted
    }

    var description: String {
        message.isEmpty ? "\(code)" : "\(code): \(message)"
    }
}

enum InstallServiceRequirement {
    static let minimumIrisin = "4.7.3"
    static let capabilities: Set<String> = ["submitInstall", "transactionStatus", "transactionEvents", "removePackage", "respring"]
    static let irisinPackage = "wiki.qaq.irisin"
    static let daemonFiles = ["/usr/libexec/irisind", "/Library/LaunchDaemons/wiki.qaq.irisind.plist"]
    static let clientEntitlements = ["wiki.qaq.irisin.client", "platform-application", "com.apple.private.security.no-sandbox"]

    static func meetsMinimum(_ version: String) -> Bool? {
        var upstream = Substring(version.trimmingCharacters(in: .whitespaces))
        if let colon = upstream.firstIndex(of: ":") {
            guard let epoch = Int(upstream[..<colon]) else { return nil }
            if epoch > 0 {
                return true
            }
            upstream = upstream[upstream.index(after: colon)...]
        }
        if let dash = upstream.lastIndex(of: "-") {
            upstream = upstream[..<dash]
        }
        func numbers(_ text: Substring) -> [Int]? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty else { return nil }
            var values: [Int] = []
            for part in parts {
                guard !part.isEmpty, part.utf8.allSatisfy({ (48 ... 57).contains($0) }), let n = Int(part) else { return nil }
                values.append(n)
            }
            return values
        }
        guard let installed = numbers(upstream), let minimum = numbers(Substring(minimumIrisin)) else { return nil }
        for i in 0 ..< max(installed.count, minimum.count) {
            let a = i < installed.count ? installed[i] : 0
            let b = i < minimum.count ? minimum[i] : 0
            if a != b {
                return a > b
            }
        }
        return true
    }
}
