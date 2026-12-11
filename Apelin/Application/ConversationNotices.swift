import UIKit
import UserNotifications

/// Handles banners posted by `NoticePoster`: suppresses in foreground, clears on open, routes taps.
@MainActor
final class ConversationNotices: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ConversationNotices()
    nonisolated static let linkKey = "link"
    @objc private dynamic var hasAsked = false

    @objc dynamic static func start() {
        UNUserNotificationCenter.current().delegate = shared
    }

    @objc dynamic func requestAuthorizationIfNeeded() {
        guard !hasAsked else { return }
        hasAsked = true
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    @objc dynamic func withdraw(session: String?) {
        guard let session else { return }
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered.filter { $0.request.content.threadIdentifier == session }.map(\.request.identifier)
            guard !ids.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    @objc dynamic nonisolated func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async {
            completionHandler(UIApplication.shared.applicationState == .active ? [] : [.banner, .list, .sound])
        }
    }

    @objc dynamic nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let link = response.notification.request.content.userInfo[Self.linkKey] as? String
        DispatchQueue.main.async {
            if let link, let url = URL(string: link) {
                UIApplication.shared.open(url)
            }
            completionHandler()
        }
    }
}
