public enum WorkerRole: String, Codable, CaseIterable, Sendable {
    case environment, build, agent, diagnostics, logReader

    public var executableName: String {
        switch self {
        case .environment: "apelin-environment"
        case .build: "apelin-build"
        case .agent: "apelin-agent"
        case .diagnostics: "apelin-diagnostics"
        case .logReader: "apelin-log-reader"
        }
    }

    public var relativePath: String {
        "/usr/libexec/apelin/" + executableName
    }

    public var runsAsRoot: Bool {
        self == .logReader
    }

    public static let mobileUID: UInt32 = 501
    public static let mobileGID: UInt32 = 501
}

public struct WorkerAssignment: Codable, Sendable, Equatable {
    public var role: WorkerRole
    public var protocolVersion: Int64
    public var installRoot: String
    public var home: String
    public var sessionID: String?

    public init(role: WorkerRole, protocolVersion: Int64 = Wire.protocolVersion, installRoot: String, home: String, sessionID: String? = nil) {
        self.role = role; self.protocolVersion = protocolVersion; self.installRoot = installRoot
        self.home = home; self.sessionID = sessionID
    }
}

public enum WorkerControl {
    public static let assign = "assign"
    public static let ready = "ready"
    public static let cancel = "cancel"
    public static let work = "work"
    public static let shutdown = "shutdown"
}

public struct WorkReport: Codable, Sendable, Equatable {
    public var activeTasks: Int
    public var workers: Int
    public var toolHosts: Int
    public var tasksByKind: [String: Int]

    public init(activeTasks: Int, workers: Int, toolHosts: Int = 0, tasksByKind: [String: Int] = [:]) {
        self.activeTasks = activeTasks; self.workers = workers; self.toolHosts = toolHosts; self.tasksByKind = tasksByKind
    }

    public var isIdle: Bool {
        activeTasks == 0 && workers == 0 && toolHosts == 0
    }
}
