public struct PtyOpenRequest: OperationRequest {
    public typealias Response = PtyOpenResponse
    public static let operation = AppOperation.ptyOpen
    public var columns: Int
    public var rows: Int
    public var projectID: String?
    public var initialInput: String?

    public init(columns: Int = 80, rows: Int = 24, projectID: String? = nil, initialInput: String? = nil) {
        self.columns = columns; self.rows = rows; self.projectID = projectID; self.initialInput = initialInput
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        columns = try c.decodeIfPresent(Int.self, forKey: .columns) ?? 80
        rows = try c.decodeIfPresent(Int.self, forKey: .rows) ?? 24
        projectID = try c.decodeIfPresent(String.self, forKey: .projectID)
        initialInput = try c.decodeIfPresent(String.self, forKey: .initialInput)
    }
}

public struct PtyOpenResponse: Codable, Sendable, Equatable {
    public var sessionID: String
    public var task: TaskHandle
    public init(sessionID: String, task: TaskHandle) {
        self.sessionID = sessionID; self.task = task
    }
}

public struct PtyAttachRequest: TaskAttachRequest {
    public static let operation = AppOperation.ptyAttach
    public var taskID: TaskID
    public var afterSeq: EventSeq
    public var waitMilliseconds: Int
    public var wantsDescriptor: Bool

    public init(taskID: TaskID, afterSeq: EventSeq = .start, waitMilliseconds: Int = Self.defaultWaitMilliseconds) {
        self.init(taskID: taskID, afterSeq: afterSeq, waitMilliseconds: waitMilliseconds, wantsDescriptor: false)
    }

    public init(taskID: TaskID, afterSeq: EventSeq, waitMilliseconds: Int, wantsDescriptor: Bool) {
        self.taskID = taskID; self.afterSeq = afterSeq; self.waitMilliseconds = waitMilliseconds; self.wantsDescriptor = wantsDescriptor
    }
}

public struct PtyResizeRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.ptyResize
    public var sessionID: String
    public var columns: Int
    public var rows: Int

    public init(sessionID: String, columns: Int, rows: Int) {
        self.sessionID = sessionID; self.columns = columns; self.rows = rows
    }
}

public struct PtyCloseRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.ptyClose
    public var sessionID: String
    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}
