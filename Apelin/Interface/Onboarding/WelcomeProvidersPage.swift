// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Table/action-bar layout copied from Irisin's WelcomeRepositoriesController.
import ApelinProtocol
import UIKit

final class WelcomeProvidersPage: WelcomeListPage {
    private let entries: [(String, AgentProvider)] = [
        (String(localized: "Claude Code"), .anthropicOAuth),
        (String(localized: "Codex"), .openAICodex),
        (String(localized: "Cursor"), .cursor),
        (String(localized: "GitHub Copilot"), .githubCopilot),
    ]
    private var accounts: [AgentAccount] = []
    private var loader: Task<Void, Never>?
    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Add a Model Provider")
        next { [weak self] in self?.flow.showGitHub() }
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadAccounts()
    }

    @objc private dynamic func updateRows() {
        let rows = entries.map { name, provider in
            let connected = accounts.contains { $0.provider == provider && $0.signedIn }
            return FormRow.value(
                provider.rawValue, title: name, style: .plain,
                image: provider.icon.map { .rendered($0, id: provider.rawValue) }, imageMaxSize: 40,
                accessory: connected ? .checkmark : .disclosureIndicator,
                a11y: FormAccessibility(label: name, value: connected ? String(localized: "Connected") : nil, isElement: true),
                onSelect: { [weak self] in self?.signIn(provider) },
            )
        }
        apply([
            Self.introSection(String(localized: "Sign in to the account the agent uses to write, build and install your tweaks.")),
            FormSection("providers", footer: String(localized: "You can add more providers later in Settings."), rows: rows),
        ])
    }

    @objc private dynamic func reloadAccounts() {
        loader?.cancel()
        formList.dataSource.beginLoad()
        loader = Task { [weak self] in
            guard let response = try? await ApelinService.app.agentAccountList(), !Task.isCancelled, let self else { return }
            accounts = response.accounts
            updateRows()
        }
    }

    private func signIn(_ provider: AgentProvider) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let accounts = try await ApelinService.app.agentAccountList().accounts
                guard let account = accounts.first(where: { $0.provider == provider }) else {
                    throw ApelinError(.unimplemented, String(localized: "This provider is not available. You can add another provider in Settings."))
                }
                guard presentedViewController == nil, view.window != nil else { return }
                if account.signedIn {
                    presentPageAsFormSheet(ModelActivationController(account: account))
                } else {
                    let page = ProviderLoginController(account: account)
                    page.onFinish = { [weak self] in self?.reloadAccounts() }
                    presentPageAsFormSheet(page)
                }
            } catch { presentNotice(title: "Provider Unavailable", message: error.readableMessage) }
        }
    }
}
