import AlertController
import ApelinProtocol
import SPIndicator
import UIKit

@MainActor
enum StarPrompt {
    private static let stateKey = "starPrompt.state"
    private static var isChecking = false

    private static var state: StarPromptState {
        get {
            UserDefaults.standard.data(forKey: stateKey)
                // persisted-read: one preference, the prompt's pacing; its default only asks again
                .flatMap { try? JSONDecoder().decode(StarPromptState.self, from: $0) } ?? StarPromptState()
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: stateKey)
            }
        }
    }

    static func buildsCompleted(_ count: Int, from controller: UIViewController) {
        guard count > 0, state.isOpen else { return }
        Task { [weak controller] in
            guard let settings = try? await ApelinService.app.gitSettings(),
                  settings.credentials.contains(where: { $0.host == GitHubDeviceFlow.host })
            else { return }
            state.count(count)
            let now = Date()
            guard state.mayCheck(at: now), !isChecking else { return }
            isChecking = true
            defer { isChecking = false }
            state.recordCheck(at: now)
            guard let starred = try? await ApelinService.app.feedbackStarState().starred else { return }
            guard !starred else { state.finish(); return }
            guard let page = controller.flatMap({ topPage(over: $0) }) else { return }
            page.presentConfirmation(
                title: "Do You Like Apelin?", message: "Please star us on GitHub. It helps us go further.",
                cancelTitle: "Maybe Later", confirmTitle: "Star Now",
            ) {
                state.finish()
                Task {
                    do {
                        _ = try await ApelinService.app.feedbackStar()
                        let star = UIImage(systemName: "star.fill")?.withTintColor(.systemYellow, renderingMode: .alwaysOriginal)
                        SPIndicator.present(title: String(localized: "Thank You"), message: String(localized: "Starred on GitHub"), preset: star.map { .custom($0) } ?? .done, haptic: .success)
                    } catch { (topPage(over: page) ?? page).presentNotice(title: "Unable to Star Apelin", message: error.readableMessage) }
                }
            }
            if page.presentedViewController is AlertBaseController {
                state.recordAsk()
            }
        }
    }

    private static func topPage(over controller: UIViewController) -> UIViewController? {
        guard UIApplication.shared.applicationState == .active, var page = controller.view.window?.rootViewController else { return nil }
        while let presented = page.presentedViewController {
            guard !presented.isBeingDismissed else { return nil }
            page = presented
        }
        guard !page.isBeingPresented, !(page is AlertBaseController), !(page is UIAlertController) else { return nil }
        return page
    }
}
