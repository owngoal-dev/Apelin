import AlertController
import ApelinCore
import ApelinProtocol
import UIKit

/// Shared task-event following, progress-card streaming, and environment list/detail helpers.
@MainActor
enum TaskRunner {
    static func followEvents(
        of handle: TaskHandle,
        onEvent: @escaping @MainActor (TaskEvent) -> Void,
        onLost: @escaping @MainActor (Error) -> Void,
    ) async {
        var cursor = EventSeq.start
        while !Task.isCancelled {
            do {
                for try await event in ApelinService.app.events(of: handle, afterSeq: cursor) {
                    cursor = event.seq
                    onEvent(event)
                }
                return
            } catch {
                if Task.isCancelled {
                    return
                }
                if let error = error as? ApelinError, error.code.endsTaskFollowing {
                    onLost(error); return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    static func runEnvironmentTask<Value, Result>(
        title: String, message: String, work: EnvironmentTaskProgress.Work, cancellable: Bool,
        from presenter: UIViewController,
        start: @escaping @MainActor () async throws -> TaskHandle,
        status: @escaping @MainActor (EnvironmentTaskProgress) -> ProgressCard.Status? = {
            ProgressCard.Status(subtitle: $0.stage.map(EnvironmentTaskProgress.activeTitle(of:)) ?? "", fraction: $0.fraction)
        },
        onEvent: @escaping @MainActor (TaskEvent, inout Value?) -> Void = { _, _ in },
        finish: @escaping @MainActor (EnvironmentTaskProgress, Value?) throws -> Result,
    ) async throws -> Result {
        try await ProgressCard.run(title: title, message: message, cancellable: cancellable, from: presenter) { update in
            let handle = try await start()
            var progress = EnvironmentTaskProgress(work: work)
            var value: Value?
            try await withTaskCancellationHandler {
                for try await event in ApelinService.app.events(of: handle) {
                    progress.apply(event)
                    onEvent(event, &value)
                    status(progress).map(update)
                }
            } onCancel: {
                if cancellable {
                    Task { try? await ApelinService.app.environmentCancel(taskID: handle.taskID) }
                }
            }
            try Task.checkCancellation()
            return try finish(progress, value)
        }
    }

    static func runProviderProgress<T>(
        title: String.LocalizationValue, message: String.LocalizationValue = "",
        from presenter: UIViewController, cancel: (@MainActor () async -> Void)? = nil,
        operation: @escaping @MainActor () async throws -> T,
    ) async throws -> T {
        if let cancel {
            return try await ProgressCard.run(title: String(localized: title), message: String(localized: message), cancellable: true, from: presenter) { _ in
                try await withTaskCancellationHandler { try await operation() } onCancel: { Task { @MainActor in await cancel() } }
            }
        }
        let indicator = AlertProgressIndicatorViewController(title: title, message: message)
        await withCheckedContinuation { c in presenter.present(indicator, animated: true) { c.resume() } }
        let result = await Task { try await operation() }.result
        await withCheckedContinuation { c in indicator.progressContext.dispose { c.resume() } }
        return try result.get()
    }

    static func detailMenuItems(
        path: String, kind: TransferKind, id: String, name: String, from presenter: UIViewController,
        anchor: @escaping () -> UIBarButtonItem, onRemove: @escaping () -> Void,
    ) -> [UIMenuElement] {
        [
            UIAction(title: String(localized: "Show in Fila"), image: UIImage(systemName: "folder")) { [weak presenter] _ in presenter?.revealInFila(path: path) },
            UIAction(title: String(localized: "Export…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak presenter] _ in
                guard let presenter else { return }
                TransferExporter.confirmAndExport(kind: kind, id: id, name: name, from: presenter, anchor: anchor())
            },
            UIAction(title: String(localized: "Remove"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in onRemove() },
        ]
    }
}

/// Shared base for `ToolchainController` and `SDKListController`.
class EnvironmentListController: FormTableController {
    var loader: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        tableView.backgroundView = LoadingView()
        installRefresh { [weak self] in self?.reloadItems() }
        NotificationCenter.default.addObserver(self, selector: #selector(environmentDidChange), name: TransferOpener.environmentChanged, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadItems()
    }

    @objc private dynamic func environmentDidChange() {
        reloadItems()
    }

    @objc dynamic func reloadItems() {}

    @objc dynamic func showLoadError(_ error: Error) {
        refreshControl?.endRefreshing()
        apply([])
        showErrorEmptyState(ToolchainController.unavailableText(error))
    }

    static func sortByVersionDesc<T>(_ items: [T], version: (T) -> String, id: (T) -> String) -> [T] {
        items.sorted {
            let order = version($0).compare(version($1), options: .numeric)
            return order == .orderedSame ? id($0) < id($1) : order == .orderedDescending
        }
    }
}

/// Shared base for `ToolchainCatalogController` and `SDKCatalogController`.
class CatalogListController: FormTableController {
    var loader: Task<Void, Never>?
    @objc dynamic var catalogRowHeight: CGFloat {
        UITableView.automaticDimension
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        tableView.register(ColumnTableCell.self, forCellReuseIdentifier: ColumnTableCell.reuseIdentifier)
    }

    @objc dynamic func reloadDynamicType() {}

    override func tableView(_: UITableView, heightForRowAt _: IndexPath) -> CGFloat {
        catalogRowHeight
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            reloadDynamicType()
        }
    }

    func runExclusive(errorTitle: String.LocalizationValue, _ work: @escaping () async throws -> Void) {
        view.isUserInteractionEnabled = false
        Task { [weak self] in
            guard let self else { return }
            defer { view.isUserInteractionEnabled = true }
            do { try await work() } catch { presentNotice(title: errorTitle, message: error.readableMessage) }
        }
    }
}
