import ApelinCore
import UIKit

final class SettingsViewController: FormTableController {
    @objc private dynamic var memorySummary: String?
    private var loader: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Settings")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = .moreMenu([
            UIAction(title: String(localized: "Open Onboarding"), image: UIImage(systemName: "hand.wave")) { [weak self] _ in self?.openOnboarding() },
            UIAction(title: String(localized: "Report a Problem"), image: UIImage(systemName: "exclamationmark.bubble")) { _ in Self.reportProblem() },
        ])
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        formDataSource.beginLoad()
        updateRows()
        loadMemorySummary()
    }

    @objc private dynamic func updateRows() {
        func link(_ id: String, _ title: String, detail: String? = nil, _ make: @escaping () -> UIViewController) -> FormRow {
            .value(id, title: title, detail: detail, accessory: .disclosureIndicator, onSelect: { [weak self] in
                self?.navigationController?.pushViewController(make(), animated: true)
            })
        }
        apply([
            FormSection("agent", header: String(localized: "Agent"), rows: [
                link("modelProviders", String(localized: "Model Providers")) { ModelProvidersController() },
                link("permissionMode", String(localized: "Permission Mode"), detail: AgentPermissions.title(for: AgentPermissions.mode)) { PermissionModeController() },
                link("devicePasscode", String(localized: "Device Passcode")) { DevicePasscodeController() },
                link("instructions", String(localized: "Custom Instructions")) { InstructionsEditorController(scope: .allChats) },
                link("memories", String(localized: "Memories"), detail: memorySummary) { MemoriesController() },
                link("skills", String(localized: "Skills")) { SkillsController() },
            ]),
            FormSection("environment", header: String(localized: "Environment"), rows: [
                link("toolchain", String(localized: "Toolchains")) { ToolchainController() },
                link("sdks", String(localized: "SDKs")) { SDKListController() },
                link("templates", String(localized: "Templates")) { TemplatesController() },
            ]),
            FormSection(
                "git",
                footer: String(localized: "The author of your commits, your GitHub account, and the package repository your releases are published to."),
                rows: [link("git", String(localized: "Git")) { GitSettingsController() }],
            ),
            FormSection("about", header: String(localized: "About"), rows: [
                .value("version", title: String(localized: "Version"), detail: Bundle.main.apelinVersion),
                link("licenses", String(localized: "Open Source Licenses")) { LicensesViewController() },
                link("logs", String(localized: "Logs")) { LogsController() },
            ]),
        ])
    }

    @objc private dynamic func loadMemorySummary() {
        loader?.cancel()
        let store = MemoryStore(root: DataFolder.app.root)
        loader = Task { [weak self] in
            let count = await Task.detached { try? store.read().records.count }.value
            guard !Task.isCancelled, let self else { return }
            memorySummary = count?.formatted()
            updateRows()
        }
    }

    @objc dynamic static func presentGit(from presenter: UIViewController) {
        let settings = SettingsViewController()
        // Git's Back button uses the title and backButtonDisplayMode configured during load.
        settings.loadViewIfNeeded()
        presenter.presentPageAsFormSheet(settings, openedAt: GitSettingsController())
    }

    @objc private dynamic func openOnboarding() {
        guard let root = view.window?.rootViewController as? RootInterfaceController else { return }
        navigationController?.dismiss(animated: true) { [weak root] in root?.presentWelcome() }
    }

    @objc private dynamic static func reportProblem() {
        guard let url = URL(string: "https://github.com/owngoal-dev/Apelin/issues/new") else { return }
        UIApplication.shared.open(url)
    }
}
