import ApelinCore
import Then
import UIKit

final class MemoriesController: FormTableController {
    private let store = MemoryStore(root: DataFolder.app.root)
    private var memories: MemorySnapshot?
    @objc private dynamic var projectNames: [String: String] = [:]
    private var loader: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Memories")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.open(nil) }).then {
            $0.accessibilityLabel = String(localized: "Add Memory")
            $0.isEnabled = false
        }
        installRefresh { [weak self] in self?.reloadMemories() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadMemories()
    }

    @objc private dynamic func reloadMemories() {
        loader?.cancel()
        formDataSource.beginLoad()
        let store = store
        loader = Task { [weak self] in
            do {
                let snapshot = try await Task.detached { try store.read() }.value
                let projects = await (try? ProjectSummary.load()) ?? []
                guard !Task.isCancelled, let self else { return }
                projectNames = Dictionary(projects.compactMap { p in p.projectID.map { ($0, p.displayTitle) } }, uniquingKeysWith: { first, _ in first })
                applySnapshot(snapshot)
                refreshControl?.endRefreshing()
                navigationItem.rightBarButtonItem?.isEnabled = true
            } catch {
                guard !Task.isCancelled, let self else { return }
                refreshControl?.endRefreshing()
                presentNotice(title: "Unable to Load Memories", message: "Pull down to try again.")
            }
        }
    }

    private func applySnapshot(_ value: MemorySnapshot) {
        memories = value
        func makeRow(_ record: MemoryRecord) -> FormRow {
            .value(
                record.id, title: record.title, detail: record.body, style: .stacked, detailLines: 2, accessory: .disclosureIndicator,
                swipe: { [weak self] in self?.deleteAction(for: record.id) },
                onSelect: { [weak self] in self?.open(record) },
            )
        }
        var sections: [FormSection] = []
        if !value.records.isEmpty {
            sections.append(FormSection(
                "allChats", header: String(localized: "All Chats"),
                footer: String(localized: "The agent remembers useful preferences and project facts. You can review or correct them here."),
                rows: value.records.filter { $0.projectID == nil }.map(makeRow),
            ))
            let projectIDs = Set(value.records.compactMap(\.projectID)).sorted { (projectNames[$0] ?? $0).localizedStandardCompare(projectNames[$1] ?? $1) == .orderedAscending }
            sections += projectIDs.map { id in
                let header = projectNames[id] ?? (id.hasPrefix("temporary:") ? String(localized: "Temporary Chat") : String(localized: "Unavailable Project"))
                return FormSection("project.\(id)", header: header, rows: value.records.filter { $0.projectID == id }.map(makeRow))
            }
        }
        apply(sections)
        tableView.backgroundView = value.records.isEmpty ? EmptyStateView(
            symbolName: "brain", title: String(localized: "No Memories Yet"), text: String(localized: "Tap “+” to add a memory."),
        ) : nil
    }

    private func open(_ record: MemoryRecord?) {
        guard let memories else { return }
        navigationController?.pushViewController(MemoryEditorController(store: store, record: record, revision: memories.revision), animated: true)
    }

    private func deleteAction(for id: String) -> UISwipeActionsConfiguration? {
        guard let memories else { return nil }
        return .destructive(String(localized: "Delete"), symbol: nil) { [weak self] complete in
            guard let self else { complete(false); return }
            let store = store
            Task { [weak self] in
                do {
                    let value = try await Task.detached { try store.delete(id: id, revision: memories.revision) }.value
                    self?.applySnapshot(value)
                    complete(true)
                } catch {
                    complete(false)
                    self?.presentMemoryError(error)
                    self?.reloadMemories()
                }
            }
        }
    }
}

extension UIViewController {
    func presentMemoryError(_ error: Error) {
        switch error as? MemoryStoreError {
        case .changed: presentNotice(title: "Memory Changed", message: "A chat or another window changed these memories. Reopen the memory to review the latest version before editing.")
        case .invalidContent: presentNotice(title: "Check This Memory", message: "Enter a title and memory text. The title must be a single line.")
        case .full: presentNotice(title: "Memory Is Full", message: "Shorten or delete an older memory before adding more.")
        default: presentNotice(title: "Unable to Save Memory", message: "Your changes weren’t saved. Try again.")
        }
    }
}
