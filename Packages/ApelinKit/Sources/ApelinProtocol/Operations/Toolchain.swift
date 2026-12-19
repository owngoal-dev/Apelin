import ApelinCore
import Foundation

public enum ToolchainComponentKind: String, Codable, Sendable { case c, swift, auxiliary }

public struct ToolchainComponent: Codable, Sendable, Equatable {
    public var kind: ToolchainComponentKind
    public var selfCheckPassed: Bool?
    public var problem: String?

    public init(kind: ToolchainComponentKind, selfCheckPassed: Bool? = nil, problem: String? = nil) {
        self.kind = kind; self.selfCheckPassed = selfCheckPassed; self.problem = problem
    }
}

public struct ToolchainSelfTestResult: Codable, Sendable, Equatable {
    public var language: String
    public var architecture: String
    public var passed: Bool
    public var detail: String
    public var seconds: Double

    public init(language: String, architecture: String, passed: Bool, detail: String = "", seconds: Double = 0) {
        self.language = language; self.architecture = architecture; self.passed = passed
        self.detail = detail; self.seconds = seconds
    }
}

public struct SwiftToolchainRequirements: Codable, Sendable, Equatable {
    public var version: String
    public var minimumHost: String
    public var cpuFeatures: [String]
    public var minimumHostBasis: String?
    public var verifiedHosts: [String]?

    public init(version: String, minimumHost: String, cpuFeatures: [String], minimumHostBasis: String? = nil, verifiedHosts: [String]? = nil) {
        self.version = version; self.minimumHost = minimumHost; self.cpuFeatures = cpuFeatures
        self.minimumHostBasis = minimumHostBasis; self.verifiedHosts = verifiedHosts
    }

    public var unavailableReason: String? {
        #if os(iOS)
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let current = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            if current.compare(minimumHost, options: .numeric) == .orderedAscending {
                return minimumHostBasis == "verified-policy"
                    ? "Swift \(version) is supported on iOS \(minimumHost) or later; earlier hosts have not been verified."
                    : "Swift \(version) requires iOS \(minimumHost) or later on this device."
            }
        #endif
        let missing = cpuFeatures.filter { !HostCPU.has($0) }
        return missing.isEmpty ? nil : "Swift \(version) requires CPU features this device lacks: \(missing.joined(separator: ", "))."
    }
}

public struct ToolchainCompatibility: Codable, Sendable, Equatable {
    public var revision: Int
    public var sourceProductIDs: [String]
    public var sourceSHA256s: [String: String]?
    public var hostArchitecture: String
    public var minimumHost: String
    public var cpuFeatures: [String]
    public var requiredLibcxxSymbols: [String]?
    public var recommendedSDK: String
    public var verifiedSDKs: [String]
    public var recommendedSwiftSDK: String?
    public var verifiedSwiftSDKs: [String]
    public var swiftMinimumHostBasis: String?
    public var swiftVerifiedHosts: [String]
    public var staticInstructionFeatures: [String]
    public var systemSymbolSDK: String?
    public var systemSymbolCount: Int?
    public var notes: [String]

    public init(
        revision: Int = 1, sourceProductIDs: [String] = [], sourceSHA256s: [String: String]? = nil,
        hostArchitecture: String = "arm64", minimumHost: String = "16.0", cpuFeatures: [String] = ["FEAT_LRCPC"],
        requiredLibcxxSymbols: [String]? = nil, recommendedSDK: String, verifiedSDKs: [String] = [],
        recommendedSwiftSDK: String? = nil, verifiedSwiftSDKs: [String] = [], swiftMinimumHostBasis: String? = nil,
        swiftVerifiedHosts: [String] = [], staticInstructionFeatures: [String] = [],
        systemSymbolSDK: String? = nil, systemSymbolCount: Int? = nil, notes: [String] = [],
    ) {
        self.revision = revision; self.sourceProductIDs = sourceProductIDs; self.sourceSHA256s = sourceSHA256s
        self.hostArchitecture = hostArchitecture; self.minimumHost = minimumHost; self.cpuFeatures = cpuFeatures
        self.requiredLibcxxSymbols = requiredLibcxxSymbols; self.recommendedSDK = recommendedSDK; self.verifiedSDKs = verifiedSDKs
        self.recommendedSwiftSDK = recommendedSwiftSDK; self.verifiedSwiftSDKs = verifiedSwiftSDKs
        self.swiftMinimumHostBasis = swiftMinimumHostBasis; self.swiftVerifiedHosts = swiftVerifiedHosts
        self.staticInstructionFeatures = staticInstructionFeatures; self.systemSymbolSDK = systemSymbolSDK
        self.systemSymbolCount = systemSymbolCount; self.notes = notes
    }

    public func refusal(hostVersion: String, hasFeature: (String) -> Bool, hasLibcxxSymbol: (String) -> Bool = { _ in false }) -> String? {
        if hostVersion.compare(minimumHost, options: .numeric) == .orderedAscending {
            return "This toolchain requires iOS \(minimumHost) or later."
        }
        let missing = cpuFeatures.filter { !hasFeature($0) }
        if !missing.isEmpty {
            return "This toolchain requires CPU features this device lacks: \(missing.joined(separator: ", "))."
        }
        let absent = (requiredLibcxxSymbols ?? []).filter { !hasLibcxxSymbol($0) }
        return absent.isEmpty ? nil : "This toolchain requires C++ runtime symbols missing from this system: \(absent.joined(separator: ", ")). Choose an older toolchain."
    }

    public var unavailableReason: String? {
        #if os(iOS)
            let os = ProcessInfo.processInfo.operatingSystemVersion
            return refusal(hostVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", hasFeature: HostCPU.has, hasLibcxxSymbol: HostCPU.hasLibcxxSymbol)
        #else
            return nil
        #endif
    }
}

public struct ToolchainRecord: Codable, Sendable, Equatable {
    public var id: String
    public var version: String
    public var components: [ToolchainComponent]
    public var path: String?
    public var packageID: String?
    public var contentDigest: String?
    public var fileCount: Int?
    public var selfTests: [ToolchainSelfTestResult]?
    public var installationID: String?
    public var origin: String?
    public var newestSDK: String?
    public var selfTestSDK: String?
    public var swiftRequirements: SwiftToolchainRequirements?
    public var clangModuleCPUFeatures: [String]?
    public var compatibility: ToolchainCompatibility?
    public var retargetScheme: Int?

    public static let currentRetargetScheme = 3
    public static let replacedReleases = ["27.0": "27.3", "27.2": "27.3"]

    public var predatesCurrentRetarget: Bool {
        (retargetScheme ?? 2) < Self.currentRetargetScheme
    }

    public func supersedes(_ other: ToolchainRecord) -> Bool {
        other.id != id && other.version == version
            && (other.retargetScheme ?? 2) < (retargetScheme ?? 2)
            && Set(other.components.map(\.kind)).isSubset(of: Set(components.map(\.kind)))
    }

    public init(
        id: String, version: String, components: [ToolchainComponent], path: String? = nil,
        packageID: String? = nil, contentDigest: String? = nil, fileCount: Int? = nil,
        selfTests: [ToolchainSelfTestResult]? = nil, installationID: String? = nil, origin: String? = nil,
        newestSDK: String? = nil, selfTestSDK: String? = nil, swiftRequirements: SwiftToolchainRequirements? = nil,
        clangModuleCPUFeatures: [String]? = nil, compatibility: ToolchainCompatibility? = nil, retargetScheme: Int? = nil,
    ) {
        self.id = id; self.version = version; self.components = components; self.path = path
        self.packageID = packageID; self.contentDigest = contentDigest; self.fileCount = fileCount
        self.selfTests = selfTests; self.installationID = installationID; self.origin = origin
        self.newestSDK = newestSDK; self.selfTestSDK = selfTestSDK; self.swiftRequirements = swiftRequirements
        self.clangModuleCPUFeatures = clangModuleCPUFeatures; self.compatibility = compatibility; self.retargetScheme = retargetScheme
    }
}

public enum SDKVersionLimit {
    public static func allows(sdkVersion: String, newestSDK: String?) -> Bool {
        guard let newestSDK else { return true }
        let sdk = sdkVersion.split(separator: ".").map { Int($0) ?? 0 }
        let newest = newestSDK.split(separator: ".").map { Int($0) ?? 0 }
        guard newest.count > 1 else { return (sdk.first ?? 0) <= (newest.first ?? 0) }
        let sdkPair = [sdk.first ?? 0, sdk.count > 1 ? sdk[1] : 0], newestPair = [newest[0], newest[1]]
        return sdkPair == newestPair || sdkPair.lexicographicallyPrecedes(newestPair)
    }
}

public struct ToolchainStatusRequest: OperationRequest {
    public typealias Response = ToolchainStatusResponse
    public static let operation = AppOperation.toolchainStatus
    public init() {}
}

public struct ToolchainStatusResponse: Codable, Sendable, Equatable {
    public var toolchains: [ToolchainRecord]
    public var defaultID: String?
    public var activeTasks: [TaskHandle]

    public init(toolchains: [ToolchainRecord] = [], defaultID: String? = nil, activeTasks: [TaskHandle] = []) {
        self.toolchains = toolchains; self.defaultID = defaultID; self.activeTasks = activeTasks
    }
}

public struct ToolchainCatalogProduct: Codable, Sendable, Equatable {
    public var productID: String
    public var version: String
    public var size: Int64
    public var unsupportedReason: String?
    public var newestSDK: String?
    public var supportsSwift: Bool?
    public var swiftRequirements: SwiftToolchainRequirements?
    public var swiftUnavailableReason: String?
    public var clangModuleCPUFeatures: [String]?
    public var compatibility: ToolchainCompatibility?

    public init(
        productID: String, version: String, size: Int64, unsupportedReason: String? = nil,
        newestSDK: String? = nil, supportsSwift: Bool? = nil, swiftRequirements: SwiftToolchainRequirements? = nil,
        swiftUnavailableReason: String? = nil, clangModuleCPUFeatures: [String]? = nil, compatibility: ToolchainCompatibility? = nil,
    ) {
        self.productID = productID; self.version = version; self.size = size
        self.unsupportedReason = unsupportedReason; self.newestSDK = newestSDK; self.supportsSwift = supportsSwift
        self.swiftRequirements = swiftRequirements; self.swiftUnavailableReason = swiftUnavailableReason
        self.clangModuleCPUFeatures = clangModuleCPUFeatures; self.compatibility = compatibility
    }
}

public struct ToolchainCatalogRequest: OperationRequest {
    public typealias Response = ToolchainCatalogResponse
    public static let operation = AppOperation.toolchainCatalog
    public init() {}
}

public struct ToolchainCatalogResponse: Codable, Sendable, Equatable {
    public var products: [ToolchainCatalogProduct]
    public init(products: [ToolchainCatalogProduct] = []) {
        self.products = products
    }
}

public enum ToolchainSource: Codable, Sendable, Equatable {
    case appleCatalog(productID: String?)
    case package(DescriptorSlot)
}

public struct ToolchainSetupRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.toolchainSetup
    public var source: ToolchainSource
    public var components: [ToolchainComponentKind]

    public init(source: ToolchainSource = .appleCatalog(productID: nil), components: [ToolchainComponentKind] = [.c]) {
        self.source = source; self.components = components
    }
}

public struct ToolchainSelfTestRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.toolchainSelfTest
    public var id: String
    public init(id: String) {
        self.id = id
    }
}

public struct ToolchainRemoveRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.toolchainRemove
    public var id: String
    public init(id: String) {
        self.id = id
    }
}

public struct ToolchainSetDefaultRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.toolchainSetDefault
    public var id: String
    public init(id: String) {
        self.id = id
    }
}

public enum EnvironmentAttachTag: TaskOperationTag { public static let operation = AppOperation.environmentAttach }
public enum EnvironmentCancelTag: TaskOperationTag { public static let operation = AppOperation.environmentCancel }
public typealias EnvironmentAttachRequest = TaskAttach<EnvironmentAttachTag>
public typealias EnvironmentCancelRequest = TaskCancel<EnvironmentCancelTag>

public extension ApelinService {
    func toolchainSetDefault(id: String) async throws {
        _ = try await send(ToolchainSetDefaultRequest(id: id))
    }

    func toolchainStatus() async throws -> ToolchainStatusResponse {
        try await send(ToolchainStatusRequest())
    }

    func toolchainCatalog() async throws -> ToolchainCatalogResponse {
        try await send(ToolchainCatalogRequest())
    }

    func toolchainSetup(_ request: ToolchainSetupRequest, descriptors: [OwnedDescriptor] = []) async throws -> TaskHandle {
        try await send(request, descriptors: descriptors)
    }

    func toolchainRemove(id: String) async throws -> TaskHandle {
        try await send(ToolchainRemoveRequest(id: id))
    }

    func toolchainSelfTest(id: String) async throws -> TaskHandle {
        try await send(ToolchainSelfTestRequest(id: id))
    }

    func environmentCancel(taskID: TaskID) async throws {
        _ = try await send(EnvironmentCancelRequest(taskID: taskID))
    }
}
