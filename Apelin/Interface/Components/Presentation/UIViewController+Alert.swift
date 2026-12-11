import AlertController
import UIKit

extension UIViewController {
    var topmostPresented: UIViewController {
        var top = self
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    func presentNotice(title: String.LocalizationValue, message: String.LocalizationValue, dismissTitle: String.LocalizationValue = "Dismiss", onDismiss: @escaping () -> Void = {}) {
        present(AlertViewController(title: title, message: message) { context in
            context.addAction(title: dismissTitle) { context.dispose { onDismiss() } }
        }, animated: true)
    }

    @_disfavoredOverload
    func presentNotice(title: String.LocalizationValue, message: String, dismissTitle: String.LocalizationValue = "Dismiss", onDismiss: @escaping () -> Void = {}) {
        presentNotice(title: title, message: String.LocalizationValue(message), dismissTitle: dismissTitle, onDismiss: onDismiss)
    }

    func presentConfirmation(
        title: String.LocalizationValue, message: String.LocalizationValue,
        cancelTitle: String.LocalizationValue = "Cancel", confirmTitle: String.LocalizationValue = "Confirm",
        destructive: Bool = false, onConfirm: @escaping () -> Void,
    ) {
        let accent = AlertControllerConfiguration.accentColor
        let accentForeground = AlertControllerConfiguration.accentForegroundColor
        if destructive {
            AlertControllerConfiguration.accentColor = .systemRed
            AlertControllerConfiguration.accentForegroundColor = .white
        }
        let alert = AlertViewController(title: title, message: message) { context in
            context.addAction(title: cancelTitle) { context.dispose() }
            context.addAction(title: confirmTitle, attribute: .accent) { context.dispose { onConfirm() } }
        }
        present(alert, animated: true) {
            AlertControllerConfiguration.accentColor = accent
            AlertControllerConfiguration.accentForegroundColor = accentForeground
        }
    }

    func presentTextInput(
        title: String.LocalizationValue, message: String.LocalizationValue, placeholder: String.LocalizationValue,
        doneTitle: String.LocalizationValue, onConfirm: @escaping @MainActor (String) -> Void,
    ) {
        present(AlertInputViewController(title: title, message: message, placeholder: placeholder, text: "", doneButtonText: doneTitle, onConfirm: onConfirm), animated: true)
    }
}
