import ApelinCore
import ApelinProtocol
import Foundation

struct AgentNotice: Equatable, Sendable {
    var identifier: String
    var sessionID: String
    var title: Text
    var subtitle: Text?
    var body: Text?

    var link: String {
        "apelin://conversation/" + sessionID
    }

    enum Text: Equatable, Sendable { case verbatim(String); case key(String) }
}

struct AgentNoticeMarks: Codable, Equatable, Sendable {
    var turns = 0, approvals = 0, notices = 0

    func union(_ other: AgentNoticeMarks) -> AgentNoticeMarks {
        AgentNoticeMarks(turns: max(turns, other.turns), approvals: max(approvals, other.approvals), notices: max(notices, other.notices))
    }

    init(turns: Int = 0, approvals: Int = 0, notices: Int = 0) {
        self.turns = turns; self.approvals = approvals; self.notices = notices
    }

    init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        turns = try v.decodeIfPresent(Int.self, forKey: .turns) ?? 0
        approvals = try v.decodeIfPresent(Int.self, forKey: .approvals) ?? 0
        notices = try v.decodeIfPresent(Int.self, forKey: .notices) ?? 0
    }
}

struct AgentNoticeTrack: Sendable {
    static let kinds: Set<String> = ["prompt", "message", "error", "toolCall", "approvalRequested", "finished", AgentNoticeRules.eventKind]

    let sessionID: String
    var headless: Bool
    private(set) var marks = AgentNoticeMarks()
    private var firstPrompt: String?, lastMessage: String?, lastError: String?
    private var reasons: [String: String] = [:]
    private var turnNotices = 0

    init(sessionID: String, headless: Bool = false) {
        self.sessionID = sessionID; self.headless = headless
    }

    mutating func take(_ kind: String, payload: JSONValue?, title: String?, posted: AgentNoticeMarks) -> AgentNotice? {
        switch kind {
        case "prompt":
            turnNotices = 0
            if firstPrompt == nil {
                firstPrompt = AgentConversationRules.title(payload?["text"]?.stringValue)
            }
        case "message":
            if let text = payload?["text"]?.stringValue, AgentNoticeText.excerpt(text) != nil {
                lastMessage = text
            }
        case "error":
            if let msg = payload?["message"]?.stringValue, !msg.isEmpty {
                lastError = msg
            }
        case "toolCall":
            if let id = payload?["id"]?.stringValue, let reason = AgentNoticeText.reason(arguments: payload?["arguments"]?.stringValue) {
                reasons[id] = reason
            }
        case "approvalRequested":
            marks.approvals += 1
            guard !headless, marks.approvals > posted.approvals else { return nil }
            let reason = payload?["toolCallID"]?.stringValue.flatMap { reasons[$0] }
                ?? payload?["reason"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            return AgentNotice(
                identifier: "\(sessionID).approval.\(marks.approvals)", sessionID: sessionID, title: conversation(title),
                subtitle: .key(AgentApprovals.isRootRequest(payload) ? "Root Approval Required" : "Approval Required"),
                body: reason.map(AgentNotice.Text.verbatim),
            )
        case "finished":
            marks.turns += 1
            defer { lastMessage = nil; lastError = nil; reasons = [:]; turnNotices = 0 }
            guard !headless, marks.turns > posted.turns else { return nil }
            let excerpt = lastMessage.flatMap { AgentNoticeText.excerpt($0) }
            let id = "\(sessionID).turn.\(marks.turns)"
            switch payload?["reason"]?.stringValue {
            case "completed": return AgentNotice(identifier: id, sessionID: sessionID, title: conversation(title), body: excerpt.map(AgentNotice.Text.verbatim) ?? .key("Done"))
            case "failed": return AgentNotice(identifier: id, sessionID: sessionID, title: conversation(title), subtitle: .key("Failed"), body: (lastError ?? excerpt).map(AgentNotice.Text.verbatim))
            default: return nil
            }
        case AgentNoticeRules.eventKind:
            marks.notices += 1
            turnNotices += 1
            guard !headless, marks.notices > posted.notices, turnNotices <= AgentNoticeRules.maximumPerTurn,
                  let body = AgentNoticeRules.bounded(payload?["body"]?.stringValue, limit: AgentNoticeRules.maximumBodyLength)
            else { return nil }
            let headline = AgentNoticeRules.bounded(payload?["title"]?.stringValue, limit: AgentNoticeRules.maximumTitleLength)
            return AgentNotice(
                identifier: "\(sessionID).notice.\(marks.notices)", sessionID: sessionID, title: conversation(title),
                subtitle: headline.map(AgentNotice.Text.verbatim), body: .verbatim(body),
            )
        default: break
        }
        return nil
    }

    private func conversation(_ title: String?) -> AgentNotice.Text {
        (AgentConversationRules.title(title) ?? firstPrompt).map(AgentNotice.Text.verbatim) ?? .key("New Chat")
    }
}

enum AgentNoticeText {
    static let excerptLength = 180

    static func excerpt(_ markdown: String, limit: Int = excerptLength) -> String? {
        var parts: [String] = [], inFence = false
        for raw in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let isFence = line.hasPrefix("```") || line.hasPrefix("~~~")
            if isFence {
                inFence.toggle()
            }
            if isFence || inFence || line.isEmpty || isStructure(line) {
                guard parts.isEmpty else { break }
                continue
            }
            let text = plain(line)
            if !text.isEmpty {
                parts.append(text)
            }
        }
        let joined = parts.joined(separator: " ").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard !joined.isEmpty else { return nil }
        guard joined.count > limit else { return joined }
        var cut = String(joined.prefix(limit - 1))
        if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) < 30 {
            cut = String(cut[..<space])
        }
        return cut.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters)) + "…"
    }

    static func reason(arguments: String?) -> String? {
        guard let arguments, let values = try? JSONCoding.decode(JSONValue.self, from: Data(arguments.utf8)),
              let reason = values["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty
        else { return nil }
        return reason
    }

    private static func isStructure(_ line: String) -> Bool {
        line.range(of: "^#{1,6}(\\s|$)", options: .regularExpression) != nil
            || line.range(of: "^([-*_]\\s*){3,}$", options: .regularExpression) != nil
            || line.hasPrefix("|") || line.hasPrefix("$$")
    }

    private static func plain(_ line: String) -> String {
        [
            ("^(>\\s*)+", ""), ("^([-*+]|\\d{1,3}[.)])\\s+", ""), ("^\\[[ xX]\\]\\s+", ""),
            ("!\\[([^\\]]*)\\]\\([^)]*\\)", "$1"), ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
            ("(\\*\\*|__|~~|`)", ""), ("\\*([^*\\s][^*]*)\\*", "$1"),
        ].reduce(line) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression) }
            .trimmingCharacters(in: .whitespaces)
    }
}

/// Relays agent task events into deduplicated banners, persisting high-water marks in `notices.json`.
actor AgentNotices {
    private let file: URL
    private let post: @Sendable (AgentNotice) -> Void
    private var marks: [String: AgentNoticeMarks]
    private var tracks: [TaskID: AgentNoticeTrack] = [:]

    init(file: URL, sessions: URL, post: @escaping @Sendable (AgentNotice) -> Void) {
        self.file = file; self.post = post
        var saved: [String: AgentNoticeMarks] = [:]
        if let data = try? Data(contentsOf: file) {
            if let entries = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
                for (session, value) in entries {
                    saved[session] = try? JSONDecoder().decode(AgentNoticeMarks.self, from: JSONCoding.encode(value))
                }
            } else {
                UnreadableFile.setAside(file) // Preserve unreadable file beside rather than overwriting (issue #33).
            }
        }
        marks = saved.filter { UUID(uuidString: $0.key) != nil && FileManager.default.fileExists(atPath: sessions.appendingPathComponent($0.key).path) }
    }

    func opened(session: String, task: TaskID, headless: Bool) {
        tracks[task] = AgentNoticeTrack(sessionID: session, headless: headless)
    }

    func relayed(_ record: TaskRegistry.Record, kind: String, payload: JSONValue?) async {
        guard record.kind == .agent, let session = record.ownerKey else { return }
        if kind == TaskEvent.stateKind {
            if payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))?.isTerminal == true {
                tracks[record.id] = nil
            }
            return
        }
        guard AgentNoticeTrack.kinds.contains(kind) else { return }
        let title = await AgentSessionTable.shared.entry(session)?.title
        var track = tracks[record.id] ?? AgentNoticeTrack(sessionID: session)
        let posted = marks[session] ?? AgentNoticeMarks()
        let notice = track.take(kind, payload: payload, title: title, posted: posted)
        tracks[record.id] = track
        let advanced = posted.union(track.marks)
        if advanced != posted {
            marks[session] = advanced
            if let data = try? JSONEncoder().encode(marks) {
                try? data.write(to: file, options: .atomic)
            }
        }
        if let notice {
            post(notice)
        }
    }
}
