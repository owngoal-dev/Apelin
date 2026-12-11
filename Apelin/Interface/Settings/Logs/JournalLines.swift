import Foundation

enum JournalLevel: String, CaseIterable, Sendable {
    case verbose, info, warning, error, critical
}

struct JournalLine: Hashable, Sendable {
    let timestamp: String
    let level: JournalLevel
    let category: String
    let message: String
    let fullText: String

    func appending(_ line: String) -> JournalLine {
        JournalLine(timestamp: timestamp, level: level, category: category, message: message + "\n" + line, fullText: fullText + "\n" + line)
    }
}

enum JournalLines {
    static func parse(_ text: String) -> [JournalLine] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }

        var parsedLines: [JournalLine] = []
        var currentCategory = "System"
        var building: JournalLine?
        func flush() {
            if let logLine = building {
                parsedLines.append(logLine); building = nil
            }
        }
        for line in lines {
            if let category = category(line) {
                flush()
                currentCategory = category
            } else if let logLine = entry(line, category: currentCategory) {
                flush()
                building = logLine
            } else if let current = building {
                building = current.appending(line)
            } else if !line.isEmpty {
                building = JournalLine(timestamp: "", level: .info, category: currentCategory, message: line, fullText: line)
            }
        }
        flush()
        return parsedLines
    }

    private static func category(_ line: String) -> String? {
        guard line.hasPrefix("["), line.hasSuffix("]"), line.count >= 3, !line.contains("|") else { return nil }
        let name = String(line.dropFirst().dropLast())
        return name.isEmpty ? nil : name
    }

    private static func entry(_ line: String, category: String) -> JournalLine? {
        guard line.hasPrefix("* |") else { return nil }
        let body = line.dropFirst(3)
        guard let levelSep = body.firstIndex(of: "|"),
              let level = JournalLevel(rawValue: body[..<levelSep].trimmingCharacters(in: .whitespaces))
        else { return nil }
        var rest = body[body.index(after: levelSep)...]
        if rest.first == " " {
            rest = rest.dropFirst()
        }
        guard let timeSep = rest.firstIndex(of: "|") else { return nil }
        let timestamp = rest[..<timeSep].trimmingCharacters(in: .whitespaces)
        var message = rest[rest.index(after: timeSep)...]
        if message.first == " " {
            message = message.dropFirst()
        }
        return JournalLine(
            timestamp: String(timestamp), level: level, category: category,
            message: String(message), fullText: "[\(category)] \(line)",
        )
    }
}
