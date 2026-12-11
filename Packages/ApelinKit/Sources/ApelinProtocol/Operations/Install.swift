import ApelinCore
import Foundation

public struct InstallResult: Codable, Sendable, Equatable {
    public var installationID: String
    public var transactionID: String
    public var packageID: String
    public var version: String
    public var artifactDigest: String
    public var projectID: String?
    public var buildID: String?

    public init(
        installationID: String, transactionID: String, packageID: String, version: String,
        artifactDigest: String = "", projectID: String? = nil, buildID: String? = nil,
    ) {
        self.installationID = installationID; self.transactionID = transactionID; self.packageID = packageID
        self.version = version; self.artifactDigest = artifactDigest; self.projectID = projectID; self.buildID = buildID
    }
}

public struct InstallConflict: Codable, Sendable, Hashable {
    public enum Relation: String, Codable, Sendable { case file, conflicts, breaks }

    public var relation: Relation
    public var file: String?
    public var packageID: String
    public var version: String
    public var installationID: String?
    public var projectID: String?

    public init(relation: Relation, file: String? = nil, packageID: String, version: String, installationID: String? = nil, projectID: String? = nil) {
        self.relation = relation; self.file = file; self.packageID = packageID
        self.version = version; self.installationID = installationID; self.projectID = projectID
    }
}

public struct InstallPackageRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.installPackage
    public var artifactID: String
    public var digest: String
    public init(artifactID: String, digest: String) {
        self.artifactID = artifactID; self.digest = digest
    }
}

public struct RemovePackageRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.removePackage
    public var installationID: String
    public init(installationID: String) {
        self.installationID = installationID
    }
}

public struct InstallationListRequest: OperationRequest {
    public typealias Response = InstallationListResponse
    public static let operation = AppOperation.installationList
    public var packageID: String?
    public var projectID: String?
    public init(packageID: String? = nil, projectID: String? = nil) {
        self.packageID = packageID; self.projectID = projectID
    }
}

public struct InstallationSummary: Codable, Sendable, Equatable {
    public var installationID: String
    public var packageID: String
    public var version: String
    public var projectID: String?
    public var buildID: String?
    public var installedAt: Date
    public var removable: Bool
    public var reason: String?

    public init(
        installationID: String, packageID: String, version: String, projectID: String? = nil,
        buildID: String? = nil, installedAt: Date, removable: Bool, reason: String? = nil,
    ) {
        self.installationID = installationID; self.packageID = packageID; self.version = version
        self.projectID = projectID; self.buildID = buildID; self.installedAt = installedAt
        self.removable = removable; self.reason = reason
    }
}

public struct InstallationListResponse: Codable, Sendable, Equatable {
    public var installations: [InstallationSummary]
    public init(installations: [InstallationSummary]) {
        self.installations = installations
    }
}

public struct RespringRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.respring
    public init() {}
}

public enum ApprovalDescriptionKind: String, Codable, Sendable, CaseIterable { case build, packaging }
public enum ApprovalBaseline: String, Codable, Sendable { case matchesTemplate, approved, changed }

public struct ApprovalDigestStateRequest: OperationRequest {
    public typealias Response = ApprovalDigestStateResponse
    public static let operation = AppOperation.approvalDigestState
    public var projectID: String
    public var kind: ApprovalDescriptionKind
    public var digest: String

    public init(projectID: String, kind: ApprovalDescriptionKind, digest: String) {
        self.projectID = projectID; self.kind = kind; self.digest = digest
    }
}

public struct ApprovalDigestStateResponse: Codable, Sendable, Equatable {
    public var baseline: ApprovalBaseline
    public var templateDigest: String?
    public var lastApprovedDigest: String?

    public init(baseline: ApprovalBaseline, templateDigest: String?, lastApprovedDigest: String?) {
        self.baseline = baseline; self.templateDigest = templateDigest; self.lastApprovedDigest = lastApprovedDigest
    }
}

public extension ApelinService {
    func installPackage(artifactID: String, digest: String) async throws -> TaskHandle {
        try await send(InstallPackageRequest(artifactID: artifactID, digest: digest))
    }

    func removePackage(installationID: String) async throws -> TaskHandle {
        try await send(RemovePackageRequest(installationID: installationID))
    }

    func installationList(packageID: String? = nil, projectID: String? = nil) async throws -> InstallationListResponse {
        try await send(InstallationListRequest(packageID: packageID, projectID: projectID))
    }

    func respring() async throws {
        _ = try await send(RespringRequest())
    }

    func approvalDigestState(projectID: String, kind: ApprovalDescriptionKind, digest: String) async throws -> ApprovalDigestStateResponse {
        try await send(ApprovalDigestStateRequest(projectID: projectID, kind: kind, digest: digest))
    }
}
