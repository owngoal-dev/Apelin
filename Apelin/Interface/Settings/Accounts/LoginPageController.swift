import SnapKit
import SPIndicator
import Then
import UIKit

/// Centered login scaffold shared by `ProviderLoginController` and `GitHubLoginController`.
/// Class name intentionally avoids "SignIn" (vphone VPSignInFix blocks controllers named *SignIn*).
class LoginPageController: UIViewController {
    let scrollView = UIScrollView().then {
        $0.alwaysBounceVertical = true
        $0.keyboardDismissMode = .interactive
    }

    let column = UIStackView.make(spacing: 28)
    let iconView = UIImageView().then {
        $0.contentMode = .scaleAspectFit
        $0.isAccessibilityElement = false
    }

    let titleLabel = UILabel.styled(
        font: UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold)),
        alignment: .center,
    ).then { $0.accessibilityTraits = .header }

    let subtitleLabel = UILabel.styled(style: .subheadline, color: .secondaryLabel, alignment: .center)
    let body = UIStackView.make(spacing: 12)
    let footerStack = UIStackView.make(spacing: 4, alignment: .center)

    let primaryButton = UIButton(configuration: .filled()).then {
        $0.configuration?.cornerStyle = .large
        $0.configuration?.buttonSize = .large
        $0.configuration?.imagePadding = 8
        // Fill uses tint, which is white in dark mode before iOS 26.
        $0.configuration?.baseForegroundColor = AppAccent.foreground(glass: .white)
        $0.snp.makeConstraints { $0.height.greaterThanOrEqualTo(52) }
    }

    @objc dynamic lazy var browser = SignInBrowser(anchor: view)
    @objc dynamic lazy var spinnerItem = UIBarButtonItem.spinner(label: String(localized: "Waiting"))
    @objc private dynamic var primaryAction: (() -> Void)?
    @objc private dynamic var openedKey: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.largeTitleDisplayMode = .never
        primaryButton.addAction(UIAction { [weak self] _ in self?.primaryAction?() }, for: .primaryActionTriggered)

        let header = UIStackView.make([iconView, titleLabel, subtitleLabel], spacing: 10, alignment: .center).then { $0.setCustomSpacing(18, after: iconView) }
        iconView.snp.makeConstraints { $0.size.equalTo(72) }
        titleLabel.snp.makeConstraints { $0.width.equalToSuperview() }
        subtitleLabel.snp.makeConstraints { $0.width.equalToSuperview() }

        [header, body, primaryButton, footerStack].forEach(column.addArrangedSubview)
        column.setCustomSpacing(16, after: primaryButton)

        view.addSubview(scrollView)
        scrollView.addSubview(column)
        scrollView.snp.makeConstraints {
            $0.top.leading.trailing.equalToSuperview()
            $0.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
        }
        column.snp.makeConstraints {
            $0.top.equalTo(scrollView.contentLayoutGuide).inset(40)
            $0.bottom.equalTo(scrollView.contentLayoutGuide).inset(32)
            $0.centerX.equalTo(scrollView.frameLayoutGuide)
            $0.width.lessThanOrEqualTo(420)
            $0.leading.greaterThanOrEqualTo(scrollView.frameLayoutGuide).inset(32)
            $0.trailing.lessThanOrEqualTo(scrollView.frameLayoutGuide).inset(32)
            $0.width.equalTo(scrollView.frameLayoutGuide).offset(-64).priority(.high)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                if !context.isCancelled {
                    self?.abandonLogin()
                }
            }
        } else {
            abandonLogin()
        }
    }

    @objc dynamic func abandonLogin() {
        browser.close()
    }

    @objc dynamic func resetAutoOpen() {
        openedKey = nil
    }

    @objc dynamic func setPrimary(_ title: String, action: @escaping () -> Void) {
        primaryButton.configuration?.title = title
        primaryAction = action
    }

    @objc dynamic func openInBrowser(_ page: URL, copying code: String?) {
        if let code {
            UIPasteboard.general.string = code
            SPIndicator.present(title: String(localized: "Code Copied"), preset: .done, haptic: .success)
        }
        browser.open(page)
    }

    @objc dynamic func scheduleAutoOpen(key: String, page: URL, copying code: String?, shouldOpen: @escaping () -> Bool, open: @escaping (URL, String?) -> Void) {
        guard openedKey != key else { return }
        openedKey = key
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, view.window != nil, UIApplication.shared.applicationState == .active, shouldOpen() else { return }
            open(page, code)
        }
    }
}
