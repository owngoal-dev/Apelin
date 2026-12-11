import Foundation

public struct LogFilter: Codable, Sendable, Equatable {
    public var subsystem: String?
    public var process: String?
    public var since: Date?
    public var level: String?
    public var limit: Int?
    public var messageContains: String?
    public var windowSeconds: Double?

    public init(
        subsystem: String? = nil, process: String? = nil, since: Date? = nil, level: String? = nil,
        limit: Int? = nil, messageContains: String? = nil, windowSeconds: Double? = nil,
    ) {
        self.subsystem = subsystem; self.process = process; self.since = since; self.level = level
        self.limit = limit; self.messageContains = messageContains; self.windowSeconds = windowSeconds
    }
}

public struct LogStreamRequest: TaskAttachRequest {
    public static let operation = AppOperation.logStream
    public var filter: LogFilter?
    public var stream: TaskID?
    public var afterSeq: EventSeq
    public var waitMilliseconds: Int
    public var taskID: TaskID {
        stream ?? TaskID("")
    }

    public init(taskID: TaskID, afterSeq: EventSeq = .start, waitMilliseconds: Int = Self.defaultWaitMilliseconds) {
        filter = nil; stream = taskID; self.afterSeq = afterSeq; self.waitMilliseconds = waitMilliseconds
    }

    public init(filter: LogFilter, waitMilliseconds: Int = Self.defaultWaitMilliseconds) {
        self.filter = filter; stream = nil; afterSeq = .start; self.waitMilliseconds = waitMilliseconds
    }
}

public struct CrashReportSummary: Codable, Sendable, Equatable {
    public var id: String
    public var process: String
    public var bundleID: String?
    public var date: Date
    public var exceptionType: String?

    public init(id: String, process: String, bundleID: String? = nil, date: Date, exceptionType: String? = nil) {
        self.id = id; self.process = process; self.bundleID = bundleID; self.date = date; self.exceptionType = exceptionType
    }
}

public struct CrashListRequest: OperationRequest {
    public typealias Response = CrashListResponse
    public static let operation = AppOperation.crashList
    public var process: String?
    public var since: Date?
    public init(process: String? = nil, since: Date? = nil) {
        self.process = process; self.since = since
    }
}

public struct CrashListResponse: Codable, Sendable, Equatable {
    public var reports: [CrashReportSummary]
    public init(reports: [CrashReportSummary] = []) {
        self.reports = reports
    }
}

public struct CrashOpenRequest: OperationRequest {
    public typealias Response = CrashOpenResponse
    public static let operation = AppOperation.crashOpen
    public var id: String
    public init(id: String) {
        self.id = id
    }
}

public struct CrashOpenResponse: Codable, Sendable, Equatable {
    public var descriptor: DescriptorSlot
    public var size: Int64
    public init(descriptor: DescriptorSlot, size: Int64) {
        self.descriptor = descriptor; self.size = size
    }
}

public struct SymbolicatedFrame: Codable, Sendable, Equatable {
    public var index: Int
    public var image: String
    public var address: String
    public var symbol: String?
    public var file: String?
    public var line: Int?

    public init(index: Int, image: String, address: String, symbol: String? = nil, file: String? = nil, line: Int? = nil) {
        self.index = index; self.image = image; self.address = address; self.symbol = symbol; self.file = file; self.line = line
    }
}

public struct CrashSymbolicateRequest: OperationRequest {
    public typealias Response = CrashSymbolicateResponse
    public static let operation = AppOperation.crashSymbolicate
    public var id: String
    public var projectID: String?
    public init(id: String, projectID: String? = nil) {
        self.id = id; self.projectID = projectID
    }
}

public struct CrashSymbolicateResponse: Codable, Sendable, Equatable {
    public var id: String
    public var process: String
    public var exceptionType: String?
    public var matchedImageUUIDs: [String]
    public var crashedThread: [SymbolicatedFrame]
    public var suspects: [String]

    public init(
        id: String, process: String, exceptionType: String? = nil,
        matchedImageUUIDs: [String] = [], crashedThread: [SymbolicatedFrame] = [], suspects: [String] = [],
    ) {
        self.id = id; self.process = process; self.exceptionType = exceptionType
        self.matchedImageUUIDs = matchedImageUUIDs; self.crashedThread = crashedThread; self.suspects = suspects
    }
}

public extension ApelinService {
    func logStream(_ request: LogStreamRequest) async throws -> TaskEventBatch {
        try await send(request)
    }

    func crashList(process: String? = nil, since: Date? = nil) async throws -> CrashListResponse {
        try await send(CrashListRequest(process: process, since: since))
    }

    func crashOpen(id: String) async throws -> (CrashOpenResponse, OwnedDescriptor?) {
        try await sendOpeningDescriptor(CrashOpenRequest(id: id), slot: \.descriptor)
    }

    func crashSymbolicate(id: String, projectID: String? = nil) async throws -> CrashSymbolicateResponse {
        try await send(CrashSymbolicateRequest(id: id, projectID: projectID))
    }
}
