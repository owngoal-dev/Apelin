import ApelinProtocol
import UIKit

final class PermissionModeController: FormTableController {
    private let modes: [ApprovalMode] = [.confirm, .relaxed, .full]

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Permission Mode")
        updateRows()
    }

    @objc private dynamic func updateRows() {
        apply([
            FormSection("modes", footer: AgentPermissions.explanation, rows: modes.map { mode in
                .checkmark("mode.\(mode.rawValue)", title: AgentPermissions.title(for: mode), selected: mode == AgentPermissions.mode) { [weak self] in
                    self?.choose(mode)
                }
            }),
            FormSection(
                "screen",
                footer: String(localized: "While this is on, the agent asks you before it opens an app or a link, reads what is on the screen, acts on it, or takes a screenshot, through Apelin’s screen tools or icli, in every permission mode. Turning it off applies to open chats immediately."),
                rows: [.toggle("screen", title: String(localized: "Ask Before Using the Screen"), isOn: AgentPermissions.asksBeforeScreen) { [weak self] on in
                    AgentPermissions.asksBeforeScreen = on
                    self?.updateRows()
                }],
            ),
        ])
    }

    private func choose(_ mode: ApprovalMode) {
        let current = AgentPermissions.mode
        guard mode != current else { return }
        switch mode {
        // Root without asking requires prose confirmation plus device-owner authentication.
        case .full:
            presentConfirmation(
                title: "Enable Full Mode?",
                message: "The agent can run commands as root without asking, with full control of this device. Open chats switch immediately.",
                confirmTitle: "Enable Full Mode",
                destructive: true,
            ) { [weak self] in
                Task { @MainActor in
                    guard await DeviceOwnerCheck.confirm(reason: String(localized: "Let the agent run commands as root without asking.")) else { return }
                    self?.save(mode)
                }
            }
        case .relaxed where current == .confirm:
            presentConfirmation(
                title: "Enable Relaxed Mode?",
                message: "The agent can run commands and make changes without asking, within the app’s permissions. Open chats switch immediately.",
                confirmTitle: "Enable Relaxed Mode",
            ) { [weak self] in self?.save(mode) }
        default:
            save(mode)
        }
    }

    private func save(_ mode: ApprovalMode) {
        AgentPermissions.mode = mode
        updateRows()
    }
}
