// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Copied from Irisin; only app names, localization calls, flow callbacks and the accent before iOS 26 differ.
import SnapKit
import Then
import UIKit

final class WelcomeActionBar: UIView {
    private let button = UIButton(type: .system)
    private let rule = UIView().then { $0.backgroundColor = .separator }
    @objc private dynamic var secondary: UIButton?
    @objc private dynamic var action: (() -> Void)?

    @objc dynamic var title: String {
        get { button.configuration?.title ?? "" }
        set { button.configuration?.title = newValue }
    }

    @objc(apelin_isEnabled) dynamic var isEnabled: Bool {
        get { button.isEnabled }
        set { button.isEnabled = newValue }
    }

    @objc dynamic var isSecondaryHidden = false {
        didSet {
            guard isSecondaryHidden != oldValue else { return }
            secondary?.isHidden = isSecondaryHidden
            layoutSecondary()
        }
    }

    @objc dynamic func activate() {
        action?()
    }

    init(title: String, secondaryTitle: String? = nil, action: @escaping () -> Void, secondaryAction: @escaping () -> Void = {}) {
        super.init(frame: .zero)
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
        self.action = action
        [blur, rule, button].forEach(addSubview)
        blur.snp.makeConstraints {
            $0.leading.trailing.bottom.equalToSuperview()
            $0.top.equalTo(rule.snp.top)
        }
        button.snp.makeConstraints {
            $0.top.equalTo(rule.snp.bottom).offset(24)
            $0.leading.trailing.equalToSuperview().inset(24)
            $0.height.equalTo(48)
            $0.bottom.equalTo(safeAreaLayoutGuide).inset(28)
        }
        if let secondaryTitle {
            var plain = UIButton.Configuration.plain()
            plain.baseForegroundColor = .secondaryLabel
            plain.title = secondaryTitle
            let secondary = UIButton(configuration: plain, primaryAction: UIAction { _ in secondaryAction() })
            secondary.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
            addSubview(secondary)
            self.secondary = secondary
        }
        layoutSecondary()

        button.layer.cornerRadius = 12
        button.clipsToBounds = true
        button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .large
        config.baseBackgroundColor = WelcomeFlow.accent
        config.baseForegroundColor = WelcomeFlow.accentForeground
        config.title = title
        button.configuration = config
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        nil
    }

    @objc private dynamic func layoutSecondary() {
        let shows = secondary != nil && !isSecondaryHidden
        rule.snp.remakeConstraints {
            $0.leading.trailing.equalToSuperview()
            $0.height.equalTo(0.5)
            if !shows {
                $0.top.equalToSuperview()
            }
        }
        secondary?.snp.remakeConstraints {
            guard shows else { return }
            $0.top.centerX.equalToSuperview()
            $0.bottom.equalTo(rule.snp.top).offset(-8)
        }
    }
}
