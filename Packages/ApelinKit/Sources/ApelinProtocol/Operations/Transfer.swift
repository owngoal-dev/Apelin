import ApelinCore
import Foundation

public enum TransferKind: String, Codable, Sendable, CaseIterable {
    case toolchain, sdk, project

    public var fileExtension: String {
        switch self {
        case .toolchain: "apetc"
        case .sdk: "apesdk"
        case .project: "apeproj"
        }
    }

    public var typeIdentifier: String {
        switch self {
        case .toolchain: "wiki.qaq.apelin.toolchain-package"
        case .sdk: "wiki.qaq.apelin.sdk-package"
        case .project: "wiki.qaq.apelin.project-package"
        }
    }

    public init?(fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard let kind = Self.allCases.first(where: { $0.fileExtension == ext }) else { return nil }
        self = kind
    }
}

public struct TransferMember: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case file, directory, link }

    public var path: String
    public var kind: Kind
    public var size: Int64?
    public var sha256: String?
    public var executable: Bool?
    public var target: String?

    public init(path: String, kind: Kind, size: Int64? = nil, sha256: String? = nil, executable: Bool? = nil, target: String? = nil) {
        self.path = path; self.kind = kind; self.size = size; self.sha256 = sha256; self.executable = executable; self.target = target
    }
}

public struct TransferToolchain: Codable, Sendable, Equatable {
    public var record: ToolchainRecord
    public var retargetScheme: Int
    public var productID: String
    public var sourceSHA256: String
    public var bootstrap: String
    public var architecture: String
    public var minimumOS: String

    public init(record: ToolchainRecord, retargetScheme: Int, productID: String, sourceSHA256: String, bootstrap: String, architecture: String, minimumOS: String) {
        self.record = record; self.retargetScheme = retargetScheme; self.productID = productID; self.sourceSHA256 = sourceSHA256
        self.bootstrap = bootstrap; self.architecture = architecture; self.minimumOS = minimumOS
    }
}

public struct TransferSDK: Codable, Sendable, Equatable {
    public var record: SDKRecord
    public init(record: SDKRecord) {
        self.record = record
    }
}

public struct TransferProject: Codable, Sendable, Equatable {
    public var projectID: String
    public var name: String
    public var templateExtensionID: String?
    public var templateID: String?
    public var templateVersion: String?
    public var descriptionDigests: DescriptionDigests?
    public var toolchainID: String?
    public var sdkID: String?
    public var includesRepository: Bool
    public var remoteURL: String?
    public var ignoredCount: Int?

    public init(
        projectID: String, name: String, templateExtensionID: String? = nil, templateID: String? = nil,
        templateVersion: String? = nil, descriptionDigests: DescriptionDigests? = nil, toolchainID: String? = nil,
        sdkID: String? = nil, includesRepository: Bool = false, remoteURL: String? = nil, ignoredCount: Int? = nil,
    ) {
        self.projectID = projectID; self.name = name; self.templateExtensionID = templateExtensionID
        self.templateID = templateID; self.templateVersion = templateVersion; self.descriptionDigests = descriptionDigests
        self.toolchainID = toolchainID; self.sdkID = sdkID; self.includesRepository = includesRepository
        self.remoteURL = remoteURL; self.ignoredCount = ignoredCount
    }
}

public struct TransferManifest: Codable, Sendable, Equatable {
    public static let currentFormatVersion = 1
    public static let fileName = "manifest.json"
    public static let payloadPrefix = "payload/"

    public var formatVersion: Int
    public var kind: TransferKind
    public var id: String
    public var name: String
    public var createdBy: String
    public var created: Date
    public var members: [TransferMember]
    public var toolchain: TransferToolchain?
    public var sdk: TransferSDK?
    public var project: TransferProject?

    public init(
        formatVersion: Int = Self.currentFormatVersion, kind: TransferKind, id: String, name: String,
        createdBy: String, created: Date = Date(), members: [TransferMember] = [],
        toolchain: TransferToolchain? = nil, sdk: TransferSDK? = nil, project: TransferProject? = nil,
    ) {
        self.formatVersion = formatVersion; self.kind = kind; self.id = id; self.name = name
        self.createdBy = createdBy; self.created = created; self.members = members
        self.toolchain = toolchain; self.sdk = sdk; self.project = project
    }

    public var payloadBytes: Int64 {
        members.reduce(0) { $0 + ($1.kind == .file ? max(0, $1.size ?? 0) : 0) }
    }

    public var summary: TransferSummary {
        TransferSummary(
            formatVersion: formatVersion, kind: kind, id: id, name: name, createdBy: createdBy, created: created,
            fileCount: members.filter { $0.kind == .file }.count, payloadBytes: payloadBytes,
            toolchain: toolchain, sdk: sdk, project: project,
        )
    }
}

public struct TransferSummary: Codable, Sendable, Equatable {
    public var formatVersion: Int
    public var kind: TransferKind
    public var id: String
    public var name: String
    public var createdBy: String
    public var created: Date
    public var fileCount: Int
    public var payloadBytes: Int64
    public var toolchain: TransferToolchain?
    public var sdk: TransferSDK?
    public var project: TransferProject?

    public init(
        formatVersion: Int, kind: TransferKind, id: String, name: String, createdBy: String,
        created: Date, fileCount: Int, payloadBytes: Int64,
        toolchain: TransferToolchain? = nil, sdk: TransferSDK? = nil, project: TransferProject? = nil,
    ) {
        self.formatVersion = formatVersion; self.kind = kind; self.id = id; self.name = name
        self.createdBy = createdBy; self.created = created; self.fileCount = fileCount; self.payloadBytes = payloadBytes
        self.toolchain = toolchain; self.sdk = sdk; self.project = project
    }
}

public enum TransferSource: Codable, Sendable, Equatable {
    case file(DescriptorSlot)
    case inbox(path: String)
    case exported(path: String)
}

public struct TransferExportRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.transferExport
    public var kind: TransferKind
    public var id: String
    public var createdBy: String?
    public init(kind: TransferKind, id: String, createdBy: String? = nil) {
        self.kind = kind; self.id = id; self.createdBy = createdBy
    }
}

public struct TransferExport: Codable, Sendable, Equatable {
    public var path: String
    public var exportedPath: String
    public var fileName: String
    public var size: Int64
    public var sha256: String
    public var summary: TransferSummary

    public init(path: String, exportedPath: String, fileName: String, size: Int64, sha256: String, summary: TransferSummary) {
        self.path = path; self.exportedPath = exportedPath; self.fileName = fileName; self.size = size; self.sha256 = sha256; self.summary = summary
    }
}

public struct TransferInspectRequest: OperationRequest {
    public typealias Response = TransferInspection
    public static let operation = AppOperation.transferInspect
    public var source: TransferSource
    public var fileName: String?
    public init(source: TransferSource, fileName: String? = nil) {
        self.source = source; self.fileName = fileName
    }
}

public struct TransferInspection: Codable, Sendable, Equatable {
    public var summary: TransferSummary
    public var fileSize: Int64
    public var importable: Bool
    public var problems: [String]
    public var notes: [String]
    public var existingID: String?
    public var suggestedName: String?

    public init(
        summary: TransferSummary, fileSize: Int64, importable: Bool, problems: [String] = [],
        notes: [String] = [], existingID: String? = nil, suggestedName: String? = nil,
    ) {
        self.summary = summary; self.fileSize = fileSize; self.importable = importable
        self.problems = problems; self.notes = notes; self.existingID = existingID; self.suggestedName = suggestedName
    }
}

public struct TransferImportRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.transferImport
    public var source: TransferSource
    public var fileName: String?
    public var kind: TransferKind?
    public var projectName: String?

    public init(source: TransferSource, fileName: String? = nil, kind: TransferKind? = nil, projectName: String? = nil) {
        self.source = source; self.fileName = fileName; self.kind = kind; self.projectName = projectName
    }
}

public struct TransferProjectResult: Codable, Sendable, Equatable {
    public var projectID: String
    public var name: String
    public var path: String
    public var previousProjectID: String?
    public var includesRepository: Bool

    public init(projectID: String, name: String, path: String, previousProjectID: String? = nil, includesRepository: Bool = false) {
        self.projectID = projectID; self.name = name; self.path = path; self.previousProjectID = previousProjectID; self.includesRepository = includesRepository
    }
}

public extension ApelinService {
    func transferExport(kind: TransferKind, id: String, createdBy: String? = nil) async throws -> TaskHandle {
        try await send(TransferExportRequest(kind: kind, id: id, createdBy: createdBy))
    }

    func transferInspect(_ source: TransferSource, fileName: String? = nil, descriptors: [OwnedDescriptor] = []) async throws -> TransferInspection {
        try await send(TransferInspectRequest(source: source, fileName: fileName), descriptors: descriptors)
    }

    func transferImport(_ request: TransferImportRequest, descriptors: [OwnedDescriptor] = []) async throws -> TaskHandle {
        try await send(request, descriptors: descriptors)
    }
}
