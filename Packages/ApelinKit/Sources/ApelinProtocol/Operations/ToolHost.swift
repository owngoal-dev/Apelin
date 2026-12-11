import ApelinCore

public enum ToolRisk: String, Codable, Sendable { case readOnly, writesProject, system }

public struct ToolDescriptor: Codable, Sendable, Equatable {
    public var name: String
    public var summary: String
    public var schema: JSONValue
    public var risk: ToolRisk

    public init(name: String, summary: String, schema: JSONValue, risk: ToolRisk) {
        self.name = name; self.summary = summary; self.schema = schema; self.risk = risk
    }
}

public struct ToolHostOpenRequest: OperationRequest {
    public typealias Response = ToolHostOpenResponse
    public static let operation = AppOperation.toolHostOpen
    public var id: String
    public init(id: String) {
        self.id = id
    }
}

public struct ToolHostOpenResponse: Codable, Sendable, Equatable {
    public var sessionID: String
    public var tools: [ToolDescriptor]
    public init(sessionID: String, tools: [ToolDescriptor] = []) {
        self.sessionID = sessionID; self.tools = tools
    }
}

public struct ToolHostCloseRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.toolHostClose
    public var sessionID: String
    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

public struct ToolHostAttachmentSlot: Codable, Sendable, Equatable {
    public var descriptor: DescriptorSlot
    public var argument: String?
    public var mimeType: String?
    public var name: String?

    public init(descriptor: DescriptorSlot, argument: String? = nil, mimeType: String? = nil, name: String? = nil) {
        self.descriptor = descriptor; self.argument = argument; self.mimeType = mimeType; self.name = name
    }
}

public struct ToolHostAttachment: Codable, Sendable, Equatable {
    public var descriptor: DescriptorSlot
    public var name: String?
    public var mimeType: String?
    public var byteCount: Int
    public var sha256: String

    public init(descriptor: DescriptorSlot, name: String? = nil, mimeType: String? = nil, byteCount: Int, sha256: String) {
        self.descriptor = descriptor; self.name = name; self.mimeType = mimeType; self.byteCount = byteCount; self.sha256 = sha256
    }
}

public struct ToolHostCallRequest: OperationRequest {
    public typealias Response = ToolHostCallResponse
    public static let operation = AppOperation.toolHostCall
    public static let maximumAttachments = 8
    public static let maximumAttachmentBytes = 32 << 20

    public var sessionID: String
    public var tool: String
    public var arguments: JSONValue
    public var timeoutSeconds: Double?
    public var attachments: [ToolHostAttachmentSlot]

    public init(sessionID: String, tool: String, arguments: JSONValue = .object([:]), timeoutSeconds: Double? = nil, attachments: [ToolHostAttachmentSlot] = []) {
        self.sessionID = sessionID; self.tool = tool; self.arguments = arguments
        self.timeoutSeconds = timeoutSeconds; self.attachments = attachments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        tool = try c.decode(String.self, forKey: .tool)
        arguments = try c.decodeIfPresent(JSONValue.self, forKey: .arguments) ?? .object([:])
        timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds)
        attachments = try c.decodeIfPresent([ToolHostAttachmentSlot].self, forKey: .attachments) ?? []
    }
}

public struct ToolHostCallResponse: Codable, Sendable, Equatable {
    public var text: String
    public var attachments: [ToolHostAttachment]
    public var error: JSONValue?

    public init(text: String, attachments: [ToolHostAttachment] = [], error: JSONValue? = nil) {
        self.text = text; self.attachments = attachments; self.error = error
    }
}

public struct ToolHostOutgoingFile: Sendable {
    public var descriptor: OwnedDescriptor
    public var argument: String?
    public var mimeType: String?
    public var name: String?

    public init(descriptor: OwnedDescriptor, argument: String? = nil, mimeType: String? = nil, name: String? = nil) {
        self.descriptor = descriptor; self.argument = argument; self.mimeType = mimeType; self.name = name
    }
}

public struct ToolHostReceivedFile: Sendable {
    public var attachment: ToolHostAttachment
    public var descriptor: OwnedDescriptor
}

public extension ApelinService {
    func toolHostCall(_ request: ToolHostCallRequest) async throws -> ToolHostCallResponse {
        try await send(request)
    }

    func toolHostCall(_ request: ToolHostCallRequest, files: [ToolHostOutgoingFile]) async throws -> (ToolHostCallResponse, [ToolHostReceivedFile]) {
        var request = request
        request.attachments = files.indices.map {
            ToolHostAttachmentSlot(descriptor: DescriptorSlot(index: $0), argument: files[$0].argument, mimeType: files[$0].mimeType, name: files[$0].name)
        }
        let (response, descriptors) = try await sendReturningDescriptors(request, descriptors: files.map(\.descriptor))
        let received = try response.attachments.map { attachment -> ToolHostReceivedFile in
            guard descriptors.indices.contains(attachment.descriptor.index) else {
                throw ApelinError(.internal, "toolHostCall answered an attachment with no descriptor")
            }
            return ToolHostReceivedFile(attachment: attachment, descriptor: descriptors[attachment.descriptor.index])
        }
        return (response, received)
    }

    func toolHostOpen(id: String) async throws -> ToolHostOpenResponse {
        try await send(ToolHostOpenRequest(id: id))
    }

    func toolHostClose(sessionID: String) async throws {
        _ = try await send(ToolHostCloseRequest(sessionID: sessionID))
    }
}
