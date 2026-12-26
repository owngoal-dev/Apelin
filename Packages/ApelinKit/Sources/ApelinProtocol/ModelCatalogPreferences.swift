import ApelinCore
import Darwin
import Foundation

/// Persists enabled models, per-model limits, and cached live reasoning levels in
/// `<dataRoot>/model-settings.json` so `apelin-agent` workers share the app's model configuration.
public enum ModelCatalogPreferences {
    public static let fileName = "model-settings.json"
    private static let lockFileName = ".model-settings.lock"
    private static let maximumFileBytes = 512 * 1024
    private static let processLock = NSLock()

    public struct ProviderState: Codable, Equatable, Sendable {
        public var enabledModels: [String]
        public var limits: [String: AgentModelLimits]?
        public var reasoningEfforts: [String: [AgentReasoningEffort]]?

        public init(
            enabledModels: [String] = [],
            limits: [String: AgentModelLimits]? = nil,
            reasoningEfforts: [String: [AgentReasoningEffort]]? = nil,
        ) {
            self.enabledModels = ModelCatalogPreferences.normalizedModels(enabledModels)
            let cleanedLimits = limits?.filter { !$0.key.isEmpty && !$0.value.isAutomatic }
            self.limits = cleanedLimits?.isEmpty == false ? cleanedLimits : nil
            let cleanedEfforts = reasoningEfforts?.filter { !$0.key.isEmpty }
            self.reasoningEfforts = cleanedEfforts?.isEmpty == false ? cleanedEfforts : nil
        }
    }

    public struct State: Codable, Equatable, Sendable {
        public var providers: [String: ProviderState]

        public init(providers: [String: ProviderState] = [:]) {
            self.providers = providers.filter { AgentProvider(rawValue: $0.key) != nil }
        }

        public func entry(for provider: AgentProvider) -> ProviderState? {
            providers[provider.rawValue]
        }
    }

    public static func fileURL(in dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent(fileName)
    }

    /// Reads `<dataRoot>/model-settings.json`, returning `nil` only when the directory or file does not exist (`ENOENT`).
    public static func loadState(in dataRoot: URL) throws -> State? {
        guard let directory = try SafeFile.openDirectory(atPath: dataRoot.path, missingIsNil: true) else {
            return nil
        }
        defer { close(directory) }
        return try readState(in: directory)
    }

    public static func save(_ state: State, in dataRoot: URL) throws {
        try processLock.withLock {
            let directory: Int32
            if let opened = try SafeFile.openDirectory(atPath: dataRoot.path, missingIsNil: true) {
                directory = opened
            } else {
                try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
                guard let opened = try SafeFile.openDirectory(atPath: dataRoot.path, missingIsNil: false) else {
                    throw SafeFile.Failure.unsafe
                }
                directory = opened
            }
            defer { close(directory) }
            try SafeFile.withLock(in: directory, named: lockFileName, checkMode: false, openFailureIsUnsafe: true) {
                let normalized = State(providers: state.providers.mapValues {
                    ProviderState(enabledModels: $0.enabledModels, limits: $0.limits, reasoningEfforts: $0.reasoningEfforts)
                })
                let data = try JSONCoding.encoder(pretty: true).encode(normalized)
                guard data.count <= maximumFileBytes else { throw SafeFile.Failure.unsafe }
                try SafeFile.writeAtomic(
                    data,
                    named: fileName,
                    in: directory,
                    prefix: ".model-settings-",
                    mode: 0o600,
                    syncDirectory: true,
                )
            }
        }
    }

    private static func readState(in directory: Int32) throws -> State? {
        let fd = openat(directory, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT {
                return nil
            }
            throw SafeFile.posixError()
        }
        defer { close(fd) }
        try SafeFile.checkOwnedRegular(fd, checkMode: false, maxBytes: Int64(maximumFileBytes))
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maximumFileBytes + 1) ?? Data()
        guard data.count <= maximumFileBytes else { throw SafeFile.Failure.unsafe }
        let decoded = try JSONCoding.decode(State.self, from: data)
        return State(providers: decoded.providers)
    }

    private static func normalizedModels(_ models: [String]) -> [String] {
        Set(models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !$0.contains(where: \.isNewline) }).sorted()
    }
}
