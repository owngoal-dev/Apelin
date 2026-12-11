import Foundation
import ObjectiveC
import UserNotifications

/// Posts notifications on behalf of Apelin via `UNUserNotificationCenter.initWithBundleIdentifier:` (private SPI).
struct NoticePoster: @unchecked Sendable {
    private static let appBundleIdentifier = "wiki.qaq.apelin"
    private static let linkKey = "link"
    private let center: UNUserNotificationCenter

    init?() {
        let selector = NSSelectorFromString("initWithBundleIdentifier:")
        guard let method = class_getInstanceMethod(UNUserNotificationCenter.self, selector),
              let allocated = (UNUserNotificationCenter.self as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        else { return nil }
        typealias Initializer = @convention(c) (AnyObject, Selector, NSString) -> Unmanaged<AnyObject>?
        let initialize = unsafeBitCast(method_getImplementation(method), to: Initializer.self)
        guard let center = initialize(allocated, selector, Self.appBundleIdentifier as NSString)?.takeUnretainedValue() as? UNUserNotificationCenter else {
            return nil
        }
        self.center = center
    }

    func post(_ notice: AgentNotice) {
        let content = UNMutableNotificationContent()
        content.title = Self.string(notice.title)
        if let subtitle = notice.subtitle {
            content.subtitle = Self.string(subtitle)
        }
        if let body = notice.body {
            content.body = Self.string(body)
        }
        content.threadIdentifier = notice.sessionID
        content.sound = .default
        content.userInfo = [Self.linkKey: notice.link]
        center.add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil)) { error in
            if let error {
                NSLog("apelind-session: notification \(notice.identifier) not posted: \(error)")
            }
        }
    }

    private static func string(_ text: AgentNotice.Text) -> String {
        switch text {
        case let .verbatim(value): value
        case let .key(key): NSString.localizedUserNotificationString(forKey: key, arguments: nil)
        }
    }
}

extension AgentNotices {
    init(stateDirectory: URL, sessions: URL) {
        let poster = NoticePoster()
        self.init(file: stateDirectory.appendingPathComponent("notices.json"), sessions: sessions) { poster?.post($0) }
    }
}
