import ApelinCore
import UIKit

@MainActor
enum StorageWarning {
    static let lowSpaceBytes: Int64 = 512 * 1024 * 1024
    private static var hasWarned = false

    static func checkFreeSpace(from controller: UIViewController) {
        guard isLowSpace() else { return }
        warn(title: "Storage Almost Full", message: String(localized: "Your chats keep working, but Apelin can’t save them on this device until you free up space."), from: controller)
    }

    static func saveFailed(_ error: Error, from controller: UIViewController) {
        if isLowSpace() {
            checkFreeSpace(from: controller)
        } else {
            warn(title: "Unable to Save Chats", message: String(localized: "\(error.readableMessage) Your chats keep working, and Apelin tries again with the next change."), from: controller)
        }
    }

    static func saveRecovered() {
        hasWarned = false
    }

    private static func warn(title: String.LocalizationValue, message: String, from controller: UIViewController) {
        guard !hasWarned else { return }
        hasWarned = true
        controller.topmostPresented.presentNotice(title: title, message: message)
    }

    private static func isLowSpace() -> Bool {
        let free = try? DataFolder.app.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        return free.map { $0 < lowSpaceBytes } ?? false
    }
}
