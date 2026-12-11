import Foundation

extension Notification.Name {
    static let composerBehaviorChanged = Notification.Name("wiki.qaq.apelin.composerBehaviorChanged")
}

enum ComposerBehavior {
    static let longPasteThreshold = 512
    static let maxAttachmentBytes = 32 * 1024 * 1024

    static var pasteLargeTextContentAsFile: Bool {
        get { UserDefaults.standard.object(forKey: "composer.pasteLargeTextContentAsFile") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "composer.pasteLargeTextContentAsFile")
            NotificationCenter.default.post(name: .composerBehaviorChanged, object: nil)
        }
    }

    static var useConfirmationOnSend: Bool {
        get { UserDefaults.standard.bool(forKey: "composer.useConfirmationOnSend") }
        set {
            UserDefaults.standard.set(newValue, forKey: "composer.useConfirmationOnSend")
            NotificationCenter.default.post(name: .composerBehaviorChanged, object: nil)
        }
    }
}
