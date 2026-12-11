import ApelinCore
import ApelinProtocol
import UIKit

final class SDKListController: EnvironmentListController {
    @objc private dynamic var hasRows = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "SDKs")
        navigationItem.rightBarButtonItem = .icon(systemName: "plus", label: String(localized: "Add SDK")) { [weak self] in
            let page = SDKCatalogController()
            page.onImport = { self?.reloadItems() }
            self?.navigationController?.pushViewController(page, animated: true)
        }
    }

    override dynamic func reloadItems() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let local = try await ApelinService.app.sdkList()
                if !Task.isCancelled {
                    self?.show(local)
                }
            } catch {
                if !Task.isCancelled, let self, !hasRows {
                    showLoadError(error)
                }
            }
        }
    }

    private func show(_ list: SDKListResponse) {
        refreshControl?.endRefreshing()
        var sections: [FormSection] = []
        if !list.activeTasks.isEmpty {
            sections.append(FormSection("tasks", header: String(localized: "In Progress"), rows: list.activeTasks.map { handle in
                .value(
                    "task:" + handle.taskID.rawValue, title: String(localized: "SDK Import"),
                    detail: String(localized: "In progress. Tap to view."), style: .stacked, detailColor: .secondaryLabel, accessory: .disclosureIndicator,
                    onSelect: { [weak self] in
                        let page = EnvironmentTaskController(handle: handle, work: .sdkImport, title: String(localized: "Importing SDK"), doneTitle: String(localized: "SDK Imported"))
                        page.onFinish = { [weak self] in self?.reloadItems() }
                        self?.navigationController?.pushViewController(page, animated: true)
                    },
                )
            }))
        }
        if !list.sdks.isEmpty {
            let sorted = Self.sortByVersionDesc(list.sdks, version: \.version, id: \.id)
            sections.append(FormSection("installed", header: String(localized: "Installed"), rows: sorted.map { record in
                .value(
                    "sdk:" + record.id, title: SDKDetailController.displayName(of: record),
                    detail: SDKDetailController.swiftVersion(of: record).map { String(localized: "Swift \($0)") },
                    style: .stacked, detailColor: .secondaryLabel, accessory: .disclosureIndicator,
                    onSelect: { [weak self] in
                        let page = SDKDetailController(record: record)
                        page.onRemove = { [weak self] in self?.reloadItems() }
                        self?.navigationController?.pushViewController(page, animated: true)
                    },
                )
            }))
        }
        hasRows = !sections.isEmpty
        tableView.backgroundView = sections.isEmpty ? EmptyStateView(
            symbolName: "shippingbox", title: String(localized: "No SDKs Yet"), text: String(localized: "Tap “+” to download an iOS SDK."),
        ) : nil
        apply(sections)
    }
}
