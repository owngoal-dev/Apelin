import ApelinCore
import ApelinProtocol
import Foundation

public struct RegisteredToolchain: Codable, Sendable, Equatable {
    public var id: String
    public var digest: String
    public var version: String
    public var path: String
    public var components: [String]
    public var newestSDK: String?
    public var swiftRequirements: SwiftToolchainRequirements?
    public var clangModuleCPUFeatures: [String]?
    public var compatibility: ToolchainCompatibility?

    public init(
        id: String, digest: String, version: String, path: String, components: [String],
        newestSDK: String? = nil, swiftRequirements: SwiftToolchainRequirements? = nil,
        clangModuleCPUFeatures: [String]? = nil, compatibility: ToolchainCompatibility? = nil,
    ) {
        self.id = id; self.digest = digest; self.version = version; self.path = path; self.components = components
        self.newestSDK = newestSDK; self.swiftRequirements = swiftRequirements
        self.clangModuleCPUFeatures = clangModuleCPUFeatures; self.compatibility = compatibility
    }

    public func reads(sdkVersion version: String) -> Bool {
        SDKVersionLimit.allows(sdkVersion: version, newestSDK: newestSDK)
    }

    public func tool(_ name: String) -> URL {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let flat = root.appendingPathComponent("usr/bin/\(name)")
        let clt = root.appendingPathComponent("Library/Developer/CommandLineTools/usr/bin/\(name)")
        return !FileManager.default.fileExists(atPath: flat.path) && FileManager.default.fileExists(atPath: clt.path) ? clt : flat
    }
}

public struct RegisteredSDK: Codable, Sendable, Equatable {
    public var id: String
    public var digest: String
    public var version: String
    public var path: String
    public var targets: [String]

    public init(id: String, digest: String, version: String, path: String, targets: [String] = []) {
        self.id = id; self.digest = digest; self.version = version; self.path = path; self.targets = targets
    }
}

public protocol EnvironmentRegistry: Sendable {
    func toolchains() throws -> [RegisteredToolchain]
    func sdks() throws -> [RegisteredSDK]
    func defaultToolchainID() throws -> String?
    func defaultSDKID() throws -> String?
}

public extension EnvironmentRegistry {
    func toolchain(_ id: String) throws -> RegisteredToolchain? {
        try toolchains().first { $0.id == id }
    }

    func sdk(_ id: String) throws -> RegisteredSDK? {
        try sdks().first { $0.id == id }
    }
}

/// Reads apelin-environment's toolchain and SDK registries via `RegisteredEnvironment.read`.
public struct EnvironmentStores: EnvironmentRegistry {
    public let dataFolder: DataFolder

    public init(dataFolder: DataFolder) {
        self.dataFolder = dataFolder
    }

    public var toolchainRegistry: URL {
        dataFolder.toolchainRegistry
    }

    public var sdkRegistry: URL {
        dataFolder.sdkRegistry
    }

    static func tagged(_ digest: String) -> String {
        digest.hasPrefix("sha256:") ? digest : "sha256:" + digest
    }

    public func toolchains() throws -> [RegisteredToolchain] {
        RegisteredEnvironment.read(dataFolder).toolchains.compactMap { record in
            guard let path = record.path, let digest = record.contentDigest else { return nil }
            let components: [String] = record.components.compactMap {
                guard $0.selfCheckPassed == true else { return nil }
                switch $0.kind {
                case .c: return "c-family"
                case .swift: return "swift"
                case .auxiliary: return nil
                }
            }
            return RegisteredToolchain(
                id: record.id, digest: Self.tagged(digest), version: record.version, path: path,
                components: components, newestSDK: record.newestSDK, swiftRequirements: record.swiftRequirements,
                clangModuleCPUFeatures: record.clangModuleCPUFeatures, compatibility: record.compatibility,
            )
        }
    }

    public func sdks() throws -> [RegisteredSDK] {
        RegisteredEnvironment.read(dataFolder).sdks.sorted { $0.id < $1.id }.compactMap { record in
            guard let digest = record.digest else { return nil }
            return RegisteredSDK(id: record.id, digest: Self.tagged(digest), version: record.version, path: record.path, targets: record.targets)
        }
    }

    public func defaultToolchainID() throws -> String? {
        RegisteredEnvironment.read(dataFolder).defaultToolchainID
    }

    public func defaultSDKID() throws -> String? {
        try sdks().max { $0.version.compare($1.version, options: .numeric) == .orderedAscending }?.id
    }
}

public struct StaticEnvironmentRegistry: EnvironmentRegistry {
    public var toolchainList: [RegisteredToolchain]
    public var sdkList: [RegisteredSDK]

    public init(toolchains: [RegisteredToolchain], sdks: [RegisteredSDK]) {
        toolchainList = toolchains; sdkList = sdks
    }

    public func toolchains() throws -> [RegisteredToolchain] {
        toolchainList
    }

    public func sdks() throws -> [RegisteredSDK] {
        sdkList
    }

    public func defaultToolchainID() throws -> String? {
        toolchainList.first?.id
    }

    public func defaultSDKID() throws -> String? {
        sdkList.first?.id
    }
}
