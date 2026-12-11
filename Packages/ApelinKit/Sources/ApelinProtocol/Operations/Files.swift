import Foundation

public struct FileVersion: Codable, Sendable, Equatable {
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    public var modified: Double
    public var sha256: String?

    public init(device: UInt64, inode: UInt64, size: Int64, modified: Double, sha256: String? = nil) {
        self.device = device; self.inode = inode; self.size = size; self.modified = modified; self.sha256 = sha256
    }
}

public struct FileReadRequest: OperationRequest {
    public typealias Response = FileReadResponse
    public static let operation = AppOperation.fileRead
    public var scopeID: String
    public var relativePath: String
    public init(scopeID: String, relativePath: String) {
        self.scopeID = scopeID; self.relativePath = relativePath
    }
}

public struct FileReadResponse: Codable, Sendable, Equatable {
    public var descriptor: DescriptorSlot
    public var version: FileVersion
    public var path: String
    public init(descriptor: DescriptorSlot, version: FileVersion, path: String) {
        self.descriptor = descriptor; self.version = version; self.path = path
    }
}

public struct ProtectedEditOpenRequest: OperationRequest {
    public typealias Response = ProtectedEditOpenResponse
    public static let operation = AppOperation.protectedEditOpen
    public var path: String
    public init(path: String) {
        self.path = path
    }
}

public struct ProtectedEditOpenResponse: Codable, Sendable, Equatable {
    public var grantID: String
    public var expiresIn: Int
    public var descriptor: DescriptorSlot
    public var path: String
    public var version: FileVersion
    public var needsConfirmation: Bool
    public var backups: [String]

    public init(
        grantID: String, expiresIn: Int, descriptor: DescriptorSlot, path: String,
        version: FileVersion, needsConfirmation: Bool = false, backups: [String] = [],
    ) {
        self.grantID = grantID; self.expiresIn = expiresIn; self.descriptor = descriptor; self.path = path
        self.version = version; self.needsConfirmation = needsConfirmation; self.backups = backups
    }
}

public struct ProtectedEditCommitRequest: OperationRequest {
    public typealias Response = ProtectedEditCommitResponse
    public static let operation = AppOperation.protectedEditCommit
    public var grantID: String
    public var contents: DescriptorSlot?
    public var contentsBase64: String?
    public var expectedVersion: FileVersion
    public var confirmed: Bool

    public init(grantID: String, contents: DescriptorSlot?, contentsBase64: String? = nil, expectedVersion: FileVersion, confirmed: Bool = false) {
        self.grantID = grantID; self.contents = contents; self.contentsBase64 = contentsBase64
        self.expectedVersion = expectedVersion; self.confirmed = confirmed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantID = try c.decode(String.self, forKey: .grantID)
        contents = try c.decodeIfPresent(DescriptorSlot.self, forKey: .contents)
        contentsBase64 = try c.decodeIfPresent(String.self, forKey: .contentsBase64)
        expectedVersion = try c.decode(FileVersion.self, forKey: .expectedVersion)
        confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
    }
}

public struct ProtectedEditCommitResponse: Codable, Sendable, Equatable {
    public var version: FileVersion
    public var backupID: String
    public init(version: FileVersion, backupID: String) {
        self.version = version; self.backupID = backupID
    }
}
