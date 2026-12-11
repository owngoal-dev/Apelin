// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Table/action-bar layout copied from Irisin's WelcomeRepositoriesController.
import ApelinProtocol
import UIKit

final class WelcomeGitHubPage: WelcomeListPage {
    private lazy var repositories = DistributionRepositoryFlow(presenter: self) { [weak self] in self?.reloadAccount() }
    @objc private dynamic var login: String?
    private var linkedRepository: DistributionRepository?
    @objc private dynamic var isPreparingCreation = false
    private var loader: Task<Void, Never>?
    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "GitHub")
        next { [weak self] in self?.flow.showProject() }
        updateRows(linked: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadAccount()
    }

    @objc private dynamic func reloadAccount() {
        loader?.cancel()
        formList.dataSource.beginLoad()
        loader = Task { [weak self] in
            let settings = try? await ApelinService.app.gitSettings()
            let linked = try? await ApelinService.app.distributionRepositoryList(repositories: false).linked
            guard !Task.isCancelled, let self else { return }
            login = settings?.credentials.first { $0.host == GitHubDeviceFlow.host }?.username
            updateRows(linked: linked)
        }
    }

    private func updateRows(linked: DistributionRepository?) {
        linkedRepository = linked
        let signInTitle = String(localized: "Sign In with GitHub")
        let signInRow = FormRow.value(
            "signIn", title: signInTitle, detail: login, style: login == nil ? .plain : .stacked,
            image: .named("ProviderGitHubCopilot"), imageMaxSize: 40,
            accessory: login == nil ? .disclosureIndicator : .checkmark,
            a11y: FormAccessibility(label: signInTitle, value: login.map { String(localized: "Signed in as \($0)") }, traits: .button, isElement: true),
            onSelect: { [weak self] in
                guard let self, presentedViewController == nil else { return }
                let page = GitHubLoginController()
                page.onSignedIn = { [weak self] _ in self?.reloadAccount() }
                presentPageAsFormSheet(page)
            },
        )
        let enabled = login != nil
        let publishing: [FormRow] = if let linked {
            [.value(
                "repo", title: linked.fullName, style: .value1, accessory: .checkmark,
                a11y: FormAccessibility(label: linked.fullName, value: String(localized: "Linked"), isElement: true),
            )]
        } else {
            [
                .value(
                    "create", title: String(localized: "Create Distribution Repository…"), style: .value1,
                    textColor: enabled ? .tintColor : .tertiaryLabel, spinner: isPreparingCreation, enabled: enabled,
                    a11y: FormAccessibility(
                        label: String(localized: "Create Distribution Repository…"),
                        value: isPreparingCreation ? String(localized: "Loading…") : nil,
                        traits: enabled && !isPreparingCreation ? .button : [.button, .notEnabled], isElement: true,
                    ),
                    onSelect: { [weak self] in
                        self?.repositories.create { [weak self] loading in
                            guard let self else { return }
                            isPreparingCreation = loading
                            updateRows(linked: linkedRepository)
                        }
                    },
                ),
                .value(
                    "link", title: String(localized: "Link Distribution Repository…"), style: .value1,
                    textColor: enabled ? .label : .tertiaryLabel, accessory: .disclosureIndicator, enabled: enabled,
                    a11y: FormAccessibility(
                        label: String(localized: "Link Distribution Repository…"),
                        traits: enabled ? .button : [.button, .notEnabled], isElement: true,
                    ),
                    onSelect: { [weak self] in self?.repositories.pick() },
                ),
            ]
        }
        apply([
            Self.introSection(String(localized: "Sign in so agents can clone, pull and push your repositories on GitHub.")),
            FormSection("account", rows: [signInRow]),
            FormSection(
                "publishing", header: String(localized: "Publishing"),
                footer: String(localized: "A package repository is an APT source on GitHub Pages that your release builds are published to. You can set it up later in Settings ▸ Git."),
                rows: publishing,
            ),
        ])
    }
}
