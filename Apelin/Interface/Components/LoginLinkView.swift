import SnapKit
import SPIndicator
import Then
import UIKit

/// Rounded copy-on-tap plate shared by `LoginLinkView` and `DeviceCodeView`.
class CopyPlateControl: UIControl {
    @objc dynamic var onCopy: (() -> Void)?

    init(copyText: String, copiedTitle: String, accessibilityLabel: String, accessibilityValue: String, accessibilityHint: String) {
        super.init(frame: .zero)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        addAction(UIAction { [weak self] _ in
            UIPasteboard.general.string = copyText
            SPIndicator.present(title: copiedTitle, preset: .done, haptic: .success)
            self?.onCopy?()
        }, for: .touchUpInside)
        isAccessibilityElement = true
        accessibilityTraits = .button
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.accessibilityHint = accessibilityHint
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use a designated initializer")
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }
}

final class DeviceCodeView: CopyPlateControl {
    init(code: String) {
        super.init(
            copyText: code, copiedTitle: String(localized: "Copied"), accessibilityLabel: String(localized: "Code"),
            accessibilityValue: code.map(String.init).joined(separator: " "), accessibilityHint: String(localized: "Copies the code."),
        )
        let label = UILabel().then {
            $0.attributedText = NSAttributedString(string: code, attributes: [.kern: 4, .font: UIFont.monospacedSystemFont(ofSize: 34, weight: .semibold)])
            $0.adjustsFontSizeToFitWidth = true
            $0.minimumScaleFactor = 0.5
            $0.textAlignment = .center
            $0.isUserInteractionEnabled = false
        }
        addSubview(label)
        label.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(code:)")
    }
}

final class LoginLinkView: CopyPlateControl {
    private let badge = UIView().then {
        $0.isUserInteractionEnabled = false
        $0.layer.cornerCurve = .continuous
    }

    private let statusView = UIImageView().then {
        $0.contentMode = .center
        $0.setContentHuggingPriority(.required, for: .horizontal)
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private var restoration: DispatchWorkItem?

    init(page: URL) {
        let host = page.host ?? page.absoluteString
        super.init(
            copyText: page.absoluteString, copiedTitle: String(localized: "Link Copied"),
            accessibilityLabel: String(localized: "Sign-In Link"), accessibilityValue: host, accessibilityHint: String(localized: "Copies the link."),
        )
        show(copied: false)
        onCopy = { [weak self] in self?.flashCopied() }

        let glyph = UIImageView(image: Self.symbol("link", style: .subheadline, weight: .semibold)).then { $0.contentMode = .center }
        badge.addSubview(glyph)
        glyph.snp.makeConstraints { $0.center.equalToSuperview() }
        badge.snp.makeConstraints { $0.size.equalTo(badgeSide) }
        badge.layer.cornerRadius = badgeSide / 2

        let titleLabel = UILabel().then {
            $0.text = String(localized: "Sign-In Link")
            $0.font = .preferredFont(forTextStyle: .headline)
            $0.adjustsFontForContentSizeCategory = true
            $0.numberOfLines = 0
        }
        let hostLabel = UILabel().then {
            $0.text = host
            $0.textColor = .secondaryLabel
            $0.lineBreakMode = .byTruncatingMiddle
            $0.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
            $0.adjustsFontForContentSizeCategory = true
        }
        let text = UIStackView(arrangedSubviews: [titleLabel, hostLabel]).then {
            $0.axis = .vertical
            $0.spacing = 2
        }
        let row = UIStackView(arrangedSubviews: [badge, text, statusView]).then {
            $0.alignment = .center
            $0.spacing = 12
            $0.isUserInteractionEnabled = false
        }
        addSubview(row)
        row.snp.makeConstraints { $0.edges.equalToSuperview().inset(UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 18)) }
        tintColorDidChange()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(page:)")
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        badge.backgroundColor = tintColor.withAlphaComponent(0.12)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        badge.snp.updateConstraints { $0.size.equalTo(badgeSide) }
        badge.layer.cornerRadius = badgeSide / 2
    }

    @objc private dynamic var badgeSide: CGFloat {
        min(UIFontMetrics(forTextStyle: .headline).scaledValue(for: 36), 54)
    }

    @objc private dynamic func flashCopied() {
        restoration?.cancel()
        show(copied: true, animated: true)
        let restoration = DispatchWorkItem { [weak self] in self?.show(copied: false, animated: true) }
        self.restoration = restoration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: restoration)
    }

    @objc private dynamic func show(copied: Bool, animated: Bool = false) {
        let change = { [statusView] in
            statusView.image = Self.symbol(copied ? "checkmark" : "doc.on.doc", style: .body, weight: copied ? .semibold : .regular)
            statusView.tintColor = copied ? .systemGreen : .secondaryLabel
        }
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else { change(); return }
        UIView.transition(with: statusView, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState], animations: change)
    }

    private static func symbol(_ name: String, style: UIFont.TextStyle, weight: UIImage.SymbolWeight) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(textStyle: style, scale: .medium).applying(UIImage.SymbolConfiguration(weight: weight)))
    }
}
