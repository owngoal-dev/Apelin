import AlertController
import ApelinProtocol
import Then
import UIKit

final class ModelActivationController: FormTableController, UISearchResultsUpdating {
    private let account: AgentAccount
    @objc private dynamic var selected, custom, hidden: Set<String>
    @objc private dynamic var models: [String]
    @objc private dynamic var query = ""
    private var automaticLimits: [String: AgentModelLimits] = [:]
    private var loader: Task<Void, Never>?
    @objc private dynamic var saving = false
    private var verification: TaskHandle?
    @objc private dynamic var usesAPIKey: Bool {
        account.isAPIKeyAccount
    }

    init(account: AgentAccount) {
        self.account = account
        let available = account.models ?? []
        let enabled = EnabledModels.ids(for: account.provider)
        custom = Set(EnabledModels.customIDs(for: account.provider))
        hidden = account.isAPIKeyAccount ? EnabledModels.hiddenIDs(for: account.provider) : []
        selected = account.isAPIKeyAccount ? enabled.subtracting(hidden) : enabled.intersection(available)
        models = account.isAPIKeyAccount ? Array(Set(available).union(custom).union(selected).subtracting(hidden)).sorted() : available
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Enable Models")
        navigationItem.largeTitleDisplayMode = .never
        let saveMenu = usesAPIKey ? UIMenu(children: [UIAction(title: String(localized: "Save Without Verification")) { [weak self] _ in self?.save(verify: false) }]) : nil
        let saveItem = UIBarButtonItem(title: String(localized: "Save"), primaryAction: UIAction { [weak self] _ in self?.save() }, menu: saveMenu)
        navigationItem.rightBarButtonItems = usesAPIKey
            ? [saveItem, .icon(systemName: "plus", label: String(localized: "Add Custom Model")) { [weak self] in self?.addCustomModel() }]
            : [saveItem]
        installSearch(placeholder: String(localized: "Search Models"), updater: self).searchBar.autocapitalizationType = .none
        navigationItem.hidesSearchBarWhenScrolling = true
        updateRows()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard loader == nil else { return }
        guard usesAPIKey else { loadSignInDetails(); return }
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            guard let self else { return }
            do {
                let fetched = try await TaskRunner.runProviderProgress(title: "Fetching Models", from: self) {
                    try await ApelinService.app.agentModelList(provider: self.account.provider, limitsFor: self.custom.union(self.selected).sorted())
                }
                automaticLimits = fetched.limits ?? [:]
                models = Array(Set(fetched.models).union(custom).union(selected).subtracting(hidden)).sorted()
                updateRows()
            } catch { presentNotice(title: "Unable to Fetch Models", message: error.readableMessage) }
        }
    }

    /// The bundled models are on screen already; this adds their automatic limits and, where the account lists
    /// its models live, their thinking levels.
    @objc private dynamic func loadSignInDetails() {
        loader = Task { [weak self, provider = account.provider] in
            guard let fetched = try? await ApelinService.app.agentModelList(provider: provider), let self else { return }
            automaticLimits = fetched.limits ?? [:]
            if let efforts = fetched.reasoningEfforts {
                LiveModelLevels.save(efforts, for: provider)
            }
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        updateRows()
    }

    @objc private dynamic func updateRows() {
        let rows: [FormRow] = models.filter { query.isEmpty || $0.localizedStandardContains(query) }.map { model in
            let isSelected = selected.contains(model)
            let onSelect: () -> Void = { [weak self] in
                guard let self, !saving else { return }
                if !selected.insert(model).inserted {
                    selected.remove(model)
                }
                updateRows()
            }
            let limits = ModelLimitsStore.limits(for: account.provider, model: model)
            // Leading checkmark keeps names aligned; trailing button opens model settings (#68, #91, #121).
            return .value(
                model, title: model, detail: Self.detail(for: limits), style: .plain,
                image: .symbol(systemName: "checkmark", .semibold), tint: isSelected ? .tintColor : .clear, detailColor: .secondaryLabel, textLines: 0,
                accessoryView: { [weak self] in
                    UIButton(type: .detailDisclosure, primaryAction: UIAction { [weak self] _ in self?.showLimits(of: model) }).then {
                        $0.accessibilityLabel = String(localized: "Model Settings")
                    }
                },
                a11y: FormAccessibility(
                    traits: isSelected ? [.button, .selected] : [.button],
                    customActions: [FormA11yAction(name: String(localized: "Model Settings")) { [weak self] in self?.showLimits(of: model); return true }],
                ),
                swipe: { [weak self] in
                    guard let self, usesAPIKey, !saving else { return nil }
                    return .destructive(String(localized: "Delete")) { [weak self] done in
                        guard let self, !saving else { done(false); return }
                        selected.remove(model)
                        custom.remove(model)
                        hidden.insert(model)
                        models.removeAll { $0 == model }
                        done(true)
                        updateRows()
                    }
                },
                onSelect: onSelect,
            )
        }
        apply([FormSection(
            "models", header: account.account ?? account.provider.displayName,
            footer: String(localized: "Choose the models to show in the chat model picker. You can change this later in Model Providers."),
            rows: rows,
        )])
    }

    private static func detail(for limits: AgentModelLimits?) -> String? {
        guard let limits else { return nil }
        let hasTokenLimits = limits.contextWindow != nil || limits.maxOutputTokens != nil
        switch (hasTokenLimits, limits.reasoning, limits.images) {
        case (false, nil, nil): return nil
        case (true, nil, nil): return String(localized: "Custom token limits")
        case (false, true, nil): return String(localized: "Thinking levels on")
        case (false, false, nil): return String(localized: "Thinking levels off")
        case (false, nil, true): return String(localized: "Image input on")
        case (false, nil, false): return String(localized: "Image input off")
        default: return String(localized: "Custom model settings")
        }
    }

    @objc private dynamic func showLimits(of model: String) {
        guard !saving else { return }
        let catalogSupportsReasoning = !ComposerModelSelection.catalogEfforts(for: model, in: account).isEmpty
        let page = ModelLimitsController(
            provider: account.provider,
            model: model,
            automatic: automaticLimits[model],
            catalogSupportsReasoning: catalogSupportsReasoning,
        )
        page.onSave = { [weak self] in self?.updateRows() }
        navigationController?.pushViewController(page, animated: true)
    }

    @objc private dynamic func addCustomModel() {
        presentTextInput(title: "Add Custom Model", message: "Enter the model ID accepted by this provider.", placeholder: "Model ID", doneTitle: "Add") { [weak self] value in
            guard let self else { return }
            let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 256, !id.contains(where: \.isWhitespace) else {
                presentNotice(title: "Invalid Model ID", message: String(localized: "Enter a model ID without spaces or line breaks."))
                return
            }
            custom.insert(id)
            hidden.remove(id)
            models = Array(Set(models + [id])).sorted()
            selected.insert(id)
            updateRows()
        }
    }

    @objc private dynamic func save(verify: Bool = true) {
        guard !saving else { return }
        guard usesAPIKey && verify || account.provider == .githubCopilot, !selected.isEmpty else { finishSaving(); return }
        saving = true
        setNavigationEnabled(false)
        Task { [weak self] in
            guard let self else { return }
            defer { saving = false; verification = nil; setNavigationEnabled(true) }
            do {
                try await TaskRunner.runProviderProgress(
                    title: usesAPIKey ? "Verifying Models" : "Enabling Models",
                    message: "Waiting for a response from each selected model…", from: self,
                    cancel: {
                        [weak self] in if let handle = self?.verification {
                            try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                        }
                    },
                ) {
                    let handle = try await ApelinService.app.agentModelActivate(provider: self.account.provider, models: self.selected.sorted())
                    self.verification = handle
                    if Task.isCancelled {
                        try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                        throw CancellationError()
                    }
                    for try await event in ApelinService.app.events(of: handle) {
                        guard event.kind == TaskEvent.stateKind,
                              let state = event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), state.isTerminal
                        else { continue }
                        if state == .cancelled {
                            throw CancellationError()
                        }
                        guard state == .succeeded else {
                            throw ApelinError(.unavailable, event.payload?["message"]?.stringValue ?? String(localized: "Model verification failed."))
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

    @objc private dynamic func setNavigationEnabled(_ enabled: Bool) {
        navigationController?.isModalInPresentation = !enabled
        navigationItem.leftBarButtonItem?.isEnabled = enabled
        navigationItem.rightBarButtonItems?.forEach { $0.isEnabled = enabled }
    }

    @objc private dynamic func finishSaving() {
        EnabledModels.save(selected, custom: custom, hidden: hidden, for: account.provider)
        dismiss(animated: true)
    }
}
