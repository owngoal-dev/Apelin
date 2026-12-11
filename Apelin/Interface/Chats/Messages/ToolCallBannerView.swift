import UIKit

/// Full-bleed banner under a running summary displaying the newest tool call and file diff counts.
final class ToolCallBannerView: UIView {
    static let height: CGFloat = 32
    private let label = UILabel()
    private let topRule = UIView()
    private let bottomRule = UIView()
    private var shown: ToolCallBanner?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.systemGray.withAlphaComponent(0.05)
        for rule in [topRule, bottomRule] {
            rule.backgroundColor = .separator
            addSubview(rule)
        }
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ banner: ToolCallBanner?, animated: Bool) {
        isHidden = banner == nil
        guard banner != shown else { return }
        let previous = shown
        shown = banner
        label.layer.removeAllAnimations()
        label.attributedText = banner.map(Self.line)
        accessibilityLabel = banner?.reason
        accessibilityValue = banner.flatMap(Self.spokenFile)
        if animated, banner != nil, previous != nil, window != nil, !UIAccessibility.isReduceMotionEnabled {
            let fadeIn = CATransition()
            fadeIn.type = .fade
            fadeIn.duration = 0.2
            label.layer.add(fadeIn, forKey: "content")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rule = 1 / max(traitCollection.displayScale, 1)
        let insets = ChatMessageRow.insets(for: bounds.width)
        topRule.frame = CGRect(x: 0, y: 0, width: bounds.width, height: rule)
        bottomRule.frame = CGRect(x: 0, y: bounds.height - rule, width: bounds.width, height: rule)
        label.frame = CGRect(x: insets.left, y: 0, width: max(0, bounds.width - insets.left - insets.right), height: bounds.height)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory, let shown {
            label.attributedText = Self.line(shown)
        }
    }

    private static func line(_ banner: ToolCallBanner) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .footnote)
        let figures = UIFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .medium)
        let result = NSMutableAttributedString()
        let append: (String, UIFont, UIColor) -> Void = { result.append(NSAttributedString(string: $0, attributes: [.font: $1, .foregroundColor: $2])) }
        if let file = banner.file {
            append(file, .systemFont(ofSize: font.pointSize, weight: .medium), .label)
            if let change = banner.change {
                append("  +\(change.added)", figures, .systemGreen)
                append(" −\(change.removed)", figures, .systemRed)
            }
            append("  ", font, .secondaryLabel)
        }
        append(banner.reason.split(whereSeparator: \.isWhitespace).joined(separator: " "), font, .secondaryLabel)
        return result
    }

    private static func spokenFile(_ banner: ToolCallBanner) -> String? {
        guard let file = banner.file else { return nil }
        var parts = [file]
        if let change = banner.change {
            parts.append(change.added == 1 ? String(localized: "1 line added") : String(localized: "\(change.added) lines added"))
            parts.append(change.removed == 1 ? String(localized: "1 line removed") : String(localized: "\(change.removed) lines removed"))
        }
        return ListFormatter.localizedString(byJoining: parts)
    }
}
