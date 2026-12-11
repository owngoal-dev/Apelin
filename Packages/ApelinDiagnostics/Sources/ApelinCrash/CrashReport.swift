// Ported from Xrash (XrashKit/Sources/XrashReport/*, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

public enum ReportDecodingError: Error, Equatable, Sendable {
    case unreadable
}

public struct ReportSummary: Hashable, Sendable {
    public var processName: String
    public var date: Date
}

public struct CrashReport: Hashable, Sendable {
    public var processName = ""
    public var processPath = ""
    public var exceptionType: String?
    public var faultingThreadIndex: Int?
    public var threads: [ReportThread] = []
    public var lastExceptionBacktrace: [Frame] = []
    public var images: [BinaryImage] = []

    public var faultingThread: ReportThread? {
        faultingThreadIndex.flatMap { threads.indices.contains($0) ? threads[$0] : nil }
    }
}

public struct ReportThread: Hashable, Sendable {
    public var index: Int
    public var isTriggered = false
    public var frames: [Frame] = []
}

public enum SymbolSource: String, Sendable {
    case dsym, report
}

public struct Frame: Hashable, Sendable {
    public var imageIndex: Int?
    public var imageOffset: UInt64
    public var address: UInt64
    public var symbol: String?
    public var symbolLocation: UInt64?
    public var sourceFile: String?
    public var sourceLine: Int?
    public var symbolSource: SymbolSource?
}

public struct BinaryImage: Hashable, Sendable {
    public var name: String
    public var path: String
    public var uuid: String
    public var base: UInt64
    public var size: UInt64
    public var source: String?
}

public extension [BinaryImage] {
    func image(for frame: Frame) -> BinaryImage? {
        frame.imageIndex.flatMap { indices.contains($0) ? self[$0] : nil }
    }

    func index(containing address: UInt64) -> Int? {
        firstIndex { address >= $0.base && $0.size > 0 && address - $0.base < $0.size }
    }
}

public enum ReportDecoder {
    public static func summary(path: String, modified: Date) -> ReportSummary {
        let fileName = path.split(separator: "/").last.map(String.init) ?? path
        let parsed = ReportFileName(fileName)
        return ReportSummary(processName: parsed.processName, date: parsed.date ?? modified)
    }

    /// Returns `nil` for readable non-crash reports (jetsam, panic, analytics, plain text).
    public static func decode(_ data: Data, fileName: String) throws -> CrashReport? {
        guard let text = ReportText.decode(data), text.contains(where: { !$0.isWhitespace }) else {
            throw ReportDecodingError.unreadable
        }
        if let ips = IPSCrashDecoder.decode(text: text) {
            return ips
        }
        let name = ReportFileName(fileName)
        if let basebin = BasebinCrashDecoder.decode(text: text, fileName: name) {
            return basebin
        }
        return LegacyCrashDecoder.decode(text: text)
    }
}

struct ReportFileName {
    var processName: String
    var date: Date?

    private static let strippable: Set<String> = ["synced", "ca", "ips", "crash", "log", "txt", "beta"]
    private static let resourceMarkers = ["cpu_resource", "wakeups_resource", "diskwrites_resource"]
    private static let stamp = NSRegularExpression(literal: "^(.*?)[-_](\\d{4}-\\d{2}-\\d{2}-\\d{6})")
    private static let basebinTail = NSRegularExpression(literal: "^(.+)-\\d{9,10}\\.?\\d{1,6}-(\\d+)$")

    private static let fileNameStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()

    init(_ fileName: String) {
        var stem = fileName
        while let dot = stem.lastIndex(of: "."), dot != stem.startIndex {
            let ext = String(stem[stem.index(after: dot)...]).lowercased()
            let isCounter = !ext.isEmpty && ext.allSatisfy(\.isNumber)
            guard Self.strippable.contains(ext) || isCounter else { break }
            stem = String(stem[..<dot])
        }
        if let groups = Self.stamp.groups(in: stem), groups.count == 3 {
            processName = groups[1]
            date = Self.fileNameStamp.date(from: groups[2])
        } else {
            processName = stem
            date = nil
        }
        for marker in Self.resourceMarkers where processName.hasSuffix(".\(marker)") {
            processName = String(processName.dropLast(marker.count + 1))
        }
        if let groups = Self.basebinTail.groups(in: processName) {
            processName = groups[1]
        }
    }
}

enum ReportText {
    private static let inspectionLimit = 64 * 1024

    static func decode(_ data: Data) -> String? {
        let head = data.prefix(inspectionLimit)
        var control = 0
        for byte in head {
            if byte == 0 {
                return nil
            }
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) {
                control += 1
            }
        }
        guard control * 50 <= head.count else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }
}

extension NSRegularExpression {
    convenience init(literal pattern: String) {
        try! self.init(pattern: pattern, options: []) // swiftlint:disable:this force_try
    }

    func groups(in text: String) -> [String]? {
        let whole = NSRange(text.startIndex..., in: text)
        guard let match = firstMatch(in: text, options: [], range: whole) else { return nil }
        return (0 ..< match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}

extension UInt64 {
    init?(hex text: some StringProtocol) {
        let digits = text.hasPrefix("0x") || text.hasPrefix("0X") ? text.dropFirst(2) : text[...]
        guard !digits.isEmpty, let value = UInt64(digits, radix: 16) else { return nil }
        self = value
    }
}
