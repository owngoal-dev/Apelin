import ApelinProtocol
import Foundation

/// A conversation row or an ordered entry in its summary's trace.
struct ChatMessage: Identifiable, Hashable {
    enum Role: Hashable {
        case user, assistant, tool, compaction
        case thinking(seconds: Int?, tools: Int)
        case approval(ApprovalDecision?)

        var isActivity: Bool {
            switch self {
            case .thinking, .tool: true
            default: false
            }
        }

        var isApproval: Bool {
            switch self {
            case .approval: true
            default: false
            }
        }

        var needsApproval: Bool {
            self == .approval(nil)
        }

        var isThinking: Bool {
            switch self {
            case .thinking(nil, _): true
            default: false
            }
        }
    }

    enum Recovery: Hashable {
        case waitingForNetwork, reconnecting
    }

    let id: UUID
    var role: Role
    var text: String
    var detail = ""
    var trace: [ChatMessage] = []
    var attachments: [ComposerAttachment]
    var isQueued = false
    var sender: String?
    var banner: ToolCallBanner?
    var awaitsResult = false
    var runningTools = 0
    var recovery: Recovery?
    var failure: ChatFailure?
    var receivedTokens: Int?
    var receivedSettles = false
    var runsAsRoot = false
    var isScreenControl = false
    var approvalSections: [ApprovalCardText.Section] = []

    var activityTitle: String {
        guard case let .thinking(seconds, tools) = role else { return text }
        guard let seconds else {
            return switch recovery {
            case .waitingForNetwork: String(localized: "Waiting for Network…")
            case .reconnecting: String(localized: "Reconnecting…")
            case nil:
                runningTools <= 0 ? String(localized: "Thinking…")
                    : runningTools == 1 ? String(localized: "Executing tool…")
                    : String(localized: "Executing \(runningTools) tools…")
            }
        }
        return switch (max(0, seconds), max(0, tools)) {
        case (0, 0): ""
        case (0, 1): String(localized: "Called 1 tool")
        case (0, _): String(localized: "Called \(tools) tools")
        case (1, 0): String(localized: "Thought for 1 second")
        case (_, 0): String(localized: "Thought for \(seconds) seconds")
        case (1, 1): String(localized: "Thought for 1 second and called 1 tool")
        case (1, _): String(localized: "Thought for 1 second and called \(tools) tools")
        case (_, 1): String(localized: "Thought for \(seconds) seconds and called 1 tool")
        default: String(localized: "Thought for \(seconds) seconds and called \(tools) tools")
        }
    }

    var approvalTitle: String {
        text.components(separatedBy: "\n\n").first ?? ""
    }

    var approvalDetail: String {
        text.components(separatedBy: "\n\n").dropFirst().joined(separator: "\n\n")
    }

    init(id: UUID = UUID(), role: Role, text: String, attachments: [ComposerAttachment] = []) {
        self.id = id
        self.role = role
        self.text = text
        self.attachments = attachments
    }
}
