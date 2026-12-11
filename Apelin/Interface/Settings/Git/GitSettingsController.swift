import ApelinProtocol
import SPIndicator
import UIKit

final class GitSettingsController: FormTableController {
    private var settings: GitSettingsResponse?
    private var linked: DistributionRepository?
    @objc private dynamic var failure: Error?
    private var loader: Task<Void, Never>?
    @objc private dynamic var isSaving = false
    @objc private dynamic var isPreparingCreation = false

    private lazy var nameField = UITextField.formField(
        placeholder: String(localized: "Name"), accessibilityLabel: String(localized: "Name"),
        contentType: .name, autocapitalization: .words, returnKey: .next,
        onChange: { [weak self] in self?.updateControls() }, onReturn: { [weak self] in self?.emailField.becomeFirstResponder() },
    )
    private lazy var emailField = UITextField.formField(
        placeholder: String(localized: "Email"), accessibilityLabel: String(localized: "Email"),
        keyboard: .emailAddress, contentType: .emailAddress, returnKey: .done,
        onChange: { [weak self] in self?.updateControls() }, onReturn: { [weak self] in self?.saveAuthor() },
    )
    @objc private dynamic lazy var nameCell = UITableViewCell.formField(nameField)
    @objc private dynamic lazy var emailCell = UITableViewCell.formField(emailField)
    private lazy var flow = DistributionRepositoryFlow(presenter: self) { [weak self] in self?.reloadSettings() }
    @objc private dynamic lazy var saveItem = UIBarButtonItem.text(String(localized: "Save")) { [weak self] in self?.saveAuthor() }

    private var gitHubAccount: GitCredentialSummary? {
        settings?.credentials.first { $0.host == GitHubDeviceFlow.host }
    }

    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Git")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = saveItem
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        updateControls()
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadSettings()
    }

    @objc private dynamic func reloadSettings() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let answer = try await ApelinService.app.gitSettings()
                let link = try? await ApelinService.app.distributionRepositoryList(repositories: false).linked
                guard !Task.isCancelled, let self else { return }
                if nameField.text ?? "" == settings?.authorName ?? "" {
                    nameField.text = answer.authorName
                }
                if emailField.text ?? "" == settings?.authorEmail ?? "" {
                    emailField.text = answer.authorEmail
                }
                settings = answer
                linked = link
                failure = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                failure = error
            }
            guard let self else { return }
            updateControls()
            updateRows()
        }
    }

    @objc private dynamic func updateRows() {
        let authorSection = FormSection(
            "author", header: String(localized: "Author"),
            footer: String(localized: "Commits in your projects carry this name and email."),
            rows: [.view("name", cell: nameCell), .view("email", cell: emailCell)],
        )
        let gitHubFooter = String(localized: "Clones, pulls and pushes to github.com use this account. Its token is kept only in this device’s keychain and never synced.")
        guard let settings else {
            let row: FormRow = failure.map {
                .value("unavailable", title: String(localized: "Git Settings Unavailable"), detail: $0.readableMessage, style: .stacked, detailColor: .secondaryLabel)
            } ?? .waiting()
            apply([authorSection, FormSection("gitHub", header: String(localized: "GitHub"), footer: gitHubFooter, rows: [row])])
            return
        }
        let gitHubRow: FormRow = if let account = gitHubAccount {
            .value("gitHub.account", title: String(localized: "Signed In"), detail: account.username, textLines: 1, detailLines: 1, swipe: { [weak self] in
                .destructive(String(localized: "Sign Out"), symbol: nil) { done in done(false); self?.confirmSignOut() }
            })
        } else {
            .action("gitHub.signIn", title: String(localized: "Sign In…")) { [weak self] in
                self?.navigationController?.pushViewController(GitHubLoginController(), animated: true)
            }
        }
        var sections = [authorSection, FormSection("gitHub", header: String(localized: "GitHub"), footer: gitHubFooter, rows: [gitHubRow])]
        if let linked {
            sections.append(FormSection(
                "published", header: String(localized: "Publishing"), footer: String(localized: "Add this address in Irisin. Tap to copy it."),
                rows: [
                    .value(
                        "repo.\(linked.fullName)", title: linked.fullName, detail: linked.sourceURL, style: .stacked, detailColor: .secondaryLabel,
                        a11y: FormAccessibility(hint: String(localized: "Copies the source address."), customActions: [
                            FormA11yAction(name: String(localized: "Open on GitHub")) { [weak self] in self?.open(linked); return true },
                            FormA11yAction(name: String(localized: "Unlink")) { [weak self] in self?.flow.confirmUnlink(linked); return true },
                        ]),
                        swipe: { [weak self] in .destructive(String(localized: "Unlink"), symbol: nil) { done in done(false); self?.flow.confirmUnlink(linked) } },
                        menu: { [weak self] in self?.repositoryMenu(linked) },
                    ) {
                        UIPasteboard.general.string = linked.sourceURL
                        SPIndicator.present(title: String(localized: "Copied"), preset: .done, haptic: .success)
                    },
                    .action("repo.card", title: String(localized: "Repository Card…")) { [weak self] in self?.showCard(of: linked) },
                    .action("repo.update", title: String(localized: "Update Repository…")) { [weak self] in self?.flow.confirmUpdate(linked) },
                ],
            ))
        } else if gitHubAccount != nil {
            sections.append(FormSection(
                "publishing", header: String(localized: "Publishing"),
                footer: String(localized: "A package repository is an APT source on GitHub Pages: “Distribute…” publishes a project’s release builds to it."),
                rows: [
                    .value(
                        "repo.create", title: String(localized: "Create Repository…"), style: .plain, textColor: .tintColor,
                        spinner: isPreparingCreation, enabled: !isPreparingCreation,
                        a11y: FormAccessibility(
                            value: isPreparingCreation ? String(localized: "Loading…") : nil,
                            traits: isPreparingCreation ? [.button, .notEnabled] : [.button],
                        ),
                        onSelect: { [weak self] in
                            self?.flow.create { [weak self] loading in
                                self?.isPreparingCreation = loading
                                self?.updateRows()
                            }
                        },
                    ),
                    .action("repo.link", title: String(localized: "Link Repository…")) { [weak self] in self?.flow.pick() },
                ],
            ))
        }
        let others = settings.credentials.filter { $0.host != GitHubDeviceFlow.host }
        if !others.isEmpty {
            sections.append(FormSection(
                "credentials", header: String(localized: "Other Hosts"), footer: String(localized: "Credentials an agent saved for other hosts."),
                rows: others.map { credential in
                    .value("cred.\(credential.host)", title: credential.host, detail: credential.username, textLines: 1, detailLines: 1, swipe: { [weak self] in
                        .destructive(String(localized: "Remove")) { done in done(false); self?.confirmRemoval(credential) }
                    })
                },
            ))
        }
        apply(sections)
    }

    private func repositoryMenu(_ repository: DistributionRepository) -> UIMenu {
        UIMenu(children: [
            UIAction(title: String(localized: "Copy Source Address"), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = repository.sourceURL },
            UIAction(title: String(localized: "Open on GitHub"), image: UIImage(systemName: "safari")) { [weak self] _ in self?.open(repository) },
            UIAction(title: String(localized: "Repository Card…"), image: UIImage(systemName: "qrcode")) { [weak self] _ in self?.showCard(of: repository) },
            UIAction(title: String(localized: "Update Repository…"), image: UIImage(systemName: "arrow.triangle.2.circlepath")) { [weak self] _ in self?.flow.confirmUpdate(repository) },
            UIAction(title: String(localized: "Unlink"), image: UIImage(systemName: "link"), attributes: .destructive) { [weak self] _ in self?.flow.confirmUnlink(repository) },
        ])
    }

    @objc private dynamic static func trimmed(_ field: UITextField) -> String {
        (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private dynamic var authorChanged: Bool {
        guard let settings else { return false }
        return Self.trimmed(nameField) != settings.authorName ?? "" || Self.trimmed(emailField) != settings.authorEmail ?? ""
    }

    @objc private dynamic func updateControls() {
        let editable = settings != nil && !isSaving
        nameField.isEnabled = editable
        emailField.isEnabled = editable
        saveItem.isEnabled = editable && authorChanged
    }

    @objc private dynamic func saveAuthor() {
        guard saveItem.isEnabled else { return }
        view.endEditing(true)
        let (name, email) = (Self.trimmed(nameField), Self.trimmed(emailField))
        isSaving = true
        updateControls()
        Task { [weak self] in
            do {
                try await ApelinService.app.gitAuthorSet(name: name.isEmpty ? nil : name, email: email.isEmpty ? nil : email)
                guard let self else { return }
                settings?.authorName = name.isEmpty ? nil : name
                settings?.authorEmail = email.isEmpty ? nil : email
                nameField.text = name
                emailField.text = email
                SPIndicator.present(title: String(localized: "Saved"), preset: .done, haptic: .success)
            } catch { self?.presentNotice(title: "Unable to Save Author", message: error.readableMessage) }
            self?.isSaving = false
            self?.updateControls()
        }
    }

    @objc private dynamic func confirmSignOut() {
        presentConfirmation(
            title: "Sign Out of GitHub?",
            message: "Clones, pulls and pushes to github.com stop working until you sign in again. The package repository stays linked.",
            confirmTitle: "Sign Out", destructive: true,
        ) { [weak self] in self?.remove(host: GitHubDeviceFlow.host) }
    }

    private func confirmRemoval(_ credential: GitCredentialSummary) {
        presentConfirmation(
            title: "Remove Credential for \(credential.host)?",
            message: "Git can no longer sign in to this host until you add a credential for it again.",
            confirmTitle: "Remove", destructive: true,
        ) { [weak self] in self?.remove(host: credential.host) }
    }

    @objc private dynamic func remove(host: String) {
        Task { [weak self] in
            do {
                try await ApelinService.app.gitCredentialRemove(host: host)
                SPIndicator.present(title: String(localized: "Removed"), preset: .done, haptic: .success)
            } catch { self?.presentNotice(title: "Unable to Remove Credential", message: error.readableMessage) }
            self?.reloadSettings()
        }
    }

    private func showCard(of repository: DistributionRepository) {
        navigationController?.pushViewController(RepositoryCardController(repository: repository), animated: true)
    }

    private func open(_ repository: DistributionRepository) {
        if let url = URL(string: repository.url) {
            UIApplication.shared.open(url)
        }
    }
}
