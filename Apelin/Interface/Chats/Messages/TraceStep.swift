import ApelinProtocol
import Foundation

/// A single row in the trace sheet summarizing a thought, tool call, or approval.
struct TraceStep: Hashable {
    let id: UUID
    let title: String
    let subtitle: String
    let hasDetail: Bool
    static let excerptLength = 160

    init(_ message: ChatMessage) {
        id = message.id
        switch message.role {
        case .thinking:
            title = String(localized: "Thoughts")
            subtitle = Self.excerpt(message.text)
            hasDetail = !subtitle.isEmpty
        case let .approval(decision):
            title = message.approvalTitle
            subtitle = Self.decisionText(decision, runsAsRoot: message.runsAsRoot)
            hasDetail = !message.approvalDetail.isEmpty
        default:
            let detail = ToolCallDetail(detail: message.detail, title: message.text)
            title = message.text
            subtitle = Self.excerpt(Self.callLine(detail))
            hasDetail = !detail.sections.isEmpty
        }
    }

    static func messages(of summary: ChatMessage) -> [ChatMessage] {
        guard !summary.trace.isEmpty else { return [summary] }
        var seen: Set<UUID> = []
        return summary.trace.filter { seen.insert($0.id).inserted }
    }

    static func excerpt(_ text: String) -> String {
        var line = ""
        var length = 0
        var spaced = false
        for character in text {
            guard !character.isWhitespace else {
                spaced = length > 0
                continue
            }
            let added = spaced ? 2 : 1
            guard length + added <= excerptLength else { return line + "…" }
            if spaced {
                line.append(" ")
            }
            line.append(character)
            length += added
            spaced = false
        }
        return line
    }

    static func decisionText(_ decision: ApprovalDecision?, runsAsRoot: Bool) -> String {
        switch decision {
        case nil: runsAsRoot ? String(localized: "Root Approval Required") : String(localized: "Approval Required")
        case .approve: String(localized: "Allowed Once")
        case .deny: String(localized: "Denied")
        }
    }

    private static func callLine(_ detail: ToolCallDetail) -> String {
        var values = Dictionary(
            detail.sections.compactMap { section in section.name.map { ($0, section.value) } },
            uniquingKeysWith: { first, _ in first },
        )
        if let argv = values["argv"], let words = try? JSONDecoder().decode([String].self, from: Data(argv.utf8)) {
            values["argv"] = CommandLineText.quoted(words)
        }
        return ["reason", "argv", "command", "script", "path", "pattern", String(localized: "Result")]
            .lazy.compactMap { values[$0] }.first { !$0.allSatisfy(\.isWhitespace) } ?? detail.sections.first?.value ?? ""
    }
}
