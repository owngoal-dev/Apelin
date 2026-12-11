import ApelinCore
import ApelinProtocol
import Foundation

public struct ToolchainProduct: Codable, Sendable, Equatable {
    public var productID: String
    public var version: String
    public var url: String
    public var size: Int64
    public var upstreamDigest: String?
    public var upstreamDigestAlgorithm: String?
    public var unsupportedReason: String?
    public var newestSDK: String?
    public var supportsSwift: Bool?
    public var swiftRequirements: SwiftToolchainRequirements?
    public var swiftUnavailableReason: String?
    public var clangModuleCPUFeatures: [String]?
    public var compatibility: ToolchainCompatibility?
    /// Nil decodes as reviewed for records written before this field existed.
    public var reviewed: Bool?

    public init(
        productID: String, version: String, url: String, size: Int64,
        upstreamDigest: String? = nil, upstreamDigestAlgorithm: String? = nil,
        unsupportedReason: String? = nil, newestSDK: String? = nil,
        supportsSwift: Bool? = nil, swiftRequirements: SwiftToolchainRequirements? = nil,
        swiftUnavailableReason: String? = nil, clangModuleCPUFeatures: [String]? = nil,
        compatibility: ToolchainCompatibility? = nil, reviewed: Bool? = nil,
    ) {
        self.productID = productID; self.version = version; self.url = url; self.size = size
        self.upstreamDigest = upstreamDigest; self.upstreamDigestAlgorithm = upstreamDigestAlgorithm
        self.unsupportedReason = unsupportedReason; self.newestSDK = newestSDK
        self.supportsSwift = supportsSwift; self.swiftRequirements = swiftRequirements
        self.swiftUnavailableReason = swiftUnavailableReason; self.clangModuleCPUFeatures = clangModuleCPUFeatures
        self.compatibility = compatibility; self.reviewed = reviewed
    }

    public func reads(sdkVersion version: String) -> Bool {
        SDKVersionLimit.allows(sdkVersion: version, newestSDK: newestSDK)
    }
}

public struct ToolchainBackendProgress: Sendable {
    public var stage: String
    public var completed: Int64
    public var total: Int64?
    public var detail: String

    public init(stage: String, completed: Int64 = 0, total: Int64? = nil, detail: String = "") {
        self.stage = stage; self.completed = completed; self.total = total; self.detail = detail
    }
}

public struct PreparedToolchain: Sendable {
    public var id: String
    public var product: ToolchainProduct
    public var components: [ToolchainComponentKind]
    public var tree: URL
    public var files: [String: String]
    public var installRelativePath: String
    public var manifest: Data
    public var retargetScheme: Int?

    public init(
        id: String, product: ToolchainProduct, components: [ToolchainComponentKind],
        tree: URL, files: [String: String], installRelativePath: String,
        manifest: Data, retargetScheme: Int? = nil,
    ) {
        self.id = id; self.product = product; self.components = components; self.tree = tree
        self.files = files; self.installRelativePath = installRelativePath
        self.manifest = manifest; self.retargetScheme = retargetScheme
    }
}

public typealias ToolchainInstallStep = @Sendable (PreparedToolchain) async throws -> Void

public protocol ToolchainBackend: Sendable {
    func catalog() async throws -> [ToolchainProduct]
    func prepare(product: ToolchainProduct, components: [ToolchainComponentKind], staging: URL, output: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> PreparedToolchain
    func installAndValidate(_ prepared: PreparedToolchain, installRoot: URL, sdk: URL, journal: URL, scratch: URL, install: @escaping ToolchainInstallStep, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult]
    func selfTest(installed: URL, sdk: URL, scratch: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult]
    func exportTree(installed: URL, into destination: URL) throws -> PreparedToolchain
    func importTree(_ tree: URL) throws -> PreparedToolchain
    func importRefusal(_ toolchain: TransferToolchain) -> String?
}

public extension ToolchainBackend {
    func selfTest(installed _: URL, sdk _: URL, scratch _: URL, progress _: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult] {
        throw ApelinError(.unavailable, "Toolchain self-tests are not available in this version of Apelin.")
    }

    func exportTree(installed _: URL, into _: URL) throws -> PreparedToolchain {
        throw ApelinError(.unavailable, "Toolchain import and export are not available in this version of Apelin.")
    }

    func importTree(_: URL) throws -> PreparedToolchain {
        throw ApelinError(.unavailable, "Toolchain import and export are not available in this version of Apelin.")
    }

    func importRefusal(_: TransferToolchain) -> String? {
        "Toolchain import and export are not available in this version of Apelin."
    }
}
