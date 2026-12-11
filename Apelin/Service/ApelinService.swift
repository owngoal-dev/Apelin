import ApelinCore
import ApelinProtocol
import Foundation

extension ApelinService {
    static let app = ApelinService(transport: DaemonClient.shared)
}

extension DataFolder {
    /// `~/Documents/wiki.qaq.apelin` in mobile's home, derived from the bundle path (never `NSHomeDirectory()`).
    static let app = DataFolder(home: RoothideRoot.mobileHome(for: Bundle.main.bundlePath))

    /// Pre-0.3.6 rootless container folder; nil on roothide.
    static var container: DataFolder? {
        RoothideRoot.containing(Bundle.main.bundlePath) == nil ? DataFolder(home: NSHomeDirectory()) : nil
    }
}
