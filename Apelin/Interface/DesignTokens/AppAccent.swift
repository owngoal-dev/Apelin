import UIKit

/// System blue on iOS 26+ (Liquid Glass), monochrome label color before it (or with `debug.monochromeAccent`).
enum AppAccent {
    static let isMonochrome: Bool = if #available(iOS 26, *) {
        UserDefaults.standard.bool(forKey: "debug.monochromeAccent")
    } else {
        true
    }

    static let windowTint: UIColor? = isMonochrome ? .label : nil

    static func color(glass: UIColor) -> UIColor {
        isMonochrome ? .label : glass
    }

    static func foreground(glass: UIColor) -> UIColor {
        isMonochrome ? UIColor(light: .white, dark: .black) : glass
    }
}
