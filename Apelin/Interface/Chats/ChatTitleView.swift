import CoreText
import Litext
import LitextAnimation
import UIKit

/// Inline navigation bar title rendered with Litext's numeric roll transition and centred to the bar.
final class ChatTitleView: UIView {
    private let label = LTXAnimatableLabel()
    @objc private(set) dynamic var title = ""
    @objc private dynamic var animatesNextChange = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        label.animator = LTXNumericTransitionAnimator()
        label.animationPolicy = LTXNumericTransitionAnimator.policy
        label.isSelectable = false
        label.backgroundColor = .clear
        addSubview(label)

        isAccessibilityElement = true
        accessibilityTraits = .header
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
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
        CGSize(width: 10000, height: ceil(Self.font.lineHeight))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let lineHeight = ceil(Self.font.lineHeight)
        label.frame = CGRect(x: 0, y: floor((bounds.height - lineHeight) / 2), width: bounds.width, height: lineHeight)
        let text = fittedText(width: bounds.width)
        let indent = leadingIndent(forTextWidth: Self.width(of: text), in: bounds.width)
        let attributed = NSAttributedString(string: text, attributes: Self.attributes(indent: indent))
        let animated = animatesNextChange
        animatesNextChange = false
        guard !attributed.isEqual(to: label.attributedText) else { return }
        label.setAttributedText(attributed, animated: animated)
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
