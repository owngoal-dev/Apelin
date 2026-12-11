// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Copied from Irisin; only app names, localization calls and flow callbacks differ.
import AlertController
import SnapKit
import Then
import UIKit

class WelcomeController: UIViewController {
    private let flow: WelcomeFlow
    @objc private dynamic var featureRows: [UIView] = []

    private static let features: [(symbol: String, title: String.LocalizationValue, detail: String.LocalizationValue)] = [
        ("text.bubble", "Describe What You Want", "Work with an agent to write and understand your code."),
        ("hammer", "Build Apps and Tweaks", "Set up a compiler and SDK, then start from a project template."),
        ("hand.raised", "Stay in Control", "Review changes, test results, and approve actions that affect your device."),
    ]

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .formSheet
        modalTransitionStyle = .coverVertical
        isModalInPresentation = true
        preferredContentSize = CGSize(width: 520, height: 620)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.tintColor = WelcomeFlow.accent

        let icon = UIImageView(image: AlertControllerConfiguration.alertImage).then {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 14
            $0.layer.cornerCurve = .continuous
            $0.layer.shadowColor = UIColor.black.cgColor
            $0.layer.shadowRadius = 4
            $0.layer.shadowOffset = .zero
            $0.layer.shadowOpacity = 0.1
            $0.clipsToBounds = true
        }
        let iconContainer = UIView()
        iconContainer.addSubview(icon)
        icon.snp.makeConstraints {
            $0.size.equalTo(64)
            $0.top.bottom.equalToSuperview().inset(64)
            $0.centerX.equalToSuperview()
            $0.leading.greaterThanOrEqualToSuperview().inset(64)
        }
        let title = String(localized: "Welcome to\nApelin")
        let titleText = NSMutableAttributedString(string: title, attributes: [.font: UIFont.systemFont(ofSize: 32, weight: .bold), .foregroundColor: UIColor.label])
        titleText.addAttribute(.foregroundColor, value: WelcomeFlow.accent, range: (title as NSString).range(of: "Apelin"))
        let titleLabel = UILabel().then {
            $0.numberOfLines = 0
            $0.attributedText = titleText
            $0.accessibilityTraits = .header
        }
        let subtitle = UILabel.styled(String(localized: "Build on your device, with an agent beside you."), color: .secondaryLabel)
        let rule = UIView().then { $0.backgroundColor = .separator }
        rule.snp.makeConstraints { $0.height.equalTo(0.75) }

        featureRows = Self.features.map { Self.featureRow(symbol: $0.symbol, title: String(localized: $0.title), detail: String(localized: $0.detail)).then { $0.alpha = 0 } }
        let spacer = UIView()
        spacer.snp.makeConstraints { $0.height.greaterThanOrEqualTo(12) }

        let stack = UIStackView.make([iconContainer, titleLabel, subtitle, rule] + featureRows + [spacer], spacing: 18).then { $0.setCustomSpacing(0, after: iconContainer) }
        let actionBar = WelcomeActionBar(title: String(localized: "Next")) { [weak self] in self?.flow.showEnvironment() }
        WelcomeFlow.installScrollPage(in: view, stack: stack, actionBar: actionBar, insets: UIEdgeInsets(top: 28, left: 24, bottom: 28, right: 24))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.view.tintColor = WelcomeFlow.accent
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !UIAccessibility.isReduceMotionEnabled else { featureRows.forEach { $0.alpha = 1 }; return }
        for (index, row) in featureRows.enumerated() {
            UIView.animate(withDuration: 0.5, delay: 0.1 * Double(index), usingSpringWithDamping: 0.9, initialSpringVelocity: 0.4, options: [.curveEaseInOut]) { row.alpha = 1 }
        }
    }

    @objc private dynamic static func featureRow(symbol: String, title: String, detail: String) -> UIView {
        let iconView = UIImageView(image: UIImage(systemName: symbol)?.applyingSymbolConfiguration(.init(pointSize: 16, weight: .medium))).then {
            $0.contentMode = .scaleAspectFit
            $0.tintColor = WelcomeFlow.accent
        }
        iconView.snp.makeConstraints { $0.size.equalTo(28) }
        let titleLabel = UILabel.styled(title, style: .headline)
        let detailLabel = UILabel.styled(detail, style: .callout, color: .secondaryLabel)
        return UIStackView.make([iconView, UIStackView.make([titleLabel, detailLabel], spacing: 4, alignment: .leading)], axis: .horizontal, spacing: 14, alignment: .top).then {
            $0.accessibilityElements = [titleLabel, detailLabel]
        }
    }
}
