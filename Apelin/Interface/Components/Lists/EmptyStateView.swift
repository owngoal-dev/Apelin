import SnapKit
import Then
import UIKit

private func makeStateLabel(_ text: String, style: UIFont.TextStyle = .body, color: UIColor = .secondaryLabel, lines: Int = 0, hidden: Bool = false) -> UILabel {
    UILabel().then {
        $0.text = text
        $0.font = .preferredFont(forTextStyle: style)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = color
        $0.textAlignment = .center
        $0.numberOfLines = lines
        $0.isHidden = hidden
    }
}

final class EmptyStateView: UIView {
    init(symbolName: String, title: String? = nil, text: String, showsText: Bool = true) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        let icon = UIImageView(image: UIImage(systemName: symbolName)).then {
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 36, weight: .light)
            $0.tintColor = .tertiaryLabel
            $0.contentMode = .scaleAspectFit
        }
        let heading = title.map { makeStateLabel($0, style: .headline, color: .label, lines: 1, hidden: !showsText) }
        let stack = UIStackView(arrangedSubviews: [icon, heading, makeStateLabel(text, hidden: !showsText)].compactMap(\.self)).then {
            $0.axis = .vertical
            $0.alignment = .center
            $0.spacing = 12
        }
        if let heading {
            stack.setCustomSpacing(8, after: heading)
        }
        addSubview(stack)
        stack.snp.makeConstraints { $0.center.equalToSuperview(); $0.width.lessThanOrEqualToSuperview().inset(32) }
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = [title, text].compactMap(\.self).joined(separator: ". ")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(symbolName:text:showsText:)")
    }
}

final class LoadingView: UIView {
    init() {
        super.init(frame: .zero)
        let spinner = UIActivityIndicatorView(style: .medium).then { $0.startAnimating() }
        let label = makeStateLabel(String(localized: "Connecting…"))
        let stack = UIStackView(arrangedSubviews: [spinner, label]).then {
            $0.axis = .vertical
            $0.alignment = .center
            $0.spacing = 12
        }
        addSubview(stack)
        stack.snp.makeConstraints { $0.center.equalToSuperview() }
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = label.text
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }
}
