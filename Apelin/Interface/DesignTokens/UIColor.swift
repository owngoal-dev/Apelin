import UIKit

extension UIColor {
    convenience init(light: UIColor, dark: UIColor) {
        self.init { ($0.userInterfaceStyle == .dark ? dark : light).resolvedColor(with: $0) }
    }

    convenience init(hex: Int) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static let lightPage = UIColor(hex: 0xFAFAFA), darkElevated = UIColor(hex: 0x111111)
    static let panelBackground = UIColor(light: UIColor(hex: 0xF2F2F7), dark: .black)
    static let pageBackground = UIColor {
        $0.userInterfaceStyle == .dark ? ($0.userInterfaceLevel == .elevated ? darkElevated : .black) : lightPage
    }

    static let logVerbose = UIColor.systemGray
    static let logVerboseDetail = UIColor.systemGray2
    static let logProblem = UIColor.systemRed
    static let logProblemDetail = UIColor.systemRed.withAlphaComponent(0.7)
    static let logErrorBackground = UIColor.systemRed.withAlphaComponent(0.05)
    static let logCriticalBackground = UIColor.systemRed.withAlphaComponent(0.12)
}
