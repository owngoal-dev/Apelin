public enum BuildConfiguration: String, Codable, Sendable { case debug, release }

public struct BuildArtifact: Codable, Sendable, Equatable {
    public var artifactID: String
    public var digest: String
    public var packageID: String
    public var version: String
    public var dsymUUIDs: [String]
    public var buildID: String?
    public var bootstrap: String?
    public var packagingDigest: String?
    public var path: String?
    public var projectID: String?
    public var packageFiles: [String]?
    public static let maximumPackageFiles = 256

    public init(
        artifactID: String, digest: String, packageID: String, version: String, dsymUUIDs: [String] = [],
        buildID: String? = nil, bootstrap: String? = nil, packagingDigest: String? = nil,
        path: String? = nil, projectID: String? = nil, packageFiles: [String]? = nil,
    ) {
        self.artifactID = artifactID; self.digest = digest; self.packageID = packageID; self.version = version
        self.dsymUUIDs = dsymUUIDs; self.buildID = buildID; self.bootstrap = bootstrap
        self.packagingDigest = packagingDigest; self.path = path; self.projectID = projectID; self.packageFiles = packageFiles
    }
}

public struct BuildLoadCheck: Codable, Sendable, Equatable {
    public var buildID: String
    public var marker: String
    public var markerSubsystem: String
    public var dylibLogicalPath: String
    public var dylibInstalledPath: String
    public var filterPlistLogicalPath: String
    public var filterPlistInstalledPath: String
    public var bundles: [String]
    public var executables: [String]
    public var classes: [String]

    public init(
        buildID: String, marker: String, markerSubsystem: String, dylibLogicalPath: String,
        dylibInstalledPath: String, filterPlistLogicalPath: String, filterPlistInstalledPath: String,
        bundles: [String], executables: [String], classes: [String],
    ) {
        self.buildID = buildID; self.marker = marker; self.markerSubsystem = markerSubsystem
        self.dylibLogicalPath = dylibLogicalPath; self.dylibInstalledPath = dylibInstalledPath
        self.filterPlistLogicalPath = filterPlistLogicalPath; self.filterPlistInstalledPath = filterPlistInstalledPath
        self.bundles = bundles; self.executables = executables; self.classes = classes
    }

    public static func marker(buildID: String) -> String {
        "ApelinLoaded \(buildID)"
    }
}

public enum BuildBootstrap: String, Codable, Sendable, CaseIterable { case roothide, rootless }

public struct BuildStartRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.buildStart
    public var projectID: String
    public var configuration: BuildConfiguration
    public var bootstrap: BuildBootstrap?
    public var approvedBuildDigest: String?

    public init(projectID: String, configuration: BuildConfiguration = .debug, bootstrap: BuildBootstrap? = nil, approvedBuildDigest: String? = nil) {
        self.projectID = projectID; self.configuration = configuration
        self.bootstrap = bootstrap; self.approvedBuildDigest = approvedBuildDigest
    }
}

public enum BuildAttachTag: TaskOperationTag { public static let operation = AppOperation.buildAttach }
public enum BuildCancelTag: TaskOperationTag { public static let operation = AppOperation.buildCancel }
public typealias BuildAttachRequest = TaskAttach<BuildAttachTag>
public typealias BuildCancelRequest = TaskCancel<BuildCancelTag>

public extension ApelinService {
    func buildStart(projectID: String, configuration: BuildConfiguration = .debug, bootstrap: BuildBootstrap? = nil) async throws -> TaskHandle {
        try await send(BuildStartRequest(projectID: projectID, configuration: configuration, bootstrap: bootstrap))
    }

    func buildCancel(taskID: TaskID) async throws {
        _ = try await send(BuildCancelRequest(taskID: taskID))
    }
}
