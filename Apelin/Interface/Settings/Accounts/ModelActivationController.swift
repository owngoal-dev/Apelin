import AlertController
import ApelinProtocol
import UIKit

/// Saves one provider's enabled models only when the user confirms.
final class ModelActivationController: TableController, UISearchResultsUpdating {
    private let account: AgentAccount
    @objc private dynamic var selected: Set<String>
    @objc private dynamic var shown: [String]
    @objc private dynamic var models: [String]
    @objc private dynamic var custom: Set<String>
    @objc private dynamic var hidden: Set<String>
    // 每个模型被允许使用的思考强度，包含用户新增的原始值。
    private var reasoningEfforts: [String: [AgentReasoningEffort]]
    /// The limits each model has when the user sets none, as apelin-agent
    /// read them with the list: what an empty field shows.
    private var automaticLimits: [String: AgentModelLimits] = [:]
    private var loader: Task<Void, Never>?
    @objc private dynamic var saving = false
    private var verification: TaskHandle?
    private let search = UISearchController(searchResultsController: nil)

    init(account: AgentAccount) {
        self.account = account
        let available = account.models ?? []
        let enabled = EnabledModels.ids(for: account.provider)
        custom = Set(EnabledModels.customIDs(for: account.provider))
        hidden = account.isAPIKeyAccount ? EnabledModels.hiddenIDs(for: account.provider) : []
        reasoningEfforts = EnabledModels.reasoningEffortOverrides(for: account.provider)
        selected = account.isAPIKeyAccount ? enabled.subtracting(hidden) : enabled.intersection(available)
        models = account.isAPIKeyAccount
            ? Array(Set(available).union(custom).union(selected).subtracting(hidden)).sorted()
            : available
        shown = models
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(account:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Enable Models")
        navigationItem.largeTitleDisplayMode = .never
        let menu = usesAPIKey
            ? UIMenu(children: [UIAction(title: String(localized: "Save Without Verification")) { [weak self] _ in
                self?.save(verify: false)
            }])
            : nil
        let save = UIBarButtonItem(
            title: String(localized: "Save"),
            primaryAction: UIAction { [weak self] _ in self?.save() },
            menu: menu,
        )
        if usesAPIKey {
            let add = UIBarButtonItem(
                image: UIImage(systemName: "plus"),
                primaryAction: UIAction { [weak self] _ in self?.addCustomModel() },
            )
            add.accessibilityLabel = String(localized: "Add Custom Model")
            navigationItem.rightBarButtonItems = [save, add]
        } else {
            navigationItem.rightBarButtonItem = save
        }
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = String(localized: "Search Models")
        search.searchBar.autocapitalizationType = .none
        navigationItem.searchController = search
        definesPresentationContext = true
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "model")
        updateRows()
    }

    private struct ModelRow: Equatable {
        let id: String
        let selected: Bool
        // 行上要显示的模型思考强度。
        let efforts: [AgentReasoningEffort]
        /// The user set its context window or largest reply.
        let limited: Bool
    }

    private func efforts(for model: String) -> [AgentReasoningEffort] {
        reasoningEfforts[model] ?? account.reasoningEfforts?[model] ?? []
    }

    private lazy var dataSource = TableDataSource<Int, String, ModelRow>(
        tableView: tableView,
        identifier: { $0.id },
    ) { [weak self] table, indexPath, row in
        self?.cell(in: table, at: indexPath, row: row)
    }

    @objc private dynamic func updateRows() {
        dataSource.headerTitle = { [weak self] _ in self.map { $0.account.account ?? $0.account.provider.displayName } }
        dataSource.footerTitle = { _ in String(localized: "Choose the models to show in the chat model picker. You can change this later in Model Providers.") }
        dataSource.allowsEditing = usesAPIKey
        let rows = shown.map { model in
            ModelRow(
                id: model,
                selected: selected.contains(model),
                efforts: efforts(for: model),
                limited: usesAPIKey && ModelLimitsStore.limits(for: account.provider, model: model) != nil,
            )
        }
        dataSource.update([(0, rows)], reconfigure: true)
    }

    @objc private dynamic var usesAPIKey: Bool {
        account.isAPIKeyAccount
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard usesAPIKey, loader == nil else { return }
        dataSource.beginLoad()
        loader = Task { [weak self] in
            guard let self else { return }
            do {
                let fetched = try await ProviderProgress.run(title: "Fetching Models", from: self) {
                    try await ApelinService.app.agentModelList(
                        provider: self.account.provider,
                        limitsFor: self.custom.union(self.selected).sorted(),
                    )
                }
                automaticLimits = fetched.limits ?? [:]
                models = Array(Set(fetched.models).union(custom).union(selected).subtracting(hidden)).sorted()
                updateSearchResults(for: search)
            } catch {
                presentNotice(title: "Unable to Fetch Models", message: error.readableMessage)
            }
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        shown = models.filter { query.isEmpty || $0.localizedStandardContains(query) }
        updateRows()
    }

    private func cell(in tableView: UITableView, at indexPath: IndexPath, row: ModelRow) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "model", for: indexPath)
        let model = row.id
        var content = cell.defaultContentConfiguration()
        content.text = model
        content.textProperties.numberOfLines = 0
        cell.accessibilityTraits = row.selected ? [.button, .selected] : [.button]
        guard usesAPIKey else {
            cell.contentConfiguration = content
            cell.accessoryType = row.selected ? .checkmark : .none
            cell.accessoryView = nil
            cell.accessibilityCustomActions = nil
            return cell
        }
        // 勾选图标在行首，行尾按钮同时打开思考强度和 Token 上限设置。
        content.image = UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
        content.imageProperties.tintColor = row.selected ? .tintColor : .clear
        content.secondaryText = Self.summary(for: row)
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .none
        let settings = UIButton(type: .system)
        settings.setImage(UIImage(systemName: "slider.horizontal.3"), for: .normal)
        settings.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        settings.accessibilityLabel = String(localized: "Model Settings")
        settings.accessibilityValue = content.secondaryText
        settings.showsMenuAsPrimaryAction = true
        settings.menu = UIMenu(title: String(localized: "Model Settings"), children: [
            effortMenu(for: model),
            UIAction(title: String(localized: "Token Limits")) { [weak self] _ in
                self?.showLimits(of: model)
            },
        ])
        cell.accessoryView = settings
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Token Limits")) { [weak self] _ in
                self?.showLimits(of: model)
                return true
            },
        ]
        return cell
    }

    private static func summary(for row: ModelRow) -> String? {
        var pieces: [String] = []
        if !row.efforts.isEmpty {
            pieces.append(row.efforts.map(title(for:)).joined(separator: " · "))
        }
        if row.limited {
            pieces.append(String(localized: "Custom token limits"))
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }

    private static func title(for effort: AgentReasoningEffort) -> String {
        switch effort.rawValue {
        case "off": String(localized: "Off")
        case "minimal": String(localized: "Minimal")
        case "low": String(localized: "Low")
        case "medium": String(localized: "Medium")
        case "high": String(localized: "High")
        case "xhigh": String(localized: "Extra High")
        case "max": String(localized: "Maximum")
        default: effort.rawValue
        }
    }

    private func effortMenu(for model: String) -> UIMenu {
        UIMenu(title: String(localized: "Reasoning Effort"), children: CustomReasoningEfforts.options.map { effort in
            UIAction(
                title: Self.title(for: effort),
                attributes: saving ? .disabled : [],
                state: efforts(for: model).contains(effort) ? .on : .off,
            ) { [weak self] _ in
                guard let self, !saving else { return }
                var supported = Set(efforts(for: model))
                if !supported.insert(effort).inserted {
                    supported.remove(effort)
                }
                reasoningEfforts[model] = CustomReasoningEfforts.options.filter { supported.contains($0) }
                updateRows()
            }
        })
    }

    /// The page that sets `model`'s context window and largest reply.
    @objc private dynamic func showLimits(of model: String) {
        guard !saving else { return }
        let page = ModelLimitsController(provider: account.provider, model: model, automatic: automaticLimits[model])
        page.onSave = { [weak self] in self?.updateRows() }
        navigationController?.pushViewController(page, animated: true)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !saving, let model = dataSource.itemIdentifier(for: indexPath) else { return }
        if !selected.insert(model).inserted {
            selected.remove(model)
        }
        updateRows()
    }

    override func tableView(
        _: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath,
    ) -> UISwipeActionsConfiguration? {
        guard usesAPIKey, !saving, let model = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let delete = UIContextualAction(
            style: .destructive,
            title: String(localized: "Delete"),
        ) { [weak self] _, _, completion in
            guard let self, !saving, let row = shown.firstIndex(of: model) else { completion(false); return }
            selected.remove(model)
            custom.remove(model)
            hidden.insert(model)
            models.removeAll { $0 == model }
            shown.remove(at: row)
            completion(true)
            updateRows()
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    @objc private dynamic func addCustomModel() {
        let alert = AlertInputViewController(
            title: "Add Custom Model",
            message: "Enter the model ID accepted by this provider.",
            placeholder: "Model ID",
            text: "",
            doneButtonText: "Add",
        ) { [weak self] value in
            guard let self else { return }
            let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 256, !id.contains(where: \.isWhitespace) else {
                presentNotice(
                    title: "Invalid Model ID",
                    message: String(localized: "Enter a model ID without spaces or line breaks."),
                )
                return
            }
            custom.insert(id)
            hidden.remove(id)
            models = Array(Set(models + [id])).sorted()
            selected.insert(id)
            updateSearchResults(for: search)
        }
        present(alert, animated: true)
    }

    @objc private dynamic func save(verify: Bool = true) {
        guard !saving else { return }
        guard usesAPIKey && verify || account.provider == .githubCopilot,
              !selected.isEmpty
        else { finishSaving(); return }
        saving = true
        navigationController?.isModalInPresentation = true
        navigationItem.leftBarButtonItem?.isEnabled = false
        navigationItem.rightBarButtonItems?.forEach { $0.isEnabled = false }
        Task { [weak self] in
            guard let self else { return }
            defer {
                saving = false
                verification = nil
                navigationController?.isModalInPresentation = false
                navigationItem.leftBarButtonItem?.isEnabled = true
                navigationItem.rightBarButtonItems?.forEach { $0.isEnabled = true }
            }
            do {
                try await ProviderProgress.run(
                    title: usesAPIKey ? "Verifying Models" : "Enabling Models",
                    message: "Waiting for a response from each selected model…",
                    from: self,
                    cancel: { [weak self] in
                        if let handle = self?.verification {
                            try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                        }
                    },
                ) {
                    let handle = try await ApelinService.app.agentModelActivate(
                        provider: self.account.provider,
                        models: self.selected.sorted(),
                    )
                    self.verification = handle
                    if Task.isCancelled {
                        try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                        throw CancellationError()
                    }
                    for try await event in ApelinService.app.events(of: handle) {
                        guard event.kind == TaskEvent.stateKind,
                              let state = event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)),
                              state.isTerminal
                        else { continue }
                        if state == .cancelled {
                            throw CancellationError()
                        }
                        guard state == .succeeded else {
                            throw ApelinError(
                                .unavailable,
                                event.payload?["message"]?.stringValue
                                    ?? String(localized: "Model verification failed."),
                            )
                        }
                        return
                    }
                    throw ApelinError(.unavailable, String(localized: "Model verification did not finish."))
                }
                finishSaving()
            } catch {
                if !(error is CancellationError) {
                    presentNotice(title: "Unable to Verify Models", message: error.readableMessage)
                }
            }
        }
    }

    @objc private dynamic func finishSaving() {
        EnabledModels.save(
            selected,
            custom: custom,
            hidden: hidden,
            reasoningEfforts: reasoningEfforts,
            for: account.provider,
        )
        dismiss(animated: true)
    }
}
