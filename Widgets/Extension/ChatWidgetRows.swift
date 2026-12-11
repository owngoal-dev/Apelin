import SwiftUI

extension ChatWidgetSnapshot.Chat {
    var statusLine: String {
        switch status {
        case .working: String(localized: "Working")
        case .waiting: approvalStep.map { String(localized: "Approve: \($0)") } ?? String(localized: "Needs Approval")
        case .done: String(localized: "Done")
        case .failed: String(localized: "Failed")
        }
    }

    var projectName: String {
        project ?? String(localized: "General Chat")
    }

    private var approvalStep: String? {
        switch approvalTool {
        case "apelin_package_install": String(localized: "Install")
        case "apelin_package_remove": String(localized: "Remove")
        case "apelin_project_build": String(localized: "Build")
        case "shell_run": String(localized: "Run")
        case "apelin_device_respring": String(localized: "Respring")
        case "file_write", "file_create", "file_edit": String(localized: "Edit")
        case "git_commit": String(localized: "Commit")
        case "git_pull": String(localized: "Pull")
        case "git_push": String(localized: "Push")
        case "apelin_package_publish", "apelin_package_release": String(localized: "Publish")
        case "apelin_git_set_author", "apelin_git_save_credential", "apelin_git_remove_credential": String(localized: "Git Settings")
        case "apelin_project_create": String(localized: "Create Project")
        case "apelin_project_rename": String(localized: "Rename Project")
        case "apelin_skill_save": String(localized: "Save Skill")
        case "apelin_skill_remove": String(localized: "Remove Skill")
        case "apelin_screen_interact": String(localized: "Control Screen")
        default: nil
        }
    }
}

extension ChatWidgetSnapshot {
    var summaryLine: String? {
        waitingCount > 0 ? String(localized: "\(waitingCount) awaiting approval")
            : workingCount > 0 ? String(localized: "\(workingCount) working") : nil
    }
}

struct ChatWidgetSummary: View {
    let snapshot: ChatWidgetSnapshot

    var body: some View {
        if let summary = snapshot.summaryLine {
            Text(summary).font(.rounded(.subheadline)).opacity(0.6).lineLimit(1).contentTransition(.numericText())
        }
    }
}

struct ChatWidgetHeader: View {
    let snapshot: ChatWidgetSnapshot
    let theme: WidgetTheme

    var body: some View {
        HStack(alignment: .center, spacing: WidgetSpacing.line) {
            MarkView(size: 22, braces: theme.braces)
            Text(verbatim: "Apelin").font(.rounded(.subheadline, .bold))
            Spacer(minLength: WidgetSpacing.line)
            ChatWidgetSummary(snapshot: snapshot)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ChatWidgetRows: View {
    let snapshot: ChatWidgetSnapshot
    let theme: WidgetTheme
    let limit: Int
    var spacing = WidgetSpacing.row, linksRows = false

    var body: some View {
        let shown = snapshot.chats.prefix(limit)
        let hidden = snapshot.totalCount - shown.count
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(shown) { chat in
                if linksRows {
                    Link(destination: chat.link) { row(chat) }
                } else {
                    row(chat)
                }
            }
            if hidden > 0 {
                Text("\(hidden) more chats").font(.rounded(.footnote)).opacity(0.5).padding(.leading, WidgetSpacing.dotColumn)
            }
        }
    }

    private func row(_ chat: ChatWidgetSnapshot.Chat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WidgetSpacing.line) {
            StatusDot(color: theme.color(for: chat.status)).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
            Text(verbatim: chat.title).font(.rounded(.subheadline)).lineLimit(1).layoutPriority(1)
            Spacer(minLength: WidgetSpacing.line)
            Text(verbatim: chat.projectName).font(.rounded(.footnote)).opacity(0.5).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(chat.statusLine))
    }
}
