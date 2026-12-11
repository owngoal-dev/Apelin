import ApelinProtocol
import SPIndicator
import UIKit

final class GitHubLoginController: LoginPageController {
    @objc dynamic var onSignedIn: ((String) -> Void)?

    private enum Step: Equatable { case starting, code(GitHubDeviceFlow.Code), saving, failed(String) }
    private var step = Step.starting
    private var flow: Task<Void, Never>?

    private let footnoteLabel = UILabel.styled(String(localized: """
    GitHub’s page asks you to authorize GitHub CLI: Apelin signs in through its app. The token is \
    kept only in this device’s keychain and used for remotes on github.com.
    """), style: .footnote, color: .secondaryLabel, alignment: .center)

    init() {
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "GitHub")
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    deinit { flow?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        footerStack.alignment = .fill
        footerStack.addArrangedSubview(footnoteLabel)
        start()
    }

    override dynamic func abandonLogin() {
        flow?.cancel()
        flow = nil
        super.abandonLogin()
    }

    @objc private dynamic func start() {
        flow?.cancel()
        resetAutoOpen()
        show(.starting)
        flow = Task { [weak self] in
            let github = GitHubDeviceFlow.live
            do {
                let code = try await github.requestCode()
                guard !Task.isCancelled else { return }
                self?.show(.code(code))
                let token = try await github.token(for: code)
                guard !Task.isCancelled else { return }
                self?.show(.saving)
                let login = try await github.login(token: token)
                try await ApelinService.app.gitCredentialSet(GitCredentialSetRequest(host: GitHubDeviceFlow.host, username: login, token: token))
                if !Task.isCancelled {
                    self?.signedIn(as: login)
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    self?.show(.failed(Self.failureText(error)))
                }
            }
        }
    }

    @objc private dynamic func signedIn(as login: String) {
        browser.close()
        SPIndicator.present(title: String(localized: "Signed In"), message: login, preset: .done, haptic: .success)
        onSignedIn?(login)
        dismissOrPop()
    }

    @objc dynamic static func failureText(_ error: Error) -> String {
        switch error as? GitHubDeviceFlow.Failure {
        case .denied: String(localized: "The sign-in was declined on GitHub.")
        case .expired: String(localized: "The code expired before it was entered.")
        case let .refused(reason): String(localized: "GitHub refused the sign-in: \(reason)")
        case .unreadable: String(localized: "GitHub’s answer could not be read.")
        case nil: ProviderLoginController.unavailableText(error)
        }
    }

    private func show(_ next: Step) {
        step = next
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        iconView.image = UIImage(named: "ProviderGitHubCopilot")
        iconView.tintColor = nil
        titleLabel.text = String(localized: "GitHub")
        subtitleLabel.text = String(localized: "Enter this code on GitHub to sign in.")
        primaryButton.isHidden = true
        body.isHidden = true
        var isFailed = false
        switch next {
        case .starting, .saving: break
        case let .code(code):
            body.isHidden = false
            body.addArrangedSubview(DeviceCodeView(code: code.userCode))
            primaryButton.isHidden = false
            setPrimary(String(localized: "Open GitHub")) { [weak self] in self?.openInBrowser(code.verificationURL, copying: code.userCode) }
            scheduleAutoOpen(
                key: code.deviceCode, page: code.verificationURL, copying: code.userCode,
                shouldOpen: { [weak self] in self?.step == next },
                open: { [weak self] url, userCode in self?.openInBrowser(url, copying: userCode) },
            )
        case let .failed(message):
            isFailed = true
            browser.close()
            iconView.image = UIImage(systemName: "exclamationmark.circle.fill")
            iconView.tintColor = .systemOrange
            titleLabel.text = String(localized: "Sign-In Failed")
            subtitleLabel.text = message
            primaryButton.isHidden = false
            setPrimary(String(localized: "Try Again")) { [weak self] in self?.start() }
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Sign-In Failed"))
        }
        navigationItem.rightBarButtonItem = isFailed ? nil : spinnerItem
    }
}
