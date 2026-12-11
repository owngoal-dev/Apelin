// Ported from Xrash (XrashKit/Sources/XrashReport/{BasebinCrashDecoder,LegacyCrashDecoder,LegacyCrashLines}.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

/// Decodes plain-text jailbreak basebin crash logs (`launchd`, `jailbreakd`).
enum BasebinCrashDecoder {
    private enum Mode { case fields, backtrace, stackTrace, images, ignored }

    private static let crashedThread = NSRegularExpression(literal: "^Thread (\\d+) crashed\\.$")
    private static let fieldPattern = NSRegularExpression(literal: "^([A-Za-z][A-Za-z0-9 \\[\\]]*):[ \t]*(.*)$")
    private static let registerPattern = NSRegularExpression(literal: "([a-z][a-z0-9]{0,4}) *= *(0x[0-9a-fA-F]+)")
    private static let imagePattern = NSRegularExpression(literal: "^(0x[0-9a-fA-F]+)[ \t]+(/.*)$")
    private static let framePattern = NSRegularExpression(
        literal: "^(0x[0-9a-fA-F]+): (.*) \\((0x[0-9a-fA-F]+) \\+ (0x[0-9a-fA-F]+)\\) "
            + "\\((/.*)\\((0x[0-9a-fA-F]+)\\) \\+ (0x[0-9a-fA-F]+)\\)$",
    )
    private static let placeholders: Set<String> = ["<redacted>", "<unexported>"]

    static func decode(text: String, fileName: ReportFileName) -> CrashReport? {
        var mode = Mode.fields
        var crash = CrashReport()
        var thread = ReportThread(index: 0)
        var sawCrashedThread = false
        var exceptionType: String?
        var signal: String?
        var frameBases: [UInt64?] = []

        for line in text.components(separatedBy: .newlines) where line.utf8.count <= 4096 {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                mode = .fields
                continue
            }
            switch trimmed {
            case "Register State:", "Stripped State:": mode = .ignored; continue
            case "Backtrace:": mode = .backtrace; continue
            case "Stack trace:": mode = .stackTrace; continue
            case "Images:": mode = .images; continue
            default:
                if crashedThread.groups(in: trimmed) != nil {
                    thread.isTriggered = true
                    sawCrashedThread = true
                    continue
                }
            }
            switch mode {
            case .fields:
                guard let groups = fieldPattern.groups(in: line) else { continue }
                let value = groups[2].trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { continue }
                switch groups[1] {
                case "Signal": signal = LegacyCrashDecoder.nameBeforeParen(value)
                case "Exception": exceptionType = value
                default: break
                }
            case .backtrace:
                // Drop PAC-signed addresses (bits >= 47); basebin repeats them stripped on the next line.
                guard let groups = framePattern.groups(in: line),
                      let address = UInt64(hex: groups[1]), address >> 47 == 0
                else { continue }
                let named = !placeholders.contains(groups[2]) ? UInt64(hex: groups[4]) : nil
                thread.frames.append(Frame(
                    imageIndex: nil,
                    imageOffset: UInt64(hex: groups[7]) ?? 0,
                    address: address,
                    symbol: named != nil ? groups[2] : nil,
                    symbolLocation: named,
                    symbolSource: named != nil ? .report : nil,
                ))
                frameBases.append(UInt64(hex: groups[6]))
            case .stackTrace:
                guard let groups = registerPattern.groups(in: line),
                      groups[1] == "pc" || groups[1] == "lr",
                      let address = UInt64(hex: groups[2]), address >> 47 == 0
                else { continue }
                thread.frames.append(Frame(imageIndex: nil, imageOffset: 0, address: address))
                frameBases.append(nil)
            case .images:
                guard let groups = imagePattern.groups(in: line), let base = UInt64(hex: groups[1]) else { continue }
                let path = groups[2].trimmingCharacters(in: .whitespaces)
                let name = path.split(separator: "/").last.map(String.init) ?? path
                crash.images.append(BinaryImage(name: name, path: path, uuid: "", base: base, size: 0))
            case .ignored:
                break
            }
        }

        guard sawCrashedThread, let type = exceptionType ?? signal else { return nil }
        for index in thread.frames.indices {
            let address = thread.frames[index].address
            let image = frameBases[index].flatMap { base in crash.images.firstIndex { $0.base == base } }
                ?? crash.images.indices.filter { crash.images[$0].base <= address }.max { crash.images[$0].base < crash.images[$1].base }
            guard let image else { continue }
            thread.frames[index].imageIndex = image
            thread.frames[index].imageOffset = address &- crash.images[image].base
        }
        crash.processName = fileName.processName
        crash.processPath = crash.images.first { $0.name == fileName.processName }?.path ?? ""
        crash.exceptionType = type
        crash.threads = [thread]
        crash.faultingThreadIndex = 0
        return crash
    }
}

/// Decodes legacy plain-text `.crash` files.
enum LegacyCrashDecoder {
    private enum Mode { case fields, frames(Int), images, ignored }

    private static let threadStart = NSRegularExpression(literal: "^Thread (\\d+)( Crashed)?::?[ \t]*(.*)$")
    private static let threadState = NSRegularExpression(literal: "^Thread (\\d+) crashed with .*:$")
    private static let fieldPattern = NSRegularExpression(literal: "^([A-Za-z][A-Za-z0-9 /_-]*):[ \t]*(.*)$")
    private static let framePattern = NSRegularExpression(literal: "^[ \t]*(\\d+)[ \t]+(.+?)[ \t]+(0x[0-9a-fA-F]+)[ \t]*(.*)$")
    private static let imagePattern = NSRegularExpression(
        literal: "^[ \t]*(0x[0-9a-fA-F]+)[ \t]*-[ \t]*(0x[0-9a-fA-F]+)[ \t]+(.+?)[ \t]+<([0-9a-fA-F-]{32,36})>[ \t]+(.*)$",
    )
    private static let bracketedPID = NSRegularExpression(literal: "^(.*?)[ \t]*\\[(\\d+)\\]$")
    private static let parenthesised = NSRegularExpression(literal: "^(.*?)[ \t]*\\((.*)\\)$")
    private static let sourceLocation = NSRegularExpression(literal: "^(.*?)[ \t]*\\(([^()]+):(\\d+)\\)$")
    private static let architectures: Set<String> = ["arm64", "arm64e", "armv7", "armv7s", "x86_64", "i386"]

    static func decode(text: String) -> CrashReport? {
        var mode = Mode.fields
        var crash = CrashReport()
        var sawHeader = false

        func ensureThread(_ text: String) -> Int? {
            guard let index = Int(text), (0 ..< 4096).contains(index) else { return nil }
            while crash.threads.count <= index {
                crash.threads.append(ReportThread(index: crash.threads.count))
            }
            return index
        }

        func consumeField(_ line: String) {
            guard let groups = fieldPattern.groups(in: line) else { return }
            let value = groups[2].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return }
            switch groups[1] {
            case "Process":
                crash.processName = bracketedPID.groups(in: value)?[1] ?? value
                sawHeader = true
            case "Path":
                crash.processPath = value
                sawHeader = true
            case "Exception Type":
                crash.exceptionType = nameBeforeParen(value)
                sawHeader = true
            case "Triggered by Thread":
                crash.faultingThreadIndex = Int(value)
            default:
                break
            }
        }

        for line in text.components(separatedBy: .newlines) where line.utf8.count <= 4096 {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if case .images = mode {} else {
                    mode = .fields
                }
                continue
            }
            if threadState.groups(in: line) != nil || line.hasPrefix("Application Specific Information:") {
                mode = .ignored
                continue
            }
            if let groups = threadStart.groups(in: line), let index = ensureThread(groups[1]) {
                crash.threads[index].isTriggered = !groups[2].isEmpty
                mode = .frames(index)
                continue
            }
            if line.hasPrefix("Binary Images:") {
                mode = .images
                continue
            }
            switch mode {
            case let .frames(index):
                if let frame = frame(from: line) {
                    crash.threads[index].frames.append(frame)
                } else {
                    mode = .fields
                    consumeField(line)
                }
            case .images:
                if let image = image(from: line) {
                    crash.images.append(image)
                }
            case .fields:
                consumeField(line)
            case .ignored:
                break
            }
        }

        guard sawHeader else { return nil }
        if let index = crash.faultingThreadIndex, !crash.threads.indices.contains(index) {
            crash.faultingThreadIndex = nil
        }
        crash.faultingThreadIndex = crash.faultingThreadIndex ?? crash.threads.firstIndex { $0.isTriggered }
        if !crash.images.isEmpty {
            for ti in crash.threads.indices {
                for fi in crash.threads[ti].frames.indices {
                    let address = crash.threads[ti].frames[fi].address
                    guard let image = crash.images.index(containing: address) else { continue }
                    crash.threads[ti].frames[fi].imageIndex = image
                    crash.threads[ti].frames[fi].imageOffset = address &- crash.images[image].base
                }
            }
        }
        return crash
    }

    static func nameBeforeParen(_ value: String) -> String {
        guard let groups = parenthesised.groups(in: value), !groups[1].isEmpty else { return value }
        return groups[1]
    }

    private static func frame(from line: String) -> Frame? {
        guard let groups = framePattern.groups(in: line), let address = UInt64(hex: groups[3]) else { return nil }
        var frame = Frame(imageIndex: nil, imageOffset: 0, address: address)
        var tail = groups[4].trimmingCharacters(in: .whitespaces)
        if let located = sourceLocation.groups(in: tail), let lineNumber = Int(located[3]) {
            frame.sourceFile = located[2]
            frame.sourceLine = lineNumber
            tail = located[1]
        }
        let parts = tail.components(separatedBy: " + ")
        if parts.count == 2, let offset = UInt64(parts[1]), !parts[0].hasPrefix("0x") {
            frame.symbol = parts[0]
            frame.symbolLocation = offset
            frame.symbolSource = .report
        } else if !tail.isEmpty, !tail.hasPrefix("0x") {
            frame.symbol = tail
            frame.symbolSource = .report
        }
        return frame
    }

    private static func image(from line: String) -> BinaryImage? {
        guard let groups = imagePattern.groups(in: line),
              let base = UInt64(hex: groups[1]), let end = UInt64(hex: groups[2])
        else { return nil }
        var words = groups[3].split(separator: " ").map(String.init)
        if words.count > 1, let last = words.last, architectures.contains(last) {
            words.removeLast()
        }
        let name = words.joined(separator: " ")
        return BinaryImage(
            name: name.hasPrefix("+") ? String(name.dropFirst()) : name,
            path: groups[5].trimmingCharacters(in: .whitespaces),
            uuid: uuidString(groups[4]),
            base: base,
            size: end >= base ? end &- base &+ 1 : 0,
        )
    }

    private static func uuidString(_ raw: String) -> String {
        let hex = raw.filter(\.isHexDigit).uppercased()
        guard hex.count == 32 else { return raw.uppercased() }
        let cuts = [0, 8, 12, 16, 20, 32]
        return (0 ..< 5).map { i in
            let lo = hex.index(hex.startIndex, offsetBy: cuts[i])
            let hi = hex.index(hex.startIndex, offsetBy: cuts[i + 1])
            return String(hex[lo ..< hi])
        }.joined(separator: "-")
    }
}
