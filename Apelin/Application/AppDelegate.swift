import AlertController
import ApelinCore
import UIKit

/// Not `@main`: `main.swift` clears saved scenes before `UIApplicationMain`.
final class AppDelegate: UIResponder, UIApplicationDelegate {
    @objc dynamic func application(_ application: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        ExecutableWatch.start {
            let alert = UIAlertController(title: String(localized: "Apelin Updated or Removed"), message: String(localized: "Quit to apply the change, or keep using this version for now."), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Later"), style: .cancel))
            alert.addAction(UIAlertAction(title: String(localized: "Quit"), style: .destructive) { _ in QuietExit.run() })
            Self.presentWhenActive(alert, in: application)
        }
        // Recover container data before anything reads DataFolder.app.
        let recovered = DataFolder.container.flatMap { ContainerDataFolder.recover(from: $0, into: .app) }
        AppJournal.start()
        recovered.map(AppJournal.note)
        NetworkAccess.start()
        EnabledModels.forgetRetiredProviders()
        ConversationNotices.start()
        AlertControllerConfiguration.alertImage = UIImage(named: "AppIconMark")
        AlertControllerConfiguration.accentColor = AppAccent.color(glass: .systemBlue)
        AlertControllerConfiguration.accentForegroundColor = AppAccent.foreground(glass: .white)
        ConsoleLaunch.start()
        return true
    }

    @objc dynamic func applicationWillTerminate(_: UIApplication) {
        ChatWidgetPublisher.endActivitiesForQuit()
    }

    @objc dynamic func application(_: UIApplication, configurationForConnecting session: UISceneSession, options _: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    /// Presents once a scene is active, deferring via `didActivateNotification` if fired at launch or in background.
    @objc private dynamic static func presentWhenActive(_ alert: UIAlertController, in application: UIApplication) {
        guard let scene = application.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else {
            var observer: NSObjectProtocol?
            observer = NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    observer.map(NotificationCenter.default.removeObserver)
                    presentWhenActive(alert, in: application)
                }
            }
            return
        }
        scene.keyWindow?.rootViewController?.topmostPresented.present(alert, animated: true)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    @objc dynamic var window: UIWindow?

    @objc dynamic func scene(_ scene: UIScene, willConnectTo _: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.tintColor = AppAccent.windowTint
        window.rootViewController = RootInterfaceController()
        window.makeKeyAndVisible()
        self.window = window
        DispatchQueue.main.async { [weak self] in self?.openURLs(connectionOptions.urlContexts, in: scene) }
    }

    @objc dynamic func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        guard let scene = scene as? UIWindowScene else { return }
        openURLs(contexts, in: scene)
    }

    @objc private dynamic func openURLs(_ contexts: Set<UIOpenURLContext>, in scene: UIWindowScene) {
        guard let context = contexts.first, !ApelinLinkRouter.open(context.url, in: scene) else { return }
        TransferOpener.open(context.url, in: scene)
    }
}

@MainActor
enum ApelinLinkRouter {
    @discardableResult
    static func open(_ url: URL, in scene: UIWindowScene?) -> Bool {
        guard let link = ApelinLink(url: url) else { return false }
        let scenes = ([scene] + UIApplication.shared.connectedScenes.map { $0 as? UIWindowScene }).compactMap(\.self)
        scenes.lazy.flatMap(\.windows).compactMap { $0.rootViewController as? RootInterfaceController }.first?.open(link)
        return true
    }
}
