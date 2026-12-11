import Foundation

public enum DiagnosticsError: Error, Equatable, Sendable, LocalizedError {
    case invalidParameter(String)
    case unavailable(String)
    case locked(screenOff: Bool)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidParameter(message), let .unavailable(message), let .failed(message): message
        case .locked(screenOff: true):
            "The screen is off. Press the wake button to turn it on, then try again; a device with a passcode then shows its lock screen until the user unlocks it."
        case .locked(screenOff: false):
            "The device is locked. Press the wake button, which takes a device without a passcode past its lock screen, then try again; a device with a passcode stays locked until the user unlocks it."
        }
    }
}

public enum LogLevel: String, Sendable, CaseIterable, Comparable {
    case debug, info, `default`, error, fault

    private var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .default: 2
        case .error: 3
        case .fault: 4
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    public init(logType: UInt8) {
        switch logType {
        case 0x01: self = .info
        case 0x02: self = .debug
        case 0x10: self = .error
        case 0x11: self = .fault
        default: self = .default
        }
    }

    public init(icliName: String) {
        switch icliName {
        case "debug": self = .debug
        case "info": self = .info
        case "error": self = .error
        case "fault": self = .fault
        default: self = .default
        }
    }
}

public struct LogEntry: Hashable, Sendable {
    public var date: Date?
    public var process: String
    public var pid: Int32
    public var subsystem: String
    public var category: String
    public var level: LogLevel
    public var message: String

    public init(date: Date?, process: String, pid: Int32, subsystem: String, category: String, level: LogLevel, message: String) {
        self.date = date
        self.process = process
        self.pid = pid
        self.subsystem = subsystem
        self.category = category
        self.level = level
        self.message = message
    }
}

public struct LogFilter: Hashable, Sendable {
    public var subsystem: String?
    public var process: String?
    public var messageContains: String?
    public var minimumLevel: LogLevel
    public var duration: TimeInterval
    public var since: Date?
    public var maxEntries: Int

    public static let durationRange: ClosedRange<TimeInterval> = 0.1 ... 60
    public static let maxEntriesRange: ClosedRange<Int> = 1 ... 5000
    public static let maxFieldBytes = 256

    public init(
        subsystem: String? = nil,
        process: String? = nil,
        messageContains: String? = nil,
        minimumLevel: LogLevel = .debug,
        duration: TimeInterval = 3,
        since: Date? = nil,
        maxEntries: Int = 500,
    ) {
        self.subsystem = subsystem
        self.process = process
        self.messageContains = messageContains
        self.minimumLevel = minimumLevel
        self.duration = duration
        self.since = since
        self.maxEntries = maxEntries
    }

    public func validate() throws {
        guard duration.isFinite, Self.durationRange.contains(duration) else {
            throw DiagnosticsError.invalidParameter(String(format: "duration must be %g–%g seconds", Self.durationRange.lowerBound, Self.durationRange.upperBound))
        }
        guard Self.maxEntriesRange.contains(maxEntries) else {
            throw DiagnosticsError.invalidParameter("maxEntries must be \(Self.maxEntriesRange.lowerBound)–\(Self.maxEntriesRange.upperBound)")
        }
        try validateMatchFields()
    }

    public func validateMatchFields() throws {
        for (name, value) in [("subsystem", subsystem), ("process", process), ("messageContains", messageContains)] {
            guard let value else { continue }
            guard !value.isEmpty, value.utf8.count <= Self.maxFieldBytes, !value.contains("\0") else {
                throw DiagnosticsError.invalidParameter("\(name) must be 1–\(Self.maxFieldBytes) bytes with no NUL")
            }
        }
    }

    public func matches(_ entry: LogEntry) -> Bool {
        if let subsystem, entry.subsystem != subsystem, !entry.subsystem.hasPrefix(subsystem + ".") {
            return false
        }
        if let process, entry.process.caseInsensitiveCompare(process) != .orderedSame {
            return false
        }
        if let messageContains, !entry.message.contains(messageContains) {
            return false
        }
        if entry.level < minimumLevel {
            return false
        }
        if let since, let date = entry.date, date < since {
            return false
        }
        return true
    }
}
