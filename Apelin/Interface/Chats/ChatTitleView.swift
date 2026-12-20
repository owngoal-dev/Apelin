import CoreText
import Litext
import LitextAnimation
import UIKit

/// Inline navigation bar title rendered with Litext's numeric roll transition and centred to the bar.
/// Tapping opens the quick conversation history sheet when `onTap` is set.
final class ChatTitleView: UIView {
    private static let chevronSpacing: CGFloat = 4
    private static let chevronWidth: CGFloat = 11

    private let label = LTXAnimatableLabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)))
    @objc private(set) dynamic var title = ""
    @objc private dynamic var animatesNextChange = false
    @objc dynamic var onTap: (() -> Void)? {
        didSet {
            let interactive = onTap != nil
            chevron.isHidden = !interactive
            accessibilityTraits = interactive ? [.header, .button] : .header
            accessibilityHint = interactive ? String(localized: "Opens conversation history") : nil
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        label.animator = LTXNumericTransitionAnimator()
        label.animationPolicy = LTXNumericTransitionAnimator.policy
        label.isSelectable = false
        label.backgroundColor = .clear
        chevron.tintColor = .secondaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.isHidden = true
        [label, chevron].forEach(addSubview)

        isAccessibilityElement = true
        accessibilityTraits = .header
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
    }

    @objc private dynamic func handleTap() {
        onTap?()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    @objc dynamic func setTitle(_ title: String, animated: Bool) {
        guard title != self.title else { return }
        self.title = title
        accessibilityLabel = title
        largeContentTitle = title
        animatesNextChange = animated
        setNeedsLayout()
    }

    @objc private dynamic static var font: UIFont {
        UIFont.preferredFont(forTextStyle: .headline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: 10000, height: max(44, ceil(Self.font.lineHeight)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let lineHeight = ceil(Self.font.lineHeight)
        let extra = chevron.isHidden ? 0 : Self.chevronSpacing + Self.chevronWidth
        let textLimit = max(0, bounds.width - extra)
        let text = fittedText(width: textLimit)
        let textWidth = Self.width(of: text)
        let totalWidth = textWidth + extra
        let indent = leadingIndent(forTextWidth: totalWidth, in: bounds.width)
        let textY = floor((bounds.height - lineHeight) / 2)
        let chevronOnLeft = !chevron.isHidden && laysOutRightToLeft
        label.frame = CGRect(x: chevronOnLeft ? extra : 0, y: textY, width: textLimit, height: lineHeight)
        let attributed = NSAttributedString(string: text, attributes: Self.attributes(indent: indent))
        let animated = animatesNextChange
        animatesNextChange = false
        if !attributed.isEqual(to: label.attributedText) {
            label.setAttributedText(attributed, animated: animated)
        }
        if !chevron.isHidden {
            let chevronX = chevronOnLeft ? indent : min(bounds.width - Self.chevronWidth, indent + textWidth + Self.chevronSpacing)
            chevron.frame = CGRect(x: chevronX, y: floor((bounds.height - Self.chevronWidth) / 2), width: Self.chevronWidth, height: Self.chevronWidth)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    @objc private dynamic func fittedText(width: CGFloat) -> String {
        guard width > 0, Self.width(of: title) > width else { return Self.isolated(title) }
        let characters = Array(title)
        var low = 0, high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if Self.width(of: Self.truncated(characters, to: middle)) <= width {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return Self.truncated(characters, to: low)
    }

    private static func truncated(_ characters: [Character], to count: Int) -> String {
        isolated(String(characters.prefix(count)).trimmingCharacters(in: .whitespaces) + "…")
    }

    /// First-strong directional isolate so RTL titles lay out right-to-left inside the LTR indented line.
    @objc private dynamic static func isolated(_ text: String) -> String {
        "\u{2068}" + text + "\u{2069}"
    }

    @objc private dynamic func leadingIndent(forTextWidth textWidth: CGFloat, in width: CGFloat) -> CGFloat {
        let room = max(width - textWidth, 0)
        guard let superview, let bar = sequence(first: superview, next: \.superview).compactMap({ $0 as? UINavigationBar }).first else {
            return room / 2
        }
        let barCentre = convert(CGPoint(x: bar.bounds.midX, y: 0), from: bar).x
        return floor(min(max(barCentre - textWidth / 2, 0), room))
    }

    @objc private dynamic static func width(of text: String) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes(indent: 0)))
        return ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    @objc private dynamic static func attributes(indent: CGFloat) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.baseWritingDirection = .leftToRight
        paragraph.firstLineHeadIndent = indent
        paragraph.headIndent = indent
        paragraph.lineBreakMode = .byClipping
        return [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph]
    }
}
