import ApelinCore
import ApelinProtocol
import SnapKit
import SPIndicator
import Then
import UIKit

/// Provider sign-in page (name avoids "SignIn" for vphone VPSignInFix; supports off-device flow for #49).
final class ProviderLoginController: LoginPageController {
    @objc dynamic var onFinish: (() -> Void)?

    private let provider: AgentProvider
    private let isEditingConfiguration: Bool
    private let methods: [AgentSignInMethod]
    private var method: AgentSignInMethod
    @objc private dynamic var savedValues: [String: String] = [:]
    private var handle: TaskHandle?
    private var progress = SignInProgress()
    private var follower: Task<Void, Never>?
    @objc private dynamic var submitting = false
    @objc private dynamic var isWaitingForContinue = false
    @objc private dynamic var isPasting = false
    @objc(apelin_currentPage) private dynamic var currentPage: URL?
    private var shownStep: SignInProgress.Step?
    @objc private dynamic var keyForm: ProviderKeyFormController?

    private let pasteButton = UIButton(configuration: .gray()).then {
        $0.configuration?.cornerStyle = .large
        $0.configuration?.buttonSize = .large
        $0.configuration?.image = UIImage(systemName: "doc.on.clipboard")
        $0.configuration?.imagePadding = 8
        $0.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(scale: .medium)
        $0.configuration?.title = String(localized: "Paste Redirect Address")
        $0.configuration?.titleLineBreakMode = .byWordWrapping
        $0.snp.makeConstraints { $0.height.greaterThanOrEqualTo(52) }
    }

    init(account: AgentAccount) {
        provider = account.provider
        methods = [account.method] + (account.alternativeMethods ?? []).filter { $0 != account.method }
        isEditingConfiguration = account.signedIn && account.isAPIKeyAccount
        method = account.isAPIKeyAccount ? .apiKey : account.method
        super.init(nibName: nil, bundle: nil)
        title = account.provider.displayName
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(account:)")
    }

    deinit { follower?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        browser.onClosedByUser = { [weak self] in self?.webClosedByUser() }
        pasteButton.addAction(UIAction { [weak self] _ in self?.pasteRedirectAddress() }, for: .primaryActionTriggered)
        start()
    }

    override dynamic func abandonLogin() {
        super.abandonLogin()
        guard !progress.isFinished else { return }
        follower?.cancel()
        if let handle {
            Task { try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID) }
        }
    }

    private func switchMethod(to next: AgentSignInMethod) {
        abandonLogin()
        method = next
        view.endEditing(true)
        start()
    }

    @objc private dynamic func start() {
        follower?.cancel()
        progress = SignInProgress()
        handle = nil
        submitting = false
        isWaitingForContinue = false
        isPasting = false
        currentPage = nil
        shownStep = nil
        resetAutoOpen()
        render()
        let selectedMethod = method == methods.first ? nil : method
        let editing = isEditingConfiguration && selectedMethod != .browser && selectedMethod != .deviceCode
        follower = Task { [weak self, provider] in
            let handle: TaskHandle
            do {
                if editing {
                    let config = try await ApelinService.app.agentAPIConfiguration(provider: provider)
                    guard !Task.isCancelled else { return }
                    self?.savedValues = config.values
                }
                handle = try await ApelinService.app.agentSignIn(provider: provider, method: selectedMethod)
            } catch {
                if !Task.isCancelled {
                    self?.lose(error)
                }
                return
            }
            guard !Task.isCancelled else { try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID); return }
            self?.handle = handle
            await TaskRunner.followEvents(of: handle, onEvent: { [weak self] in self?.receive($0) }, onLost: { [weak self] in self?.lose($0) })
        }
    }

    private func receive(_ event: TaskEvent) {
        let wasFinished = progress.isFinished
        progress.apply(event)
        guard !submitting else { return }
        if progress.isFinished, !wasFinished {
            finished()
        }
        render()
    }

    @objc private dynamic func lose(_ error: Error) {
        guard !progress.isFinished else { return }
        progress.lost(Self.unavailableText(error))
        finished()
        render()
    }

    @objc dynamic static func unavailableText(_ error: Error) -> String {
        if let error = error as? ApelinError, error.code == .backendUnavailable {
            return String(localized: """
            Apelin’s background service is unavailable. Reinstall Apelin with your preferred package \
            manager to sign in.
            """)
        }
        return error.readableMessage
    }

    @objc private dynamic func finished() {
        isPasting = false
        onFinish?()
        browser.close()
        guard case .ended(.succeeded, _) = progress.step else {
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Sign-in did not finish"))
            return
        }
        view.endEditing(true)
        SPIndicator.present(title: isEditingConfiguration ? String(localized: "Configuration Updated") : String(localized: "Signed In"), preset: .done, haptic: .success)
        chooseModels()
    }

    @objc private dynamic func chooseModels() {
        guard !submitting else { return }
        submitting = true
        updatePrimary()
        Task { [weak self] in
            guard let self else { return }
            defer { submitting = false; updatePrimary() }
            do {
                let accounts = try await ApelinService.app.agentAccountList().accounts
                guard let account = accounts.first(where: { $0.provider == self.provider && $0.signedIn }),
                      let navigation = navigationController, navigation.presentingViewController != nil
                else { return }
                let page = ModelActivationController(account: account)
                page.navigationItem.leftBarButtonItem = .closeButton { [weak navigation] in navigation?.dismiss(animated: true) }
                navigation.isModalInPresentation = false
                navigation.setViewControllers([page], animated: true)
            } catch { presentNotice(title: "Models Unavailable", message: error.readableMessage) }
        }
    }

    @objc private dynamic func render() {
        let step = progress.step
        let waiting: Bool = switch step {
        case .starting: true
        case .deviceCode, .browser: !isWaitingForContinue || isPasting
        case .keys: submitting
        case .ended: false
        }
        let isKeys = if case .keys = step {
            true
        } else {
            false
        }
        let barItem: UIBarButtonItem? = waiting ? spinnerItem : (isKeys ? keyForm?.submitItem : nil)
        if navigationItem.rightBarButtonItem !== barItem {
            navigationItem.rightBarButtonItem = barItem
        }
        guard step != shownStep else { updatePrimary(); return }
        shownStep = step

        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        footerStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let form = keyForm {
            form.willMove(toParent: nil)
            form.view.removeFromSuperview()
            form.removeFromParent()
            keyForm = nil
        }
        scrollView.isHidden = false
        iconView.image = provider.icon
        iconView.tintColor = nil
        titleLabel.text = provider.displayName
        subtitleLabel.text = provider.signInSummary
        primaryButton.isHidden = false
        body.isHidden = false

        switch step {
        case .starting:
            primaryButton.isHidden = true
            body.isHidden = true
        case let .deviceCode(code, page, pageHoldsCode):
            body.addArrangedSubview(DeviceCodeView(code: code))
            addLink(to: page, finishing: step.elsewhere)
            primaryButton.isHidden = true
            autoOpen(page, copying: pageHoldsCode ? nil : code)
        case let .browser(page, _):
            addLink(to: page, finishing: step.elsewhere)
            primaryButton.isHidden = true
            autoOpen(page, copying: nil)
        case let .keys(keys):
            let form = ProviderKeyFormController(keys: keys, alternatives: methods.filter { $0 != method }, initialValues: savedValues)
            form.onSubmit = { [weak self] in self?.send($0) }
            form.onSwitchMethod = { [weak self] in self?.switchMethod(to: $0) }
            addChild(form)
            view.addSubview(form.view)
            form.view.snp.makeConstraints {
                $0.top.leading.trailing.equalTo(view.safeAreaLayoutGuide)
                $0.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
            form.didMove(toParent: self)
            keyForm = form
            form.loadViewIfNeeded()
            navigationItem.rightBarButtonItem = form.submitItem
            scrollView.isHidden = true
            updatePrimary()
            return
        case let .ended(state, message):
            body.isHidden = true
            let succeeded = state == .succeeded
            iconView.image = UIImage(systemName: succeeded ? "checkmark.circle.fill" : state == .cancelled ? "xmark.circle.fill" : "exclamationmark.circle.fill")
            iconView.tintColor = succeeded ? .systemGreen : state == .cancelled ? .secondaryLabel : .systemOrange
            titleLabel.text = succeeded
                ? (isEditingConfiguration ? String(localized: "Configuration Updated") : String(localized: "Signed In"))
                : state == .cancelled ? String(localized: "Cancelled")
                : (isEditingConfiguration ? String(localized: "Unable to Load Configuration") : String(localized: "Sign-In Failed"))
            subtitleLabel.text = message
            setPrimary(succeeded ? String(localized: "Enable Models") : String(localized: "Try Again")) { [weak self] in
                if succeeded {
                    self?.chooseModels()
                } else {
                    self?.start()
                }
            }
        }
        if case .ended(.succeeded, _) = step {} else {
            for other in methods where other != method {
                var config = UIButton.Configuration.plain()
                config.baseForegroundColor = .secondaryLabel
                config.attributedTitle = AttributedString(other.switchTitle, attributes: AttributeContainer([
                    .font: UIFont.preferredFont(forTextStyle: .footnote), .underlineStyle: NSUnderlineStyle.single.rawValue,
                ]))
                footerStack.addArrangedSubview(UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.switchMethod(to: other) }))
            }
        }
        footerStack.isHidden = footerStack.arrangedSubviews.isEmpty
        updatePrimary()
    }

    @objc private dynamic func updatePrimary() {
        keyForm?.isSubmitting = submitting
        primaryButton.isEnabled = !submitting && !isPasting
        primaryButton.configuration?.showsActivityIndicator = submitting
        pasteButton.isEnabled = !isPasting
        pasteButton.configuration?.showsActivityIndicator = isPasting
    }

    private func addLink(to page: URL, finishing elsewhere: SignInProgress.Step.Elsewhere?) {
        body.addArrangedSubview(LoginLinkView(page: page))
        guard let elsewhere else { return }
        let text = switch elsewhere {
        case .code: String(localized: "If the page does not work on this device, open this link in a browser on another device and enter the code there.")
        case .page: String(localized: "If the page does not work on this device, open this link in a browser on another device and sign in there.")
        case .redirect: String(localized: "If the page does not work on this device, open this link in a browser on another device and sign in there. That browser ends on a page it cannot open. Copy that page’s address and paste it here.")
        }
        let hint = UILabel.styled(text, style: .footnote, color: .secondaryLabel, alignment: .center)
        body.addArrangedSubview(hint)
        if elsewhere == .redirect {
            body.setCustomSpacing(16, after: hint)
            body.addArrangedSubview(pasteButton)
        }
    }

    @objc private dynamic func autoOpen(_ page: URL, copying code: String?) {
        currentPage = page
        scheduleAutoOpen(
            key: page.absoluteString, page: page, copying: code,
            shouldOpen: { [weak self] in self?.progress.isFinished == false },
            open: { [weak self] url, code in self?.openPage(url, copying: code) },
        )
    }

    @objc private dynamic func openPage(_ page: URL, copying code: String?) {
        isWaitingForContinue = false
        primaryButton.isHidden = true
        render()
        openInBrowser(page, copying: code)
    }

    @objc private dynamic func webClosedByUser() {
        guard !progress.isFinished, let page = currentPage else { return }
        isWaitingForContinue = true
        render()
        let code: String? = if case let .deviceCode(code, _, false) = progress.step {
            code
        } else {
            nil
        }
        primaryButton.isHidden = false
        setPrimary(String(localized: "Continue")) { [weak self] in self?.openPage(page, copying: code) }
    }

    @objc private dynamic func pasteRedirectAddress() {
        guard let handle, !isPasting, !progress.isFinished else { return }
        let address = (UIPasteboard.general.string ?? UIPasteboard.general.url?.absoluteString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            presentNotice(title: "Nothing to Paste", message: "Copy the address of the page the other browser ended on, then try again.")
            return
        }
        isPasting = true
        render()
        Task { [weak self] in
            do { try await ApelinService.app.agentSignInRespond(taskID: handle.taskID, fields: [.callbackURL: address]) } catch {
                guard let self, self.handle == handle else { return }
                isPasting = false
                render()
                guard !progress.isFinished else { return }
                if (error as? ApelinError)?.code == .badRequest {
                    presentNotice(title: "Address Not Accepted", message: "This is not the address the other browser ended on after sign-in. Copy the full address from its address bar and paste it again.")
                } else {
                    presentNotice(title: "Address Not Accepted", message: error.readableMessage)
                }
            }
        }
    }

    private func send(_ values: [AgentSignInField: String]) {
        guard let handle, !submitting else { return }
        submitting = true
        render()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await TaskRunner.runProviderProgress(title: "Fetching Models", from: self, cancel: {
                    try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                }) {
                    try await ApelinService.app.agentSignInRespond(taskID: handle.taskID, fields: values, verifyModel: false)
                    for try await event in ApelinService.app.events(of: handle) {
                        self.receive(event)
                        if self.progress.isFinished {
                            break
                        }
                    }
                    try Task.checkCancellation()
                }
                submitting = false
                if progress.isFinished {
                    finished()
                }
                render()
            } catch {
                submitting = false
                render()
                if !(error is CancellationError) {
                    presentNotice(title: "Check the Details", message: error.readableMessage)
                }
            }
        }
    }
}
