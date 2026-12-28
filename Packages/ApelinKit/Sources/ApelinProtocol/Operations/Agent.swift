import Foundation

public enum ApprovalMode: String, Codable, Sendable {
    case relaxed, confirm, full
    public var asks: Bool {
        self == .confirm
    }
}

public enum ApprovalDecision: String, Codable, Sendable { case approve, deny }
public enum ApprovalScope: String, Codable, Sendable { case once, session }

public struct AgentSessionSummary: Codable, Sendable, Equatable {
    public var sessionID: String
    public var task: TaskHandle
    public var projectID: String?
    public var projectName: String?
    public var title: String?
    public var state: TaskState
    public var updatedAt: Date
    public var parentSessionID: String?
    public var provider: AgentProvider?
    public var model: String?
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?

    public init(
        sessionID: String, task: TaskHandle, projectID: String? = nil, projectName: String? = nil,
        title: String? = nil, state: TaskState, updatedAt: Date, parentSessionID: String? = nil,
        provider: AgentProvider? = nil, model: String? = nil,
        reasoningEffort: AgentReasoningEffort? = nil, serviceTier: AgentServiceTier? = nil,
    ) {
        self.sessionID = sessionID; self.task = task; self.projectID = projectID; self.projectName = projectName
        self.title = title; self.state = state; self.updatedAt = updatedAt; self.parentSessionID = parentSessionID
        self.provider = provider; self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
    }
}

public enum AgentConversations {
    public static let maximumOpenChildren = 6
    public static let maximumDepth = 2
    public static let openedEventKind = "conversationOpened"
}

public enum ApelinLink {
    public static let scheme = "apelin"
    public static func conversation(_ sessionID: String) -> String {
        "\(scheme)://conversation/\(sessionID)"
    }

    public static func project(_ projectID: String) -> String {
        "\(scheme)://project/\(projectID)"
    }
}

public enum AgentProvider: Hashable, Sendable {
    case githubCopilot, anthropic, anthropicOAuth, openAICompatible
    case openAICodex, cursor, devin, kiro, qoder, qoderCN, workBuddy, workBuddyAI
    case trae, traeIntl, raccoon, kimiCoding, kimiCodingGlobal, xai, googleAIUltra, zai, zaiCodingCN, openRouter
    case openAI, google, deepSeek, fireworksNexus, openCodeGo, openCodeZen
    case openAICompatibleEndpoint(Int)
}

extension AgentProvider: RawRepresentable, Codable, CaseIterable {
    public static let endpointNumbers = 2 ... 99
    private static let endpointPrefix = "openAICompatible."

    public static let allCases: [AgentProvider] = [
        .githubCopilot, .anthropic, .anthropicOAuth, .openAICompatible, .openAICodex, .cursor, .devin, .kiro,
        .qoder, .qoderCN, .workBuddy, .workBuddyAI, .trae, .traeIntl, .raccoon, .kimiCoding, .kimiCodingGlobal,
        .xai, .googleAIUltra, .zai, .zaiCodingCN, .openRouter, .openAI, .google, .deepSeek, .fireworksNexus, .openCodeGo, .openCodeZen,
    ]
    private static let byName = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })

    public var rawValue: String {
        switch self {
        case .githubCopilot: "githubCopilot"
        case .anthropic: "anthropic"
        case .anthropicOAuth: "anthropicOAuth"
        case .openAICompatible: "openAICompatible"
        case .openAICodex: "openAICodex"
        case .cursor: "cursor"
        case .devin: "devin"
        case .kiro: "kiro"
        case .qoder: "qoder"
        case .qoderCN: "qoderCN"
        case .workBuddy: "workBuddy"
        case .workBuddyAI: "workBuddyAI"
        case .trae: "trae"
        case .traeIntl: "traeIntl"
        case .raccoon: "raccoon"
        case .kimiCoding: "kimiCoding"
        case .kimiCodingGlobal: "kimiCodingGlobal"
        case .xai: "xai"
        case .googleAIUltra: "googleAIUltra"
        case .zai: "zai"
        case .zaiCodingCN: "zaiCodingCN"
        case .openRouter: "openRouter"
        case .openAI: "openAI"
        case .google: "google"
        case .deepSeek: "deepSeek"
        case .fireworksNexus: "fireworksNexus"
        case .openCodeGo: "openCodeGo"
        case .openCodeZen: "openCodeZen"
        case let .openAICompatibleEndpoint(number): Self.endpointPrefix + String(number)
        }
    }

    public init?(rawValue: String) {
        if let fixed = Self.byName[rawValue] {
            self = fixed; return
        }
        guard rawValue.hasPrefix(Self.endpointPrefix),
              let number = Int(rawValue.dropFirst(Self.endpointPrefix.count)),
              Self.endpointNumbers.contains(number),
              Self.endpointPrefix + String(number) == rawValue
        else { return nil }
        self = .openAICompatibleEndpoint(number)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        guard let provider = Self(rawValue: name) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown provider \(name)")
        }
        self = provider
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct RetiredAgentProvider: Sendable, Equatable {
    public var name: String
    public var storeID: String
    public init(name: String, storeID: String) {
        self.name = name; self.storeID = storeID
    }
}

public extension AgentProvider {
    static let retired: [RetiredAgentProvider] = [
        RetiredAgentProvider(name: "antigravity", storeID: "antigravity"),
        RetiredAgentProvider(name: "antigravity", storeID: "agy"),
    ]

    var kind: AgentProvider {
        if case .openAICompatibleEndpoint = self {
            .openAICompatible
        } else {
            self
        }
    }
}

public enum AgentReasoningEffort: String, Codable, Sendable, CaseIterable {
    case off, minimal, low, medium, high, xhigh, max
}

public enum AgentServiceTier: String, Codable, Sendable, CaseIterable { case priority, ultrafast }

public struct AgentOpenRequest: OperationRequest {
    public typealias Response = AgentOpenResponse
    public static let operation = AppOperation.agentOpen
    public var projectID: String?
    public var projectName: String?
    public var temporaryID: String?
    public var sessionID: String?
    public var provider: AgentProvider?
    public var model: String?
    public var approvalMode: ApprovalMode
    public var asksBeforeScreen: Bool?
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?
    public var modelLimits: AgentModelLimits?
    public var prompt: String?
    public var closeWhenFinished: Bool?
    public var title: String?
    public var hostRestarted: Bool?

    public init(
        projectID: String? = nil, projectName: String? = nil, temporaryID: String? = nil,
        sessionID: String? = nil, provider: AgentProvider? = nil, model: String? = nil,
        approvalMode: ApprovalMode = .confirm, asksBeforeScreen: Bool? = nil,
        reasoningEffort: AgentReasoningEffort? = nil, serviceTier: AgentServiceTier? = nil,
        modelLimits: AgentModelLimits? = nil, prompt: String? = nil, closeWhenFinished: Bool? = nil,
        title: String? = nil, hostRestarted: Bool? = nil,
    ) {
        self.projectID = projectID; self.projectName = projectName; self.temporaryID = temporaryID
        self.sessionID = sessionID; self.provider = provider; self.model = model
        self.approvalMode = approvalMode; self.asksBeforeScreen = asksBeforeScreen
        self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier; self.modelLimits = modelLimits
        self.prompt = prompt; self.closeWhenFinished = closeWhenFinished; self.title = title; self.hostRestarted = hostRestarted
    }
}

public struct AgentOpenResponse: Codable, Sendable, Equatable {
    public var sessionID: String
    public var task: TaskHandle
    public init(sessionID: String, task: TaskHandle) {
        self.sessionID = sessionID; self.task = task
    }
}

/// Ties a video the user attached to the frames taken from it, which travel as attachments of their own (issue #121).
public struct AgentVideoPart: Codable, Sendable, Hashable {
    public static let maximumFrames = 8
    /// Shared by the video file and its frames within one message.
    public var id: String
    public var name: String
    public var duration: Double?
    /// Where this frame sits in the video, in seconds; nil for the video file itself.
    public var time: Double?

    public init(id: String, name: String, duration: Double? = nil, time: Double? = nil) {
        self.id = id; self.name = name; self.duration = duration; self.time = time
    }

    /// Leaves frames out across the whole video instead of cutting off one end.
    public static func evenly<Item>(_ items: [Item], keeping count: Int) -> [Item] {
        guard count > 0 else { return [] }
        guard items.count > count else { return items }
        return (0 ..< count).map { items[(2 * $0 + 1) * items.count / (2 * count)] }
    }
}

public struct AgentInputAttachment: Codable, Sendable, Equatable {
    public var descriptor: DescriptorSlot
    public var name: String
    public var mimeType: String
    public var video: AgentVideoPart?
    public init(descriptor: DescriptorSlot, name: String, mimeType: String, video: AgentVideoPart? = nil) {
        self.descriptor = descriptor; self.name = name; self.mimeType = mimeType; self.video = video
    }
}

public struct AgentAttachment: Codable, Sendable, Hashable {
    public var path: String
    public var name: String
    public var mimeType: String
    public var video: AgentVideoPart?
    public init(path: String, name: String, mimeType: String, video: AgentVideoPart? = nil) {
        self.path = path; self.name = name; self.mimeType = mimeType; self.video = video
    }
}

public struct AgentPromptRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentPrompt
    public var sessionID: String
    public var text: String
    public var messageID: UUID?
    public var provider: AgentProvider?
    public var model: String?
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?
    public var modelLimits: AgentModelLimits?
    public var attachments: [AgentInputAttachment]?
    public var approvalMode: ApprovalMode?
    public var asksBeforeScreen: Bool?
    public var fromSessionID: String?

    public init(
        sessionID: String, text: String, messageID: UUID? = nil, attachments: [AgentInputAttachment]? = nil,
        provider: AgentProvider? = nil, model: String? = nil, reasoningEffort: AgentReasoningEffort? = nil,
        serviceTier: AgentServiceTier? = nil, modelLimits: AgentModelLimits? = nil, approvalMode: ApprovalMode? = nil,
        asksBeforeScreen: Bool? = nil, fromSessionID: String? = nil,
    ) {
        self.sessionID = sessionID; self.text = text; self.messageID = messageID; self.provider = provider
        self.model = model; self.reasoningEffort = reasoningEffort; self.serviceTier = serviceTier
        self.modelLimits = modelLimits; self.attachments = attachments; self.approvalMode = approvalMode
        self.asksBeforeScreen = asksBeforeScreen; self.fromSessionID = fromSessionID
    }

    /// Attachments one message carries, counting a video and its frames once.
    public static let maximumAttachments = 8

    /// How many attachments the user sees, given the `video` of every file sent.
    public static func attachmentCount(_ videos: [AgentVideoPart?]) -> Int {
        videos.count(where: { $0 == nil }) + Set(videos.compactMap { $0?.id }).count
    }

    public var isWithinAttachmentLimits: Bool {
        let videos = (attachments ?? []).map(\.video)
        guard videos.count <= WorkerChannel.maximumDescriptors, Self.attachmentCount(videos) <= Self.maximumAttachments else { return false }
        return Dictionary(grouping: videos.compactMap(\.self), by: \.id).values.allSatisfy { parts in
            let files = parts.count(where: { $0.time == nil })
            return files <= 1 && parts.count - files <= AgentVideoPart.maximumFrames
        }
    }
}

public struct AgentSteerRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentSteer
    public var sessionID: String
    public var text: String
    public init(sessionID: String, text: String) {
        self.sessionID = sessionID; self.text = text
    }
}

public struct AgentAbortRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentAbort
    public var sessionID: String
    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

public struct AgentCompactRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentCompact
    public var sessionID: String
    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

public struct AgentCompactionResult: Codable, Sendable, Hashable {
    public enum Outcome: String, Codable, Sendable, Hashable { case compacted, tooShort, cancelled, failed }

    public var outcome: Outcome
    public var messagesCompacted: Int?
    public var message: String?
    public var summary: String?

    public init(outcome: Outcome, messagesCompacted: Int? = nil, message: String? = nil, summary: String? = nil) {
        self.outcome = outcome; self.messagesCompacted = messagesCompacted; self.message = message; self.summary = summary
    }
}

public struct AgentApproveRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentApprove
    public var sessionID: String
    public var approvalID: String
    public var decision: ApprovalDecision
    public var scope: ApprovalScope?
    public var ownerVerified: Bool?

    public init(sessionID: String, approvalID: String, decision: ApprovalDecision, scope: ApprovalScope? = nil, ownerVerified: Bool? = nil) {
        self.sessionID = sessionID; self.approvalID = approvalID; self.decision = decision; self.scope = scope; self.ownerVerified = ownerVerified
    }
}

public struct AgentUpdatePolicyRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentUpdatePolicy
    public var sessionID: String
    public var approvalMode: ApprovalMode?
    public var asksBeforeScreen: Bool?

    public init(sessionID: String, approvalMode: ApprovalMode? = nil, asksBeforeScreen: Bool? = nil) {
        self.sessionID = sessionID; self.approvalMode = approvalMode; self.asksBeforeScreen = asksBeforeScreen
    }
}

public enum AgentAttachTag: TaskOperationTag { public static let operation = AppOperation.agentAttach }
public typealias AgentAttachRequest = TaskAttach<AgentAttachTag>

public struct AgentListRequest: OperationRequest {
    public typealias Response = AgentListResponse
    public static let operation = AppOperation.agentList
    public var projectID: String?
    public var projectName: String?
    public init(projectID: String? = nil, projectName: String? = nil) {
        self.projectID = projectID; self.projectName = projectName
    }
}

public struct AgentListResponse: Codable, Sendable, Equatable {
    public var sessions: [AgentSessionSummary]
    public var unreachedProjects: Int?
    public init(sessions: [AgentSessionSummary] = [], unreachedProjects: Int? = nil) {
        self.sessions = sessions; self.unreachedProjects = unreachedProjects
    }
}

public struct AgentCloseRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentClose
    public var sessionID: String
    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

public enum AgentSkillSource: String, Codable, Sendable { case builtIn, user }

public struct AgentSkill: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var source: AgentSkillSource
    public var body: String
    public var files: [String]
    public var location: String?
    public var isEnabled: Bool?

    public var isEnabledForChats: Bool {
        isEnabled != false
    }

    public init(
        name: String, description: String, source: AgentSkillSource, body: String,
        files: [String] = [], location: String? = nil, isEnabled: Bool? = nil,
    ) {
        self.name = name; self.description = description; self.source = source; self.body = body
        self.files = files; self.location = location; self.isEnabled = isEnabled
    }
}

public struct AgentSkillProblem: Codable, Sendable, Equatable {
    public var location: String?
    public var message: String
    public init(location: String?, message: String) {
        self.location = location; self.message = message
    }
}

public struct AgentSkillListRequest: OperationRequest {
    public typealias Response = AgentSkillListResponse
    public static let operation = AppOperation.agentSkillList
    public var includeBodies: Bool?
    public var name: String?
    public init(includeBodies: Bool? = nil, name: String? = nil) {
        self.includeBodies = includeBodies; self.name = name
    }
}

public struct AgentSkillListResponse: Codable, Sendable, Equatable {
    public var skills: [AgentSkill]
    public var problems: [AgentSkillProblem]
    public init(skills: [AgentSkill] = [], problems: [AgentSkillProblem] = []) {
        self.skills = skills; self.problems = problems
    }
}

public extension ApelinError.Reason {
    static let offline = Self(rawValue: "offline")
    static let network = Self(rawValue: "network")
    static let timeout = Self(rawValue: "timeout")
    static let authentication = Self(rawValue: "authentication")
    static let quota = Self(rawValue: "quota")
    static let rateLimit = Self(rawValue: "rateLimit")
    static let server = Self(rawValue: "server")
    static let contextOverflow = Self(rawValue: "contextOverflow")
    static let unstopped = Self(rawValue: "unstopped")
}

public enum AgentNoticeRules {
    public static let eventKind = "notice"
    public static let maximumTitleLength = 40
    public static let maximumBodyLength = 180
    public static let maximumPerTurn = 3
    public static let minimumInterval: TimeInterval = 30

    private static let bidirectionalControls: Set<UInt32> = [
        0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
    ]

    public static func plain(_ text: String?) -> String? {
        guard let text else { return nil }
        var line = String.UnicodeScalarView()
        var space = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                space = !line.isEmpty; continue
            }
            if scalar.properties.generalCategory == .control || bidirectionalControls.contains(scalar.value) {
                continue
            }
            if space {
                line.append(" "); space = false
            }
            line.append(scalar)
        }
        return line.isEmpty ? nil : String(line)
    }

    public static func bounded(_ text: String?, limit: Int) -> String? {
        guard let line = plain(text) else { return nil }
        guard line.count > limit else { return line }
        var cut = String(line.prefix(limit - 1))
        if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) < 30 {
            cut = String(cut[..<space])
        }
        let trailing = CharacterSet.whitespaces.union(.punctuationCharacters)
        while let last = cut.unicodeScalars.last, trailing.contains(last) {
            cut.unicodeScalars.removeLast()
        }
        return cut + "…"
    }
}

public enum ScreenConsent {
    public static let detailKey = "screenControl"
    public static let programs = ["icli", "uiopen", "uishoot"]

    public static func asks(_ setting: Bool?) -> Bool {
        setting != false
    }

    public static func usesScreen(_ spec: RunCodeSpec) -> Bool {
        switch spec {
        case let .argv(argv): program(inArgv: argv) != nil
        case let .script(interpreter, source): program(inArgv: [interpreter, source]) != nil
        }
    }

    public static func program(inArgv argv: [String]) -> String? {
        argv.lazy.compactMap { program(in: $0) }.first
    }

    public static func program(in text: String) -> String? {
        let bytes = Array(text.lowercased().utf8)
        return programs.first { contains(Array($0.utf8), asWordIn: bytes) }
    }

    private static func contains(_ word: [UInt8], asWordIn bytes: [UInt8]) -> Bool {
        guard bytes.count >= word.count else { return false }
        for start in 0 ... bytes.count - word.count where bytes[start ..< start + word.count].elementsEqual(word) {
            let end = start + word.count
            if start == 0 || !isNameByte(bytes[start - 1]), end == bytes.count || !isNameByte(bytes[end]) {
                return true
            }
        }
        return false
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (0x61 ... 0x7A).contains(byte) || (0x30 ... 0x39).contains(byte) || byte == 0x5F
    }
}

public enum TokenEstimate {
    public static func tokens(in text: some StringProtocol) -> Double {
        var ascii = 0, other = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                ascii += 1
            } else {
                other += 1
            }
        }
        return Double(ascii) / 4 + Double(other)
    }
}

public enum ErrorDescription {
    public static func localized(_ text: String) -> String {
        let domainPrefix = "Error Domain="
        guard text.hasPrefix(domainPrefix),
              let code = text.range(of: " Code="),
              let open = text.range(of: " \"", range: code.upperBound ..< text.endIndex),
              let number = Int(text[code.upperBound ..< open.lowerBound])
        else { return text }
        let rest = text[open.upperBound...]
        guard let close = rest.range(of: "\" UserInfo={")?.lowerBound ?? (rest.hasSuffix("\"") ? rest.index(before: rest.endIndex) : nil) else { return text }
        let sentence = rest[..<close]
        guard sentence.isEmpty || sentence == "(null)" else { return String(sentence) }
        let domain = String(text[text.index(text.startIndex, offsetBy: domainPrefix.count) ..< code.lowerBound])
        return NSError(domain: domain, code: number).localizedDescription
    }
}

public extension ApelinService {
    func agentOpen(_ request: AgentOpenRequest = AgentOpenRequest()) async throws -> AgentOpenResponse {
        try await send(request)
    }

    func agentAbort(sessionID: String) async throws {
        _ = try await send(AgentAbortRequest(sessionID: sessionID))
    }

    func agentCompact(sessionID: String) async throws {
        _ = try await send(AgentCompactRequest(sessionID: sessionID))
    }

    func agentApprove(sessionID: String, approvalID: String, decision: ApprovalDecision, scope: ApprovalScope? = nil, ownerVerified: Bool? = nil) async throws {
        _ = try await send(AgentApproveRequest(sessionID: sessionID, approvalID: approvalID, decision: decision, scope: scope, ownerVerified: ownerVerified))
    }

    func agentUpdatePolicy(sessionID: String, approvalMode: ApprovalMode? = nil, asksBeforeScreen: Bool? = nil) async throws {
        _ = try await send(AgentUpdatePolicyRequest(sessionID: sessionID, approvalMode: approvalMode, asksBeforeScreen: asksBeforeScreen))
    }

    func agentAttach(_ request: AgentAttachRequest) async throws -> TaskEventBatch {
        try await send(request)
    }

    func agentList(projectID: String? = nil, projectName: String? = nil) async throws -> AgentListResponse {
        try await send(AgentListRequest(projectID: projectID, projectName: projectName))
    }

    func agentClose(sessionID: String) async throws {
        _ = try await send(AgentCloseRequest(sessionID: sessionID))
    }

    func agentSkillList(includeBodies: Bool? = nil, name: String? = nil) async throws -> AgentSkillListResponse {
        try await send(AgentSkillListRequest(includeBodies: includeBodies, name: name))
    }
}
