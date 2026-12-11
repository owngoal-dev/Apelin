public enum RunCodeSpec: Codable, Sendable, Equatable {
    case argv([String])
    case script(interpreter: String, source: String)
}

public enum RunCodeApproval: Codable, Sendable, Equatable {
    case relaxed
    case preset(String)
    case user(approvalID: String)
    case session

    public static let presetRefusal = ApelinError(.denied, "the host does not recognise this command as a preset; ask the user", reason: .notAPreset)
    public static let rootCommandDetail = "rootCommand"
}

public struct AgentRunCodeRequest: OperationRequest {
    public typealias Response = AgentRunCodeResponse
    public static let operation = AppOperation.agentRunCode
    public var sessionID: String
    public var spec: RunCodeSpec
    public var workingDirectory: String
    public var timeoutSeconds: Int
    public var approval: RunCodeApproval
    public var asRoot: Bool?

    public init(sessionID: String, spec: RunCodeSpec, workingDirectory: String = ".", timeoutSeconds: Int = 120, approval: RunCodeApproval, asRoot: Bool? = nil) {
        self.sessionID = sessionID; self.spec = spec; self.workingDirectory = workingDirectory
        self.timeoutSeconds = timeoutSeconds; self.approval = approval; self.asRoot = asRoot
    }
}

public struct AgentRunCodeResponse: Codable, Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var truncated: Bool
    public var timedOut: Bool
    public var durationMilliseconds: Int

    public init(exitCode: Int32, stdout: String, stderr: String, truncated: Bool = false, timedOut: Bool = false, durationMilliseconds: Int = 0) {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
        self.truncated = truncated; self.timedOut = timedOut; self.durationMilliseconds = durationMilliseconds
    }
}

public extension ApelinService {
    func agentRunCode(_ request: AgentRunCodeRequest) async throws -> AgentRunCodeResponse {
        try await send(request)
    }
}
