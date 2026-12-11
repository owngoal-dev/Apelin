public struct SDKRecord: Codable, Sendable, Equatable {
    public var id: String
    public var canonicalName: String
    public var version: String
    public var path: String
    public var targets: [String]
    public var warnings: [String]
    public var digest: String?
    public var swiftCompilerVersion: String?
    public var origin: String?

    public init(
        id: String, canonicalName: String, version: String, path: String, targets: [String] = [],
        warnings: [String] = [], digest: String? = nil, swiftCompilerVersion: String? = nil, origin: String? = nil,
    ) {
        self.id = id; self.canonicalName = canonicalName; self.version = version; self.path = path
        self.targets = targets; self.warnings = warnings; self.digest = digest
        self.swiftCompilerVersion = swiftCompilerVersion; self.origin = origin
    }
}

public struct SDKSourceStatus: Codable, Sendable, Equatable {
    public var name: String
    public var url: String
    public var enabled: Bool
    public var branchPrefix: String
    public var note: String?
    public var branches: [String]?
    public var problem: String?

    public init(name: String, url: String, enabled: Bool, branchPrefix: String = "sdk/", note: String? = nil, branches: [String]? = nil, problem: String? = nil) {
        self.name = name; self.url = url; self.enabled = enabled; self.branchPrefix = branchPrefix
        self.note = note; self.branches = branches; self.problem = problem
    }
}

public struct SDKListRequest: OperationRequest {
    public typealias Response = SDKListResponse
    public static let operation = AppOperation.sdkList
    public var includeSources: Bool?
    public var readSources: Bool?

    public init(includeSources: Bool? = nil, readSources: Bool? = nil) {
        self.includeSources = includeSources; self.readSources = readSources
    }
}

public struct SDKListResponse: Codable, Sendable, Equatable {
    public var sdks: [SDKRecord]
    public var activeTasks: [TaskHandle]
    public var sources: [SDKSourceStatus]?

    public init(sdks: [SDKRecord] = [], activeTasks: [TaskHandle] = [], sources: [SDKSourceStatus]? = nil) {
        self.sdks = sdks; self.activeTasks = activeTasks; self.sources = sources
    }
}

public enum SDKSource: Codable, Sendable, Equatable {
    case repository(url: String, branch: String)
    case url(String)
    case file(DescriptorSlot)
    case inbox(path: String)
}

public struct SDKImportRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.sdkImport
    public var source: SDKSource
    public init(source: SDKSource) {
        self.source = source
    }
}

public struct SDKRemoveRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.sdkRemove
    public var id: String
    public init(id: String) {
        self.id = id
    }
}

public extension ApelinService {
    func sdkList(includeSources: Bool = false, readSources: Bool = false) async throws -> SDKListResponse {
        try await send(SDKListRequest(includeSources: includeSources ? true : nil, readSources: readSources ? true : nil))
    }

    func sdkImport(_ source: SDKSource, descriptors: [OwnedDescriptor] = []) async throws -> TaskHandle {
        try await send(SDKImportRequest(source: source), descriptors: descriptors)
    }

    func sdkRemove(id: String) async throws {
        _ = try await send(SDKRemoveRequest(id: id))
    }
}
