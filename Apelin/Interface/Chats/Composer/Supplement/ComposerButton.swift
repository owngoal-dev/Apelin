import UIKit

enum ComposerButton {
    static func block(title: String, image: UIImage?, tint: UIColor = .label, border: UIColor = .label.withAlphaComponent(0.1)) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.cornerStyle = .fixed
        config.background.cornerRadius = 8
        config.background.strokeWidth = 1
        config.background.strokeColor = border
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        config.image = templateImage(image, side: 16)
        config.imagePadding = 8
        config.title = title
        config.titleLineBreakMode = .byTruncatingMiddle
        config.baseForegroundColor = tint
        config.titleTextAttributesTransformer = titleAttributes(font: .systemFont(ofSize: 14, weight: .semibold))
        let button = UIButton(configuration: config)
        button.updateConfiguration()
        return button
    }

    static func tile(title: String, icon: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.cornerStyle = .fixed
        config.background.cornerRadius = 16
        config.image = templateImage(UIImage(named: icon), side: 28)
        config.imagePlacement = .top
        config.title = title
        config.titleLineBreakMode = .byTruncatingTail
        let button = UIButton(configuration: config)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.7
        button.configurationUpdateHandler = { button in
            guard var config = button.configuration else { return }
            let font = UIFont.preferredFont(forTextStyle: .footnote)
            let labelHeight = max(32, font.lineHeight + 12)
            let topPad = (max(100, font.lineHeight + 76) - labelHeight - 28) / 2
            let labelPad = (labelHeight - font.lineHeight) / 2
            let highlighted = button.isHighlighted
            config.contentInsets = NSDirectionalEdgeInsets(top: topPad, leading: 2, bottom: labelPad, trailing: 2)
            config.imagePadding = topPad + labelPad
            config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: labelHeight, trailing: 0)
            config.background.backgroundColor = .label.withAlphaComponent(highlighted ? 0.02 : 0.05)
            config.imageColorTransformer = UIConfigurationColorTransformer { _ in .label.withAlphaComponent(highlighted ? 0.3 : 0.75) }
            config.baseForegroundColor = highlighted ? .tertiaryLabel : .secondaryLabel
            config.titleTextAttributesTransformer = titleAttributes(font: font)
            button.configuration = config
        }
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        button.updateConfiguration()
        return button
    }

    static func icon(_ iconName: String, label: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
        config.image = templateImage(UIImage(named: iconName), side: 26)
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config)
        button.accessibilityLabel = label
        button.addAction(UIAction { [weak button] _ in
            guard let button, !button.isHidden, button.alpha > 0 else { return }
            action()
        }, for: .primaryActionTriggered)
        return button
    }

    static func setIcon(_ iconName: String, on button: UIButton) {
        let image = templateImage(UIImage(named: iconName), side: 26)
        UIView.transition(with: button, duration: 0.3, options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]) {
            button.configuration?.image = image
            button.updateConfiguration()
        }
    }

    static func titleAttributes(font: UIFont) -> UIConfigurationTextAttributesTransformer {
        UIConfigurationTextAttributesTransformer {
            var out = $0
            out.font = font
            return out
        }
    }

    private static func templateImage(_ image: UIImage?, side: CGFloat) -> UIImage? {
        guard let image, image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = min(side / image.size.width, side / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }.withRenderingMode(.alwaysTemplate)
    }
}
