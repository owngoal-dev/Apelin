import ApelinCore
import ApelinGit
import ApelinProtocol
import Foundation

/// Configured git SDK sources (`Environment/sdk-sources.json`), one SDK per `sdk/iPhoneOS<version>` branch.
public struct SDKSourceList: Codable, Sendable, Equatable {
    public struct Source: Codable, Sendable, Equatable {
        public var name: String
        public var url: String
        public var enabled: Bool
        public var branchPrefix: String
        public var note: String?

        public init(name: String, url: String, enabled: Bool, branchPrefix: String = "sdk/", note: String? = nil) {
            self.name = name; self.url = url; self.enabled = enabled; self.branchPrefix = branchPrefix; self.note = note
        }
    }

    public var sources: [Source]

    public init(sources: [Source] = []) {
        self.sources = sources
    }

    public static let `default` = SDKSourceList(sources: knownSources)
    public static let knownSources: [Source] = [
        Source(name: "OwnGoal iOS SDKs", url: "https://github.com/owngoal-dev/iOS-SDKs.git", enabled: true, branchPrefix: "sdk/", note: "Apple's iPhoneOS SDKs, one per branch, collected by xybp888/iOS-SDKs."),
    ]

    public static func load(_ layout: EnvironmentLayout) -> SDKSourceList {
        ((try? JSONFile.read(SDKSourceList.self, at: layout.sdkSources)) ?? nil) ?? .default
    }

    public var hasEnabledSource: Bool {
        sources.contains(where: \.enabled)
    }

    public func statuses(read: Bool) -> [SDKSourceStatus] {
        sources.map { source in
            var status = SDKSourceStatus(name: source.name, url: source.url, enabled: source.enabled, branchPrefix: source.branchPrefix, note: source.note)
            guard read, source.enabled else { return status }
            guard GitClone.isAcceptedRemote(source.url) else { status.problem = "only https:// sources are read"; return status }
            do { status.branches = try GitRemote.branches(url: source.url, prefix: source.branchPrefix) }
            catch { status.problem = String(describing: error) }
            return status
        }
    }
}

public struct SDKOffer: Sendable, Equatable {
    public var source: String
    public var url: String
    public var branch: String
    public var version: String

    public init(source: String, url: String, branch: String, version: String) {
        self.source = source; self.url = url; self.branch = branch; self.version = version
    }

    /// Extracts `<version>` from `<prefix>iPhoneOS<1-3 dot-separated ints>`.
    public static func version(ofBranch branch: String, prefix: String) -> String? {
        guard branch.hasPrefix(prefix) else { return nil }
        let name = branch.dropFirst(prefix.count)
        guard name.lowercased().hasPrefix("iphoneos") else { return nil }
        let version = String(name.dropFirst("iphoneos".count))
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } }) else { return nil }
        return version
    }

    public static func offers(from statuses: [SDKSourceStatus]) -> [SDKOffer] {
        statuses.filter(\.enabled).flatMap { status in
            (status.branches ?? []).compactMap { branch in
                version(ofBranch: branch, prefix: status.branchPrefix).map { SDKOffer(source: status.name, url: status.url, branch: branch, version: $0) }
            }
        }
    }
}

public struct SDKOffers: Sendable, Equatable {
    public var offers: [SDKOffer]
    public var problems: [String]

    public init(offers: [SDKOffer] = [], problems: [String] = []) {
        self.offers = offers; self.problems = problems
    }
}

public protocol SDKSupplier: Sendable {
    var hasEnabledSource: Bool { get }
    func offers() -> SDKOffers
    func fetch(_ offer: SDKOffer, staging: URL, hasSwiftToolchain: Bool, reporter: TaskReporter) async throws -> SDKRecord
}

public struct SourceSDKSupplier: SDKSupplier {
    let layout: EnvironmentLayout

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    public var hasEnabledSource: Bool {
        SDKSourceList.load(layout).hasEnabledSource
    }

    public func offers() -> SDKOffers {
        let statuses = SDKSourceList.load(layout).statuses(read: true).filter(\.enabled)
        return SDKOffers(offers: SDKOffer.offers(from: statuses), problems: statuses.compactMap { s in s.problem.map { "\(s.name): \($0)" } })
    }

    public func fetch(_ offer: SDKOffer, staging: URL, hasSwiftToolchain: Bool, reporter: TaskReporter) async throws -> SDKRecord {
        let manager = SDKManager(layout: layout)
        let prepared = try manager.prepare(SDKImportRequest(source: .repository(url: offer.url, branch: offer.branch)), descriptors: [])
        return try await manager.run(prepared, staging: staging, hasSwiftToolchain: hasSwiftToolchain, reporter: reporter)
    }
}
