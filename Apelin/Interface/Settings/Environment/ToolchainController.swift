import ApelinCore
import ApelinProtocol
import Then
import UIKit
import UniformTypeIdentifiers

final class ToolchainController: EnvironmentListController {
    private static let taskVersionsKey = "toolchainTaskVersions"

    static func remember(version: String, for handle: TaskHandle) {
        var versions = UserDefaults.standard.dictionary(forKey: taskVersionsKey) as? [String: String] ?? [:]
        versions[handle.taskID.rawValue] = version
        UserDefaults.standard.set(versions, forKey: taskVersionsKey)
    }

    private static func taskTitle(_ handle: TaskHandle) -> String {
        (UserDefaults.standard.dictionary(forKey: taskVersionsKey)?[handle.taskID.rawValue] as? String).map {
            String(localized: "Command Line Tools \($0)")
        } ?? String(localized: "Toolchain Task")
    }

    @objc dynamic static func unavailableText(_ error: Error) -> String {
        if let error = error as? ApelinError, error.code == .backendUnavailable {
            return String(localized: "Apelin’s background service is unavailable. Reinstall Apelin with your preferred package manager to restore it.")
        }
        return error.readableMessage
    }

    private var status = ToolchainStatusResponse()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Toolchains")
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "plus"), menu: UIMenu(children: [
            UIAction(title: String(localized: "From Apple…"), image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in self?.setUp() },
            UIAction(title: String(localized: "From File…"), image: UIImage(systemName: "doc")) { [weak self] _ in self?.pickFile() },
        ])).then { $0.accessibilityLabel = String(localized: "Add Toolchain") }
    }

    override dynamic func reloadItems() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let status = try await ApelinService.app.toolchainStatus()
                if !Task.isCancelled {
                    self?.show(status)
                }
            } catch {
                if !Task.isCancelled {
                    self?.showLoadError(error)
                }
            }
        }
    }

    private func show(_ status: ToolchainStatusResponse) {
        refreshControl?.endRefreshing()
        self.status = status
        var sections: [FormSection] = []
        if !status.activeTasks.isEmpty {
            sections.append(FormSection("tasks", header: String(localized: "In Progress"), rows: status.activeTasks.map { handle in
                .value("task:" + handle.taskID.rawValue, title: Self.taskTitle(handle), style: .plain, accessory: .disclosureIndicator, onSelect: { [weak self] in
                    guard let self else { return }
                    navigationController?.pushViewController(taskPage(handle), animated: true)
                })
            }))
        }
        if !status.toolchains.isEmpty {
            let sorted = Self.sortByVersionDesc(status.toolchains, version: \.version, id: \.id)
            sections.append(FormSection("installed", header: String(localized: "Installed"), rows: sorted.map { record in
                let isDefault = record.id == status.defaultID
                let lines = [isDefault ? String(localized: "Default") : nil, ToolchainDetailController.earlierSetupNote(of: record)].compactMap(\.self)
                return .value(
                    "toolchain:" + record.id, title: ToolchainDetailController.name(of: record),
                    detail: lines.isEmpty ? nil : lines.joined(separator: "\n"),
                    style: lines.isEmpty ? .plain : .stacked, detailColor: .secondaryLabel, accessory: .disclosureIndicator,
                    onSelect: { [weak self] in
                        let page = ToolchainDetailController(record: record, isDefault: isDefault)
                        page.onChange = { [weak self] in self?.reloadItems() }
                        self?.navigationController?.pushViewController(page, animated: true)
                    },
                )
            }))
        }
        tableView.backgroundView = sections.isEmpty ? EmptyStateView(
            symbolName: "hammer", title: String(localized: "No Toolchains Yet"),
            text: String(localized: "Tap “+” to download Apple’s Command Line Tools or import a toolchain from a file."),
        ) : nil
        apply(sections)
    }

    @objc private dynamic func setUp() {
        let catalog = ToolchainCatalogController(installedToolchains: status.toolchains)
        catalog.onStart = { [weak self, weak catalog] handle in
            guard let self, let navigation = navigationController else { return }
            var stack = navigation.viewControllers
            if let catalog, let index = stack.firstIndex(of: catalog) {
                stack.removeSubrange(index...)
            }
            navigation.setViewControllers(stack + [taskPage(handle)], animated: true)
        }
        navigationController?.pushViewController(catalog, animated: true)
    }

    @objc private dynamic func pickFile() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [TransferOpener.contentType(.toolchain)], asCopy: false)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func taskPage(_ handle: TaskHandle) -> EnvironmentTaskController {
        let page = EnvironmentTaskController(
            handle: handle, work: .toolchainSetup, title: Self.taskTitle(handle), doneTitle: String(localized: "Toolchain Ready"),
        )
        page.onFinish = { [weak self] in self?.reloadItems() }
        return page
    }
}

extension ToolchainController: UIDocumentPickerDelegate {
    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first {
            TransferOpener.open(url, from: self, pushingOnto: navigationController)
        }
    }
}
