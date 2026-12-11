public struct DistributionRepository: Codable, Sendable, Equatable, Hashable {
    public var fullName: String
    public var url: String
    public var sourceURL: String
    public var projectID: String
    public var projectName: String

    public init(fullName: String, url: String, sourceURL: String, projectID: String, projectName: String) {
        self.fullName = fullName; self.url = url; self.sourceURL = sourceURL; self.projectID = projectID; self.projectName = projectName
    }
}

public struct DistributionRepositoryCandidate: Codable, Sendable, Equatable, Hashable {
    public var fullName: String
    public var isPrivate: Bool
    public var description: String?
    public var hasPages: Bool

    public init(fullName: String, isPrivate: Bool, description: String? = nil, hasPages: Bool = false) {
        self.fullName = fullName; self.isPrivate = isPrivate; self.description = description; self.hasPages = hasPages
    }
}

public struct DistributionRepositoryListRequest: OperationRequest {
    public typealias Response = DistributionRepositoryListResponse
    public static let operation = AppOperation.distributionRepositoryList
    public var repositories: Bool
    public init(repositories: Bool = true) {
        self.repositories = repositories
    }
}

public struct DistributionRepositoryListResponse: Codable, Sendable, Equatable {
    public var account: String?
    public var linked: DistributionRepository?
    public var repositories: [DistributionRepositoryCandidate]
    public var organizations: [String]

    public init(account: String? = nil, linked: DistributionRepository? = nil, repositories: [DistributionRepositoryCandidate] = [], organizations: [String] = []) {
        self.account = account; self.linked = linked; self.repositories = repositories; self.organizations = organizations
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        account = try c.decodeIfPresent(String.self, forKey: .account)
        linked = try c.decodeIfPresent(DistributionRepository.self, forKey: .linked)
        repositories = try c.decode([DistributionRepositoryCandidate].self, forKey: .repositories)
        organizations = try c.decodeIfPresent([String].self, forKey: .organizations) ?? []
    }
}

public struct DistributionRepositoryCreateRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.distributionRepositoryCreate
    public var name: String
    public var description: String?
    public var owner: String?

    public init(name: String, description: String? = nil, owner: String? = nil) {
        self.name = name; self.description = description; self.owner = owner
    }
}

public struct DistributionRepositoryLinkRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.distributionRepositoryLink
    public var fullName: String
    public var overwrite: Bool

    public init(fullName: String, overwrite: Bool = false) {
        self.fullName = fullName; self.overwrite = overwrite
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fullName = try c.decode(String.self, forKey: .fullName)
        overwrite = try c.decodeIfPresent(Bool.self, forKey: .overwrite) ?? false
    }
}

public struct DistributionRepositoryUnlinkRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.distributionRepositoryUnlink
    public init() {}
}

public struct DistributionPublishRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.distributionPublish
    public static let maximumFiles = 16
    public var files: [String]
    public var digests: [String]?
    public var repository: String?

    public init(files: [String], digests: [String]? = nil, repository: String? = nil) {
        self.files = files; self.digests = digests; self.repository = repository
    }

    public static func isDigest(_ digest: String) -> Bool {
        let hex = digest.utf8.dropFirst(7)
        return digest.hasPrefix("sha256:") && hex.count == 64 && hex.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }
}

public struct DistributionReleaseRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.distributionRelease
    public static let maximumFiles = DistributionPublishRequest.maximumFiles
    public static let maximumNotesBytes = 16 * 1024
    public static let checksumsName = "SHA256SUMS"

    public var projectID: String
    public var repository: String
    public var files: [String]
    public var digests: [String]
    public var tag: String?
    public var commit: String?
    public var notes: String?

    public init(projectID: String, repository: String, files: [String], digests: [String], tag: String? = nil, commit: String? = nil, notes: String? = nil) {
        self.projectID = projectID; self.repository = repository; self.files = files; self.digests = digests
        self.tag = tag; self.commit = commit; self.notes = notes
    }

    public static func tag(forVersion version: String) -> String? {
        let tag = "v" + version
        guard (2 ... 128).contains(tag.count), isPlainName(tag), !tag.contains(".."), !tag.hasSuffix("."), !tag.hasSuffix(".lock") else { return nil }
        return tag
    }

    public static func isAssetName(_ name: String) -> Bool {
        (1 ... 255).contains(name.count) && isPlainName(name) && !name.hasPrefix(".") && !name.hasSuffix(".")
    }

    public static func isCommit(_ text: String) -> Bool {
        text.utf8.count == 40 && text.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    private static func isPlainName(_ text: String) -> Bool {
        text.utf8.allSatisfy { (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || "._-".utf8.contains($0) }
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else { return "Name the GitHub repository as owner/name, such as octocat/hello-world." }
        guard !files.isEmpty, files.count <= Self.maximumFiles else { return "Release between 1 and \(Self.maximumFiles) packages at a time." }
        guard digests.count == files.count else { return "Name one digest for each package: \(files.count) packages, \(digests.count) digests." }
        guard digests.allSatisfy(DistributionPublishRequest.isDigest) else {
            return "A package's digest is sha256: and 64 lowercase hex digits, as its build recorded it."
        }
        if let tag, !tag.hasPrefix("v") || Self.tag(forVersion: String(tag.dropFirst())) != tag {
            return "\(tag) is not a tag Apelin makes: it makes v and the packages' version, such as v1.0.2."
        }
        if let commit, !Self.isCommit(commit) {
            return "Name the commit by its full 40-digit ID."
        }
        if let notes {
            guard notes.utf8.count <= Self.maximumNotesBytes else { return "The release notes are at most \(Self.maximumNotesBytes / 1024) KB." }
            guard !notes.unicodeScalars.contains("\0") else { return "The release notes hold a NUL character." }
        }
        return nil
    }
}

public struct DistributionReleaseResult: Codable, Sendable, Equatable {
    public var repository: String
    public var tag: String
    public var commit: String
    public var url: String
    public var uploaded: [String]
    public var skipped: [String]
    public var checksums: String
    public var created: Bool
    public var warnings: [String]

    public init(
        repository: String, tag: String, commit: String, url: String,
        uploaded: [String], skipped: [String], checksums: String, created: Bool, warnings: [String] = [],
    ) {
        self.repository = repository; self.tag = tag; self.commit = commit; self.url = url
        self.uploaded = uploaded; self.skipped = skipped; self.checksums = checksums; self.created = created; self.warnings = warnings
    }
}

public extension ApelinError.Reason {
    static let notPushed = ApelinError.Reason(rawValue: "notPushed")
}

public struct FeedbackSendRequest: OperationRequest {
    public typealias Response = FeedbackSendResponse
    public static let operation = AppOperation.feedbackSend
    public var title: String
    public var body: String
    public init(title: String, body: String) {
        self.title = title; self.body = body
    }
}

public struct FeedbackSendResponse: Codable, Sendable, Equatable {
    public var number: Int
    public var url: String
    public init(number: Int, url: String) {
        self.number = number; self.url = url
    }
}

public struct FeedbackReadRequest: OperationRequest {
    public typealias Response = FeedbackReadResponse
    public static let operation = AppOperation.feedbackRead
    public var number: Int
    public init(number: Int) {
        self.number = number
    }
}

public struct FeedbackReadResponse: Codable, Sendable, Equatable {
    public var number: Int
    public var url: String
    public var title: String
    public var body: String
    public var footer: String?
    public var author: String
    public var state: String
    public var isAuthor: Bool

    public init(number: Int, url: String, title: String, body: String, footer: String?, author: String, state: String, isAuthor: Bool) {
        self.number = number; self.url = url; self.title = title; self.body = body
        self.footer = footer; self.author = author; self.state = state; self.isAuthor = isAuthor
    }
}

public struct FeedbackEditRequest: OperationRequest {
    public typealias Response = FeedbackEditResponse
    public static let operation = AppOperation.feedbackEdit
    public var number: Int
    public var title: String?
    public var body: String?
    public var expectedTitle: String
    public var expectedBody: String

    public init(number: Int, title: String?, body: String?, expectedTitle: String, expectedBody: String) {
        self.number = number; self.title = title; self.body = body; self.expectedTitle = expectedTitle; self.expectedBody = expectedBody
    }
}

public struct FeedbackEditResponse: Codable, Sendable, Equatable {
    public var number: Int
    public var url: String
    public var title: String
    public var body: String
    public init(number: Int, url: String, title: String, body: String) {
        self.number = number; self.url = url; self.title = title; self.body = body
    }
}

public struct FeedbackStarStateRequest: OperationRequest {
    public typealias Response = FeedbackStarResponse
    public static let operation = AppOperation.feedbackStarState
    public init() {}
}

public struct FeedbackStarRequest: OperationRequest {
    public typealias Response = FeedbackStarResponse
    public static let operation = AppOperation.feedbackStar
    public init() {}
}

public struct FeedbackStarResponse: Codable, Sendable, Equatable {
    public var repository: String
    public var starred: Bool
    public init(repository: String, starred: Bool) {
        self.repository = repository; self.starred = starred
    }
}

public extension ApelinService {
    func distributionRepositoryList(repositories: Bool = true) async throws -> DistributionRepositoryListResponse {
        try await send(DistributionRepositoryListRequest(repositories: repositories))
    }

    func distributionRepositoryCreate(name: String, description: String? = nil, owner: String? = nil) async throws -> TaskHandle {
        try await send(DistributionRepositoryCreateRequest(name: name, description: description, owner: owner))
    }

    func distributionRepositoryLink(fullName: String, overwrite: Bool = false) async throws -> TaskHandle {
        try await send(DistributionRepositoryLinkRequest(fullName: fullName, overwrite: overwrite))
    }

    func distributionRepositoryUnlink() async throws {
        _ = try await send(DistributionRepositoryUnlinkRequest())
    }

    func distributionPublish(files: [String], digests: [String]? = nil, repository: String? = nil) async throws -> TaskHandle {
        try await send(DistributionPublishRequest(files: files, digests: digests, repository: repository))
    }

    func distributionRelease(_ request: DistributionReleaseRequest) async throws -> TaskHandle {
        try await send(request)
    }

    func feedbackSend(title: String, body: String) async throws -> FeedbackSendResponse {
        try await send(FeedbackSendRequest(title: title, body: body))
    }

    func feedbackRead(number: Int) async throws -> FeedbackReadResponse {
        try await send(FeedbackReadRequest(number: number))
    }

    func feedbackEdit(_ request: FeedbackEditRequest) async throws -> FeedbackEditResponse {
        try await send(request)
    }

    func feedbackStarState() async throws -> FeedbackStarResponse {
        try await send(FeedbackStarStateRequest())
    }

    func feedbackStar() async throws -> FeedbackStarResponse {
        try await send(FeedbackStarRequest())
    }
}
