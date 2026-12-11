import Foundation

public enum ToolProtocol {
    public static let version = 1
    public static let supportedVersions = [1]
    public static let attachmentDescriptor: Int32 = 3
    public static let attachmentEnvironmentKey = "APELIN_TOOL_ATTACHMENT_FD"
    public static let protocolEnvironmentKey = "APELIN_TOOL_PROTOCOL"
    public static let maxRequestIDBytes = 128
}

/// Protocol bounds shared by both sides; the host's `hello` values win (the extension may lower concurrency).
public struct ToolProtocolLimits: Hashable, Sendable {
    public var maxFrameBytes, maxConcurrentCalls, maxAttachmentBytes, maxAttachmentsPerFrame, maxPendingAttachments, maxLogLineBytes, logTailLines: Int
    public var helloTimeout, defaultCallTimeout, maxCallTimeout, cancelGrace, attachmentWait: TimeInterval

    public init(
        maxFrameBytes: Int = 1 << 20, maxConcurrentCalls: Int = 4, helloTimeout: TimeInterval = 5,
        defaultCallTimeout: TimeInterval = 30, maxCallTimeout: TimeInterval = 300, cancelGrace: TimeInterval = 2,
        maxAttachmentBytes: Int = 32 << 20, maxAttachmentsPerFrame: Int = 8, maxPendingAttachments: Int = 32,
        attachmentWait: TimeInterval = 2, maxLogLineBytes: Int = 4096, logTailLines: Int = 40,
    ) {
        self.maxFrameBytes = maxFrameBytes
        self.maxConcurrentCalls = maxConcurrentCalls
        self.helloTimeout = helloTimeout
        self.defaultCallTimeout = defaultCallTimeout
        self.maxCallTimeout = maxCallTimeout
        self.cancelGrace = cancelGrace
        self.maxAttachmentBytes = maxAttachmentBytes
        self.maxAttachmentsPerFrame = maxAttachmentsPerFrame
        self.maxPendingAttachments = maxPendingAttachments
        self.attachmentWait = attachmentWait
        self.maxLogLineBytes = maxLogLineBytes
        self.logTailLines = logTailLines
    }
}

public enum ToolFrameType: String, Codable, Sendable { case hello, call, result, error, cancel }

public struct ToolPeer: Codable, Hashable, Sendable {
    public var name, version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

/// A file travelling beside a frame; the descriptor travels over the attachment socket under `id`.
public struct ToolAttachmentReference: Codable, Hashable, Sendable {
    public var id: String
    public var argument, mimeType, name: String?
    public var byteCount: Int?

    public init(id: String, argument: String? = nil, mimeType: String? = nil, name: String? = nil, byteCount: Int? = nil) {
        self.id = id
        self.argument = argument
        self.mimeType = mimeType
        self.name = name
        self.byteCount = byteCount
    }
}

public enum ToolContent: Codable, Hashable, Sendable {
    case text(String), attachment(ToolAttachmentReference)

    private enum CodingKeys: String, CodingKey { case type, text }
    private enum Kind: String, Codable { case text, attachment }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .text: self = try .text(container.decode(String.self, forKey: .text))
        case .attachment: self = try .attachment(ToolAttachmentReference(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(text):
            try container.encode(Kind.text, forKey: .type)
            try container.encode(text, forKey: .text)
        case let .attachment(reference):
            try container.encode(Kind.attachment, forKey: .type)
            try reference.encode(to: encoder)
        }
    }
}

public enum ToolErrorCode: String, Codable, Sendable {
    case protocolVersionMismatch, badFrame, frameTooLarge, notNegotiated, unknownTool, invalidArguments
    case busy, duplicateRequest, toolFailed, resultTooLarge, attachmentRejected, cancelled, timeout
    case extensionCrashed, extensionTerminated, extensionNotRunning, unknown

    public init(from decoder: Decoder) throws {
        self = try ToolErrorCode(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

public typealias ToolErrorPayload = ToolError

public struct ToolError: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    public var code: ToolErrorCode
    public var message: String

    public init(_ code: ToolErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }

    public init(_ message: String, code: ToolErrorCode = .toolFailed) {
        self.code = code
        self.message = message
    }

    public static func invalidArguments(_ message: String) -> ToolError {
        ToolError(message, code: .invalidArguments)
    }

    public var description: String {
        "\(code.rawValue): \(message)"
    }
}

/// One newline-delimited wire frame; unknown keys are ignored for forward compatibility.
public struct ToolFrame: Codable, Hashable, Sendable {
    public var protocolVersion: Int
    public var type: ToolFrameType
    public var requestID, tool: String?
    public var supportedVersions: [Int]?
    public var peer: ToolPeer?
    public var tools: [String]?
    public var maxConcurrentCalls, maxFrameBytes: Int?
    public var args: JSONValue?
    public var attachments: [ToolAttachmentReference]?
    public var content: [ToolContent]?
    public var error: ToolError?

    public init(
        protocolVersion: Int = ToolProtocol.version, type: ToolFrameType, requestID: String?,
        supportedVersions: [Int]? = nil, peer: ToolPeer? = nil, tools: [String]? = nil,
        maxConcurrentCalls: Int? = nil, maxFrameBytes: Int? = nil, tool: String? = nil,
        args: JSONValue? = nil, attachments: [ToolAttachmentReference]? = nil,
        content: [ToolContent]? = nil, error: ToolError? = nil,
    ) {
        self.protocolVersion = protocolVersion
        self.type = type
        self.requestID = requestID
        self.supportedVersions = supportedVersions
        self.peer = peer
        self.tools = tools
        self.maxConcurrentCalls = maxConcurrentCalls
        self.maxFrameBytes = maxFrameBytes
        self.tool = tool
        self.args = args
        self.attachments = attachments
        self.content = content
        self.error = error
    }

    public static func error(_ code: ToolErrorCode, _ message: String, requestID: String?, protocolVersion: Int = ToolProtocol.version) -> ToolFrame {
        ToolFrame(protocolVersion: protocolVersion, type: .error, requestID: requestID, error: ToolError(code, message))
    }

    public static func isValidRequestID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        return !bytes.isEmpty && bytes.count <= ToolProtocol.maxRequestIDBytes && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }
}

public enum ToolFrameCodec {
    public static func encode(_ frame: ToolFrame) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(frame)
        data.append(0x0A)
        return data
    }

    public static func decode(_ line: Data) throws -> ToolFrame {
        try JSONDecoder().decode(ToolFrame.self, from: line)
    }
}
