import ApelinProtocol
import Then
import UIKit

final class ModelProvidersController: FormTableController, UISearchResultsUpdating {
    private var accounts: [AgentAccount] = []
    @objc private dynamic var loaded = false
    @objc private dynamic var failure: Error?
    @objc private dynamic var query = ""
    private var loader: Task<Void, Never>?
    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Model Providers")
        navigationItem.backButtonDisplayMode = .minimal
        installSearch(placeholder: String(localized: "Search"), updater: self).searchBar.autocapitalizationType = .none
        if let cached = AccountCatalogCache.shared.cachedAccounts {
            accounts = cached
            loaded = true
        }
        regroup()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadAccounts()
    }

    @objc private dynamic func reloadAccounts() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let list = try await AccountCatalogCache.shared.accounts(forceRefresh: true)
                guard !Task.isCancelled, let self else { return }
                accounts = list
                failure = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                failure = error
            }
            guard let self else { return }
            loaded = true
            regroup()
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespaces)
        guard text != query else { return }
        query = text
        regroup()
    }

    @objc private dynamic func regroup() {
        if !loaded {
            apply([FormSection("status", rows: [.waiting()])]); return
        }
        if let failure, accounts.isEmpty {
            apply([FormSection("status", rows: [.value("unavailable", title: String(localized: "Model Providers Unavailable"), detail: ProviderLoginController.unavailableText(failure), style: .stacked, detailColor: .secondaryLabel)])])
            return
        }
        let shown = query.isEmpty ? accounts : accounts.filter {
            $0.provider.displayName.localizedStandardContains(query) || ($0.account ?? "").localizedStandardContains(query)
        }
        let groups: [(id: String, title: String, items: [AgentAccount])] = [
            ("signedIn", String(localized: "Signed In"), shown.filter(\.signedIn)),
            ("accounts", String(localized: "Sign In with an Account"), shown.filter { !$0.signedIn && $0.method != .apiKey }),
            ("keys", String(localized: "API Keys"), shown.filter { !$0.signedIn && $0.method == .apiKey }),
        ].filter { !$0.items.isEmpty }
        guard !groups.isEmpty else {
            apply([FormSection("status", rows: [.value("empty", title: String(localized: "No Results"), style: .plain, textColor: .secondaryLabel, centered: true)])])
            return
        }
        let footer = LinkedPackage.kwwkVersion.map { String(localized: "Credentials stay in this device’s keychain. Currently using kwwk \($0).") }
            ?? String(localized: "Credentials stay in this device’s keychain.")
        apply(groups.enumerated().map { index, group in
            FormSection(group.id, header: group.title, footer: index == groups.count - 1 ? footer : nil, rows: group.items.map { account in
                .value(
                    account.provider.rawValue, title: account.provider.displayName,
                    detail: account.signedIn ? Self.signedInLine(account) : nil,
                    style: account.signedIn ? .stacked : .plain,
                    image: account.provider.icon.map { .rendered($0, id: account.provider.rawValue) }, imageMaxSize: 29, reserveImageSize: true,
                    detailColor: .secondaryLabel, textLines: 1, detailLines: 1,
                    accessory: account.signedIn ? .none : .disclosureIndicator,
                    accessoryView: account.signedIn ? { [weak self] in
                        UIButton(type: .system).then {
                            $0.setImage(UIImage(systemName: "ellipsis"), for: .normal)
                            $0.showsMenuAsPrimaryAction = true
                            $0.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] in $0(self?.accountActions(account) ?? []) }])
                            $0.frame = CGRect(x: 0, y: 0, width: 32, height: 44)
                            $0.accessibilityLabel = String(localized: "\(account.provider.displayName) Options")
                        }
                    } : nil,
                    menu: account.signedIn ? { [weak self] in UIMenu(children: self?.accountActions(account) ?? []) } : nil,
                    onSelect: account.signedIn ? nil : { [weak self] in self?.signIn(account) },
                )
            })
        })
    }

    private static func signedInLine(_ account: AgentAccount) -> String {
        let name = account.account ?? String(localized: "Signed In")
        guard let expiresAt = account.expiresAt else { return name }
        let date = expiresAt.formatted(date: .abbreviated, time: .shortened)
        return expiresAt < Date() ? String(localized: "\(name), expired \(date)") : String(localized: "\(name), until \(date)")
    }

    private func accountActions(_ account: AgentAccount) -> [UIMenuElement] {
        [
            UIAction(title: String(localized: "Edit"), image: UIImage(systemName: account.isAPIKeyAccount ? "pencil" : "arrow.clockwise")) { [weak self] _ in self?.signIn(account) },
            UIAction(title: String(localized: "Models"), image: UIImage(systemName: "checklist")) { [weak self] _ in self?.presentPageAsFormSheet(ModelActivationController(account: account)) },
            UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Sign Out"), image: UIImage(systemName: "rectangle.portrait.and.arrow.right"), attributes: .destructive) { [weak self] _ in self?.confirmSignOut(account) },
            ]),
        ]
    }

    private func signIn(_ account: AgentAccount) {
        let page = ProviderLoginController(account: account)
        page.onFinish = { [weak self] in
            AccountCatalogCache.shared.invalidate()
            self?.reloadAccounts()
        }
        page.isModalInPresentation = true
        presentPageAsFormSheet(page)
    }

    private func confirmSignOut(_ account: AgentAccount) {
        let provider = account.provider
        let name = provider.kind == .openAICompatible ? account.account ?? provider.displayName : provider.displayName
        presentConfirmation(
            title: "Sign Out of \(name)?", message: "Agent sessions that use it stop working until you sign in again.",
            confirmTitle: "Sign Out", destructive: true,
        ) { [weak self] in
            Task { [weak self] in
                do {
                    try await ApelinService.app.agentSignOut(provider: provider)
                    EnabledModels.remove(for: provider)
                    AccountCatalogCache.shared.invalidate()
                    self?.reloadAccounts()
                } catch { self?.presentNotice(title: "Unable to Sign Out", message: error.readableMessage) }
            }
        }
    }
}
