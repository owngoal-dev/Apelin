import ApelinProtocol
import Foundation

enum AgentPermissions {
    static var mode: ApprovalMode {
        get { UserDefaults.standard.string(forKey: "agent.permissionMode").flatMap(ApprovalMode.init(rawValue:)) ?? .relaxed }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "agent.permissionMode") }
    }

    static var asksBeforeScreen: Bool {
        get { UserDefaults.standard.object(forKey: "agent.asksBeforeScreen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "agent.asksBeforeScreen") }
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
