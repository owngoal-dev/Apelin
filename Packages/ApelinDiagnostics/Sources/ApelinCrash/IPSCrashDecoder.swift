// Ported from Xrash (XrashKit/Sources/XrashReport/{IPSDecoder,CrashBodyDecoder,JSONAccess}.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

enum IPSCrashDecoder {
    private static let crashBugTypes: Set<String> = ["309", "109", "385", "327"]
    private static let stackshotBugTypes: Set<String> = ["228", "288", "229", "202", "206", "142", "145"]

    /// Returns `nil` if `text` is not an `.ips` file; `.some(nil)` if it is a non-crash `.ips`.
    static func decode(text: String) -> CrashReport?? {
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first,
              let header = json(Data(first.utf8)),
              let rawBugType = header.string("bug_type") ?? header.uint64("bug_type").map(String.init)
        else { return nil }

        let bugType = rawBugType.trimmingCharacters(in: .whitespaces)
        guard parts.count > 1, let body = json(Data(parts[1].utf8)) else { return .some(nil) }
        if crashBugTypes.contains(bugType) {
            return .some(decodeBody(body))
        }
        if stackshotBugTypes.contains(bugType), body["threads"] != nil || body["usedImages"] != nil {
            return .some(decodeBody(body))
        }
        return .some(nil)
    }

    static func decodeBody(_ body: [String: Any]) -> CrashReport {
        var crash = CrashReport()
        crash.processName = body.string("procName") ?? ""
        crash.processPath = body.string("procPath") ?? ""
        crash.exceptionType = body.object("exception").map { $0.string("type") ?? "" }
        crash.images = body.objects("usedImages").map { entry in
            let path = entry.string("path") ?? ""
            return BinaryImage(
                name: entry.string("name") ?? path.split(separator: "/").last.map(String.init) ?? "",
                path: path,
                uuid: entry.string("uuid")?.uppercased() ?? "",
                base: entry.uint64("base") ?? 0,
                size: entry.uint64("size") ?? 0,
                source: entry.string("source"),
            )
        }
        crash.threads = body.objects("threads").enumerated().map { index, entry in
            ReportThread(
                index: index,
                isTriggered: entry.bool("triggered"),
                frames: frames(entry.objects("frames"), images: crash.images),
            )
        }
        crash.lastExceptionBacktrace = frames(body.objects("lastExceptionBacktrace"), images: crash.images)
        if let index = body.int("faultingThread"), crash.threads.indices.contains(index) {
            crash.faultingThreadIndex = index
        } else {
            crash.faultingThreadIndex = crash.threads.firstIndex { $0.isTriggered }
        }
        return crash
    }

    private static func frames(_ entries: [[String: Any]], images: [BinaryImage]) -> [Frame] {
        entries.map { entry in
            let offset = entry.uint64("imageOffset") ?? 0
            let index = entry.int("imageIndex").flatMap { images.indices.contains($0) ? $0 : nil }
            let base = index.map { images[$0].base } ?? 0
            let symbol = entry.string("symbol")
            return Frame(
                imageIndex: index,
                imageOffset: offset,
                address: base &+ offset,
                symbol: symbol,
                symbolLocation: symbol != nil ? entry.uint64("symbolLocation") : nil,
                sourceFile: entry.string("sourceFile"),
                sourceLine: entry.int("sourceLine"),
                symbolSource: symbol != nil ? .report : nil,
            )
        }
    }

    private static func json(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

extension [String: Any] {
    func string(_ key: String) -> String? {
        guard let text = self[key] as? String, !text.isEmpty else { return nil }
        return text
    }

    func object(_ key: String) -> [String: Any]? {
        self[key] as? [String: Any]
    }

    func objects(_ key: String) -> [[String: Any]] {
        (self[key] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    func bool(_ key: String) -> Bool {
        (self[key] as? NSNumber)?.boolValue ?? false
    }

    func uint64(_ key: String) -> UInt64? {
        guard let number = self[key] as? NSNumber else { return nil }
        switch String(cString: number.objCType) {
        case "f", "d":
            let double = number.doubleValue
            guard double.isFinite, double >= 0, double < 18_446_744_073_709_551_616 else { return nil }
            return UInt64(double)
        case "c", "s", "i", "l", "q":
            // Reject negative signed values rather than wrapping them near UInt64.max.
            guard let wide = Int64(exactly: number), wide >= 0 else { return nil }
            return UInt64(wide)
        default:
            return number.uint64Value
        }
    }

    func int(_ key: String) -> Int? {
        guard let number = self[key] as? NSNumber else { return nil }
        let wide = number.int64Value
        guard wide >= Int64(Int.min), wide <= Int64(Int.max) else { return nil }
        return Int(wide)
    }
}
