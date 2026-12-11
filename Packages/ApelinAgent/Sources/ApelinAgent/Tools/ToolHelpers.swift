import ApelinCore
import enum ApelinProtocol.AgentNoticeRules
import enum ApelinProtocol.AgentToolName
import enum ApelinProtocol.BuildBootstrap
import enum ApelinProtocol.FeedbackRules
import CryptoKit
import Foundation
import KWWKAI

/// Masks `token` on `apelin_git_save_credential` (including legacy tool names) before events/logs record it.
enum ToolArgumentRedaction {
    static let mask = "••••••••"

    static func redacted(_ arguments: String, tool: String) -> String {
        guard AgentToolName.canonical(tool) == .gitSaveCredential else { return arguments }
        guard case var .object(fields)? = try? JSONCoding.decode(ApelinCore.JSONValue.self, from: Data(arguments.utf8)) else { return "{}" }
        if fields["token"] != nil {
            fields["token"] = .string(mask)
        }
        guard let data = try? JSONCoding.encode(ApelinCore.JSONValue.object(fields)) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Revision hashing & edit validation for `apelin_feedback_read` / `apelin_feedback_edit`.
enum FeedbackEdit {
    static let numberKey = "number"
    static let revisionKey = "revision"

    static func revision(title: String, body: String) -> String {
        let data = (try? JSONEncoder().encode([title, body])) ?? Data()
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func number(_ arguments: KWWKAI.JSONValue) throws -> Int {
        guard let number = arguments.argInt(numberKey), number >= 1 else {
            throw ToolArgumentError("Name the issue by its number on \(FeedbackRules.repository), such as 12.")
        }
        return number
    }

    static func approval(for arguments: KWWKAI.JSONValue, issue: FeedbackReadToolResponse) throws -> FeedbackEditApproval {
        guard issue.openedByUser else {
            throw ToolDeniedError(message: "Nothing was changed: #\(issue.issue) was opened by \(issue.author), not by the user's GitHub account, and only an issue the account opened can be edited. The user can comment on it on GitHub.")
        }
        guard let revision = arguments.argNonEmptyString(revisionKey) else {
            throw ToolArgumentError("Nothing was changed: read the issue with apelin_feedback_read first and pass the revision it answered.")
        }
        guard revision == issue.revision else {
            throw ToolDeniedError(message: "Nothing was changed: #\(issue.issue) changed on GitHub since the read that revision came from, perhaps by the user. Read it again with apelin_feedback_read, keep what changed there, and show the user the edit against what it says now before asking again.")
        }
        let title = arguments.argString("title").map { $0.trimmingCharacters(in: .whitespaces) }
        let body = arguments.argString("body")
        let newTitle = title == issue.title ? nil : title
        let newBody = body == issue.body ? nil : body
        if let refusal = FeedbackRules.editRefusal(title: newTitle, body: newBody) {
            throw ToolArgumentError("Nothing was changed: \(refusal.explanation).")
        }
        return FeedbackEditApproval(
            repository: issue.repository, number: issue.issue, url: issue.url,
            title: newTitle, body: newBody, currentTitle: issue.title, currentBody: issue.body,
        )
    }
}

/// Rate and size bounds for `apelin_notification_send`.
struct UserNotices {
    private var sentThisTurn = 0
    private var lastSent: Date?

    mutating func take(_ arguments: KWWKAI.JSONValue, now: Date) throws -> (title: String?, body: String) {
        guard let body = try AgentNoticeRules.plain(arguments.requireString("body")) else {
            throw ToolArgumentError("body is empty: say in a sentence what happened or what the user must do")
        }
        guard body.count <= AgentNoticeRules.maximumBodyLength else {
            throw ToolArgumentError("body is \(body.count) characters; keep it to \(AgentNoticeRules.maximumBodyLength), one or two plain sentences")
        }
        let title = AgentNoticeRules.plain(arguments.argString("title"))
        if let title, title.count > AgentNoticeRules.maximumTitleLength {
            throw ToolArgumentError("title is \(title.count) characters; keep it to \(AgentNoticeRules.maximumTitleLength), a few words, or leave it out")
        }
        guard sentThisTurn < AgentNoticeRules.maximumPerTurn else {
            throw ToolDeniedError(message: "Not sent: this turn has sent \(AgentNoticeRules.maximumPerTurn) notifications, the most one may. Say the rest in your reply; Apelin notifies the user when the turn ends.")
        }
        if let lastSent, now.timeIntervalSince(lastSent) < AgentNoticeRules.minimumInterval {
            let seconds = Int(AgentNoticeRules.minimumInterval)
            throw ToolDeniedError(message: "Not sent: the last notification went less than \(seconds) seconds ago, and they must be at least \(seconds) seconds apart. Fold this into the next one, or into your reply.")
        }
        sentThisTurn += 1
        lastSent = now
        return (title, body)
    }

    mutating func turnEnded() {
        sentThisTurn = 0
    }

    var sentMessage: String {
        let left = AgentNoticeRules.maximumPerTurn - sentThisTurn
        let remaining = left == 0 ? "no more this turn" : "\(left) left this turn"
        return "Notification sent (\(remaining)); shown if Apelin is not in front."
    }
}

extension ToolRunner {
    static func conversationWait(_ arguments: KWWKAI.JSONValue) -> Int {
        min(HostClient.maximumConversationWaitSeconds, max(0, arguments.argInt("wait_seconds") ?? 0))
    }

    static func conversation(_ arguments: KWWKAI.JSONValue) throws -> String {
        let id = try arguments.requireString("session_id").trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { throw ToolArgumentError("session_id is empty") }
        return id
    }

    static func bootstrap(_ arguments: KWWKAI.JSONValue) throws -> String? {
        let bootstrap = arguments.argString("bootstrap")
        guard bootstrap.map({ BuildBootstrap(rawValue: $0) != nil }) ?? true else {
            throw ToolDeniedError(message: "bootstrap must be roothide or rootless")
        }
        return bootstrap
    }

    static func templateValues(_ arguments: KWWKAI.JSONValue) throws -> [String: TemplateValue] {
        guard case let .object(object) = arguments, let given = object["values"] else { return [:] }
        guard case let .object(values) = given else { throw ToolArgumentError("values must be an object") }
        var converted: [String: TemplateValue] = [:]
        for (name, value) in values.sorted(by: { $0.key < $1.key }) {
            converted[name] = try templateValue(value, named: name)
        }
        return converted
    }

    private static func templateValue(_ value: KWWKAI.JSONValue, named name: String) throws -> TemplateValue {
        switch value {
        case let .string(text): .string(text)
        case let .bool(flag): .boolean(flag)
        case let .int(number): .integer(number)
        case let .double(number) where number.rounded() == number && abs(number) < 1e15: .integer(Int(number))
        case let .array(items):
            try .list(items.map { item in
                guard case let .string(text) = item else {
                    throw ToolArgumentError(#"\#(name): a list holds strings only, such as ["com.apple.springboard", "com.apple.Preferences"]"#)
                }
                return text
            })
        default: throw ToolArgumentError("\(name) must be a string, boolean, integer or list of strings")
        }
    }

    static func uiAction(_ arguments: KWWKAI.JSONValue) throws -> UIAction {
        func number(_ key: String) throws -> Double {
            guard let value = arguments.argDouble(key) else { throw ToolArgumentError("missing number '\(key)'") }
            return value
        }
        switch try arguments.requireString("action") {
        case "tap": return try .tap(x: number("x"), y: number("y"))
        case "tap_element": return try .tapElement(id: arguments.requireString("element_id"))
        case "type_text": return try .typeText(arguments.requireString("text"))
        case "swipe":
            return try .swipe(
                fromX: number("x"), fromY: number("y"), toX: number("to_x"), toY: number("to_y"),
                durationMilliseconds: arguments.argInt("duration_ms") ?? UIAction.defaultSwipeMilliseconds,
            )
        case "press_button":
            let button = try arguments.requireString("button")
            guard ["wake", "home", "lock", "unlock"].contains(button) else {
                throw ToolArgumentError("unknown button \(button); the buttons are wake, home, lock and unlock")
            }
            return .pressButton(button)
        case let other: throw ToolArgumentError("unknown action \(other)")
        }
    }
}
