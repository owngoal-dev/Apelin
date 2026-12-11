import ApelinCore
import Darwin
import Foundation

/// Resolved toolchain, SDK, and environment variables for shell_run, terminal, and agent prompts.
public struct DevelopmentEnvironment: Sendable, Equatable {
    public enum Source: String, Sendable, Equatable { case project, fallback }

    public struct Toolchain: Sendable, Equatable {
        public var record: ToolchainRecord
        public var binDirectory: String
        public var source: Source
    }

    public struct SDK: Sendable, Equatable {
        public var record: SDKRecord
        public var path: String
        public var source: Source
    }

    public static let defaultDeploymentTarget = "16.0"
    public static let toolchainBinVariable = "APELIN_TOOLCHAIN_BIN"

    public var toolchain: Toolchain?
    public var sdk: SDK?
    public var deploymentTarget: String

    public init(toolchain: Toolchain?, sdk: SDK?, deploymentTarget: String) {
        self.toolchain = toolchain; self.sdk = sdk; self.deploymentTarget = deploymentTarget
    }

    public static func prepared(home: String, projectDirectory: String?) -> DevelopmentEnvironment {
        resolve(RegisteredEnvironment.read(DataFolder(home: home)), binding: projectDirectory.flatMap(ProjectManifestBinding.read(projectDirectory:)))
    }

    public static func resolve(_ registered: RegisteredEnvironment, binding: ProjectManifestBinding?) -> DevelopmentEnvironment {
        func usable(_ record: ToolchainRecord, _ source: Source) -> Toolchain? {
            guard let path = record.path, let bin = ToolchainLayout.binDirectory(installedAt: path) else { return nil }
            return Toolchain(record: record, binDirectory: bin, source: source)
        }
        func usable(_ record: SDKRecord, _ source: Source) -> SDK? {
            directory(record.path).map { SDK(record: record, path: $0, source: source) }
        }
        let bound = binding?.toolchainID.flatMap { id in registered.toolchains.first { $0.id == id } }
        let fallbacks = registered.toolchains.filter { $0.id == registered.defaultToolchainID }
            + registered.toolchains.filter { $0.id != registered.defaultToolchainID }
        let toolchain = bound.flatMap { usable($0, .project) } ?? fallbacks.lazy.compactMap { usable($0, .fallback) }.first
        let boundSDK = binding?.sdkID.flatMap { id in registered.sdks.first { $0.id == id } }
        let readable = registered.sdks
            .filter { SDKVersionLimit.allows(sdkVersion: $0.version, newestSDK: toolchain?.record.newestSDK) }
            .sorted(by: RegisteredEnvironment.newerFirst)
        let sdk = boundSDK.flatMap { usable($0, .project) } ?? readable.lazy.compactMap { usable($0, .fallback) }.first
        let target = binding?.deploymentTarget.flatMap { isVersion($0) ? $0 : nil }
        return DevelopmentEnvironment(toolchain: toolchain, sdk: sdk, deploymentTarget: target ?? defaultDeploymentTarget)
    }

    public func variables(basePath: [String]) -> [String: String] {
        var path = basePath
        var variables: [String: String] = [:]
        if let toolchain {
            path.removeAll { $0 == toolchain.binDirectory }
            path.insert(toolchain.binDirectory, at: 0)
            variables[Self.toolchainBinVariable] = toolchain.binDirectory
        }
        variables["PATH"] = path.joined(separator: ":")
        if let sdk {
            variables["SDKROOT"] = sdk.path
            variables["IPHONEOS_DEPLOYMENT_TARGET"] = deploymentTarget
        }
        return variables
    }

    public func entries(basePath: [String]) -> [String] {
        variables(basePath: basePath).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    }

    public static func searchPath(installRoot: String) -> [String] {
        let prefix = installRoot == "/" ? "" : installRoot
        var directories = ["\(prefix)/usr/bin", "\(prefix)/bin", "\(prefix)/usr/local/bin"]
        if !prefix.isEmpty {
            directories += ["/usr/bin", "/bin"]
        }
        return directories
    }

    static func directory(_ path: String) -> String? {
        guard path.hasPrefix("/"), let real = CanonicalPath.resolve(path),
              !real.contains(":"), !real.contains("\n"), !real.contains("\r") else { return nil }
        var metadata = stat()
        return stat(real, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFDIR ? real : nil
    }

    static func isVersion(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return (1 ... 3).contains(parts.count)
            && parts.allSatisfy { !$0.isEmpty && $0.count <= 4 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }
}

public extension BuildBootstrap {
    static func resolve(installRoot: String, home: String) -> BuildBootstrap {
        let root = installRoot.hasSuffix("/") ? String(installRoot.dropLast()) : installRoot
        guard !root.isEmpty else { return .rootless }
        return CanonicalPath.isCanonical(home, inside: root) ? .roothide : .rootless
    }
}

public enum ToolchainLayout {
    public static let flatBin = "usr/bin"
    public static let commandLineToolsBin = "Library/Developer/CommandLineTools/usr/bin"

    public static func binDirectory(installedAt path: String) -> String? {
        DevelopmentEnvironment.directory(path + "/" + flatBin) ?? DevelopmentEnvironment.directory(path + "/" + commandLineToolsBin)
    }
}

/// Reads registered toolchains and SDKs safely from mobile's data folder (rebasing roothide paths).
public struct RegisteredEnvironment: Sendable, Equatable {
    public var toolchains: [ToolchainRecord]
    public var defaultToolchainID: String?
    public var sdks: [SDKRecord]

    static let maximumRegistryBytes = 4 << 20
    static let maximumRecordBytes = 1 << 20
    static let maximumSDKRecords = 256

    public init(toolchains: [ToolchainRecord] = [], defaultToolchainID: String? = nil, sdks: [SDKRecord] = []) {
        self.toolchains = toolchains
        self.defaultToolchainID = defaultToolchainID ?? toolchains.first?.id
        self.sdks = sdks.sorted(by: Self.newerFirst)
    }

    private struct ToolchainFile: Decodable {
        var toolchains: PreservedList<ToolchainRecord>?
        var defaultID: String?
    }

    public static func read(_ folder: DataFolder) -> RegisteredEnvironment {
        guard let root = CanonicalPath.resolve(folder.root.path) else { return RegisteredEnvironment() }
        var toolchains: [ToolchainRecord] = []
        var defaultID: String?
        if let data = BoundedFile.read(folder.toolchainRegistry.path, inside: root, limit: maximumRegistryBytes),
           let file = try? JSONCoding.decode(ToolchainFile.self, from: data)
        {
            toolchains = (file.toolchains?.items ?? []).map { record in
                var current = record
                current.path = record.path.map { BootstrapRootPath.rebased($0, onto: root) }
                return current
            }
            defaultID = file.defaultID
        }
        var sdks: [SDKRecord] = []
        if let directory = CanonicalPath.resolve(folder.sdkRegistry.path), CanonicalPath.isCanonical(directory, inside: root) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().prefix(maximumSDKRecords)
            for name in names {
                guard let data = BoundedFile.read(directory + "/" + name, inside: root, limit: maximumRecordBytes),
                      var record = try? JSONCoding.decode(SDKRecord.self, from: data) else { continue }
                record.path = BootstrapRootPath.rebased(record.path, onto: root)
                sdks.append(record)
            }
        }
        return RegisteredEnvironment(toolchains: toolchains, defaultToolchainID: defaultID, sdks: sdks)
    }

    static func newerFirst(_ lhs: SDKRecord, _ rhs: SDKRecord) -> Bool {
        switch lhs.version.compare(rhs.version, options: .numeric) {
        case .orderedDescending: true
        case .orderedAscending: false
        case .orderedSame: lhs.id < rhs.id
        }
    }
}

public struct ProjectManifestBinding: Sendable, Equatable {
    public static let manifestFile = "apelin-project.json"
    static let maximumManifestBytes = 1 << 20

    public var toolchainID: String?
    public var sdkID: String?
    public var deploymentTarget: String?

    public init(toolchainID: String? = nil, sdkID: String? = nil, deploymentTarget: String? = nil) {
        self.toolchainID = toolchainID; self.sdkID = sdkID; self.deploymentTarget = deploymentTarget
    }

    public init(manifest: JSONValue) {
        toolchainID = manifest.value(at: "environment.toolchain.id")?.stringValue
        sdkID = manifest.value(at: "environment.sdk.id")?.stringValue
        deploymentTarget = manifest["deploymentTarget"]?.stringValue
    }

    public static func read(projectDirectory: String) -> ProjectManifestBinding? {
        guard let root = CanonicalPath.resolve(projectDirectory),
              let data = BoundedFile.read(root + "/" + manifestFile, inside: root, limit: maximumManifestBytes),
              let manifest = try? JSONCoding.decode(JSONValue.self, from: data) else { return nil }
        return ProjectManifestBinding(manifest: manifest)
    }
}

/// Reads a regular file whole only when both path and opened fd (`F_GETPATH`) stay inside `root`.
public enum BoundedFile {
    public static func read(_ path: String, inside root: String, limit: Int) -> Data? {
        guard let real = CanonicalPath.resolve(path), CanonicalPath.isCanonical(real, inside: root) else { return nil }
        let fd = open(real, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var metadata = stat()
        guard fcntl(fd, F_GETPATH, &buffer) == 0,
              let opened = CanonicalPath.resolve(String(cString: buffer)),
              CanonicalPath.isCanonical(opened, inside: root),
              fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size <= off_t(limit),
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit
        else { return nil }
        return data
    }
}
