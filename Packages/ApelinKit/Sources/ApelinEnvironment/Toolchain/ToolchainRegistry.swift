import ApelinCore
import ApelinProtocol
import Foundation

/// Persisted toolchain registry (`Environment/Toolchains/registry.json`).
/// Uses `PreservedList` and `UnreadableFile.setAside` so one unreadable entry never loses others (issue #33).
public struct ToolchainRegistry: Codable, Sendable, Equatable {
    public var toolchains: [ToolchainRecord] = []
    public var defaultID: String?
    private var unreadable: [JSONValue] = []
    /// Refuses saves if an unreadable file could not be set aside.
    private var blocked = false

    public init(toolchains: [ToolchainRecord] = [], defaultID: String? = nil) {
        self.toolchains = toolchains; self.defaultID = defaultID
    }

    private enum CodingKeys: String, CodingKey { case toolchains, defaultID }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let list = try container.decodeIfPresent(PreservedList<ToolchainRecord>.self, forKey: .toolchains) ?? PreservedList()
        toolchains = list.items; unreadable = list.unreadable
        defaultID = try container.decodeIfPresent(String.self, forKey: .defaultID)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(PreservedList(toolchains, unreadable: unreadable), forKey: .toolchains)
        try container.encodeIfPresent(defaultID, forKey: .defaultID)
    }

    public static func == (lhs: ToolchainRegistry, rhs: ToolchainRegistry) -> Bool {
        lhs.toolchains == rhs.toolchains && lhs.defaultID == rhs.defaultID && lhs.unreadable == rhs.unreadable
    }

    /// Loads the registry, rebasing stored bootstrap paths for roothide reboots (issue #34).
    static func load(_ layout: EnvironmentLayout) -> ToolchainRegistry {
        let url = layout.toolchainRegistry
        guard let data = FileManager.default.contents(atPath: url.path) else { return ToolchainRegistry() }
        var registry: ToolchainRegistry
        do { registry = try JSONCoding.decode(ToolchainRegistry.self, from: data) }
        catch {
            registry = ToolchainRegistry()
            registry.blocked = UnreadableFile.setAside(url) == nil
        }
        for index in registry.toolchains.indices {
            registry.toolchains[index].path = registry.toolchains[index].path.map { BootstrapRootPath.rebased($0, onto: layout.installRoot) }
        }
        return registry
    }

    func save(_ layout: EnvironmentLayout) throws {
        guard !blocked else { throw ApelinError(.internal, "the toolchain registry does not read and could not be set aside; nothing was written over it") }
        try layout.make(layout.toolchains)
        try JSONFile.write(self, to: layout.toolchainRegistry)
    }
}
