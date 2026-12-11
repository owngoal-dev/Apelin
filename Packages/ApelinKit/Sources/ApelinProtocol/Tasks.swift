import ApelinCore
import Foundation

public struct TaskID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public static func make() -> TaskID {
        TaskID(UUID().uuidString.lowercased())
    }

    public var description: String {
        rawValue
    }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct EventSeq: RawRepresentable, Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public var rawValue: UInt64
    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let start = EventSeq(0)
    public var next: EventSeq {
        EventSeq(rawValue + 1)
    }

    public static func < (lhs: EventSeq, rhs: EventSeq) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        String(rawValue)
    }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UInt64.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum TaskState: String, Codable, Sendable {
    case queued, running, waitingForApproval, succeeded, failed, cancelled, interrupted

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled, .interrupted: true
        case .queued, .running, .waitingForApproval: false
        }
    }
}

public enum TaskKind: String, Codable, Sendable {
    case environment, build, install, agent, terminal, logStream, confirmLoaded, signIn

    public var attachOperation: AppOperation {
        switch self {
        case .environment: .environmentAttach
        case .build, .install: .buildAttach
        case .agent, .signIn: .agentAttach
        case .terminal: .ptyAttach
        case .logStream: .logStream
        case .confirmLoaded: .confirmLoadedAttach
        }
    }
}

public struct TaskEvent: Codable, Sendable, Equatable {
    public var seq: EventSeq
    public var kind: String
    public var time: Date
    public var payload: JSONValue?
    public static let stateKind = "state"

    public init(seq: EventSeq, kind: String, time: Date = Date(), payload: JSONValue? = nil) {
        self.seq = seq; self.kind = kind; self.time = time; self.payload = payload
    }
}

public struct TaskHandle: Codable, Sendable, Equatable {
    public var taskID: TaskID
    public var kind: TaskKind
    public var attachOperation: AppOperation {
        kind.attachOperation
    }

    public init(taskID: TaskID, kind: TaskKind) {
        self.taskID = taskID; self.kind = kind
    }
}

public struct TaskEventBatch: Codable, Sendable, Equatable {
    public var taskID: TaskID
    public var events: [TaskEvent]
    public var state: TaskState
    public var lastSeq: EventSeq
    public var finished: Bool

    public init(taskID: TaskID, events: [TaskEvent], state: TaskState, lastSeq: EventSeq, finished: Bool) {
        self.taskID = taskID; self.events = events; self.state = state; self.lastSeq = lastSeq; self.finished = finished
    }
}

public protocol TaskAttachRequest: OperationRequest where Response == TaskEventBatch {
    var taskID: TaskID { get }
    var afterSeq: EventSeq { get }
    var waitMilliseconds: Int { get }
    init(taskID: TaskID, afterSeq: EventSeq, waitMilliseconds: Int)
}

public extension TaskAttachRequest {
    static var defaultWaitMilliseconds: Int {
        20000
    }
}

public protocol TaskCancelRequest: OperationRequest where Response == Acknowledged {
    var taskID: TaskID { get }
}

public protocol TaskOperationTag: Sendable {
    static var operation: AppOperation { get }
}

public struct TaskAttach<Tag: TaskOperationTag>: TaskAttachRequest, Equatable {
    public static var operation: AppOperation {
        Tag.operation
    }

    public var taskID: TaskID
    public var afterSeq: EventSeq
    public var waitMilliseconds: Int

    public init(taskID: TaskID, afterSeq: EventSeq = .start, waitMilliseconds: Int = Self.defaultWaitMilliseconds) {
        self.taskID = taskID; self.afterSeq = afterSeq; self.waitMilliseconds = waitMilliseconds
    }
}

public struct TaskCancel<Tag: TaskOperationTag>: TaskCancelRequest, Equatable {
    public static var operation: AppOperation {
        Tag.operation
    }

    public var taskID: TaskID
    public init(taskID: TaskID) {
        self.taskID = taskID
    }
}
