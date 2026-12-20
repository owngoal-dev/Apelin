import ApelinProtocol
import Foundation

extension Notification.Name {
    static let agentPermissionsChanged = Notification.Name("wiki.qaq.apelin.agentPermissionsChanged")
}

enum AgentPermissions {
    static var mode: ApprovalMode {
        get { UserDefaults.standard.string(forKey: "agent.permissionMode").flatMap(ApprovalMode.init(rawValue:)) ?? .relaxed }
        set {
            guard newValue != mode else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: "agent.permissionMode")
            NotificationCenter.default.post(name: .agentPermissionsChanged, object: nil)
        }
    }

    static var asksBeforeScreen: Bool {
        get { UserDefaults.standard.object(forKey: "agent.asksBeforeScreen") as? Bool ?? true }
        set {
            guard newValue != asksBeforeScreen else { return }
            UserDefaults.standard.set(newValue, forKey: "agent.asksBeforeScreen")
            NotificationCenter.default.post(name: .agentPermissionsChanged, object: nil)
        }
    }

    static func title(for mode: ApprovalMode) -> String {
        switch mode {
        case .confirm: String(localized: "Strict")
        case .relaxed: String(localized: "Relaxed")
        case .full: String(localized: "Full")
        }
    }

    static var explanation: String {
        String(localized: "Strict: asks before commands and sensitive changes.\n\nRelaxed: runs these operations without asking, within the app’s permissions, but asks before any command that runs as root.\n\nFull: runs commands as root without asking too.")
    }
}
