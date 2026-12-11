import ApelinCore
import ApelinProtocol
import UIKit
import UniformTypeIdentifiers

final class SDKCatalogController: CatalogListController {
    @objc dynamic var onImport: (() -> Void)?

    private struct Entry: Hashable {
        let sourceID, sourceURL, branch, version: String
        let installed: Bool
    }

    private struct SourceGroup {
        let id, name: String
        let problem: String?
        let entries: [Entry]
    }

    private var groups: [SourceGroup] = []
    private var cachedMetrics: (UIContentSizeCategory, ColumnTableMetrics)?

    private var metrics: ColumnTableMetrics {
        let category = traitCollection.preferredContentSizeCategory
        if let cachedMetrics, cachedMetrics.0 == category {
            return cachedMetrics.1
        }
        let metrics = ColumnTableMetrics(columns: [], category: category, trailingSymbol: true)
        cachedMetrics = (category, metrics)
        return metrics
    }

    override dynamic var catalogRowHeight: CGFloat {
        metrics.rowHeight
    }

    @objc private dynamic var inbox: URL {
        DataFolder.app.root.appendingPathComponent("inbox", isDirectory: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "iOS SDK")
        navigationItem.rightBarButtonItem = .deferredMoreMenu(label: String(localized: "Other Ways to Import")) { [weak self] in
            self?.importMenuItems() ?? []
        }
        tableView.backgroundView = LoadingView()
        reloadCatalog()
    }

    override dynamic func reloadDynamicType() {
        updateRows(changedIDs: Set(formDataSource.snapshot().itemIdentifiers))
    }

    @objc private dynamic func reloadCatalog() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let list = try await ApelinService.app.sdkList(includeSources: true, readSources: true)
                guard !Task.isCancelled else { return }
                self?.show(list)
            } catch {
                guard !Task.isCancelled, let self else { return }
                groups = []
                showErrorEmptyState(ToolchainController.unavailableText(error))
                updateRows()
            }
        }
    }

    private func show(_ list: SDKListResponse) {
        let installed = Set(list.sdks.map { $0.canonicalName.lowercased() })
        var occurrences: [String: Int] = [:]
        groups = (list.sources ?? []).filter(\.enabled).map { source in
            let key = source.url + "\u{1f}" + source.branchPrefix
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let id = key + "\u{1f}\(occurrence)"
            let entries = (source.branches ?? []).map { branch -> Entry in
                let name = branch.hasPrefix(source.branchPrefix) ? String(branch.dropFirst(source.branchPrefix.count)) : branch
                let version = name.lowercased().hasPrefix("iphoneos") ? String(name.dropFirst(8)) : name
                return Entry(sourceID: id, sourceURL: source.url, branch: branch, version: version, installed: installed.contains(name.lowercased()))
            }.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
            return SourceGroup(id: id, name: source.name, problem: source.problem, entries: entries)
        }
        tableView.backgroundView = groups.contains { !$0.entries.isEmpty || $0.problem != nil } ? nil : EmptyStateView(
            symbolName: "tray", title: String(localized: "No SDKs Yet"),
            text: String(localized: "Use “From Link…” or “From Files…” in the menu to import an SDK."),
        )
        updateRows()
    }

    @objc private dynamic func updateRows(changedIDs: Set<String> = []) {
        let sections = groups.map { group in
            FormSection(group.id, header: groups.count > 1 ? group.name : String(localized: "Version"), footer: group.problem, rows: group.entries.map { entry in
                .custom(
                    entry.sourceID + "\u{1f}" + entry.branch, reuseID: ColumnTableCell.reuseIdentifier, tag: entry,
                    selectable: !entry.installed,
                    onSelect: entry.installed ? nil : { [weak self] in self?.importSDK(.repository(url: entry.sourceURL, branch: entry.branch)) },
                ) { [weak self] cell in
                    guard let self, let cell = cell as? ColumnTableCell else { return }
                    let spoken = entry.installed ? String(localized: "iOS \(entry.version), Installed") : String(localized: "iOS \(entry.version)")
                    cell.configure(
                        name: NSAttributedString(string: entry.version), accessibilityName: spoken,
                        values: [], columns: [], metrics: metrics,
                        symbol: entry.installed ? UIImage(systemName: "checkmark") : nil, symbolTint: .secondaryLabel,
                    )
                    cell.accessibilityTraits = entry.installed ? .staticText : .button
                }
            })
        }
        apply(sections, changedIDs: changedIDs)
    }

    @objc private dynamic func importMenuItems() -> [UIMenuElement] {
        let otherSources: [UIMenuElement] = [
            UIAction(title: String(localized: "From Link…"), image: UIImage(systemName: "link")) { [weak self] _ in self?.askForLink() },
            UIAction(title: String(localized: "From Files…"), image: UIImage(systemName: "folder")) { [weak self] _ in self?.pickFile() },
        ]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path))?.filter { !$0.hasPrefix(".") }.sorted() ?? []
        guard !names.isEmpty else {
            let folder = "Documents/wiki.qaq.apelin/inbox"
            return [UIMenu(title: String(localized: "Put an SDK in \(folder), then reopen this menu."), options: .displayInline, children: otherSources)]
        }
        let items = names.map { name in
            UIAction(title: name, image: UIImage(systemName: "tray")) { [weak self] _ in self?.importSDK(.inbox(path: name)) }
        }
        return [
            UIMenu(title: String(localized: "From Inbox"), options: .displayInline, children: items),
            UIMenu(options: .displayInline, children: otherSources),
        ]
    }

    @objc private dynamic func askForLink() {
        presentTextInput(
            title: "Import from Link",
            message: "Enter an HTTPS link to a zip, tar.xz or tar.zst archive containing one iPhoneOS SDK.",
            placeholder: "https://", doneTitle: "Import",
        ) { [weak self] text in
            let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !link.isEmpty {
                self?.importSDK(.url(link))
            }
        }
    }

    @objc private dynamic func pickFile() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func importSDK(_ source: SDKSource, descriptors: [OwnedDescriptor] = []) {
        runExclusive(errorTitle: "Unable to Start Import") { [weak self] in
            let handle = try await ApelinService.app.sdkImport(source, descriptors: descriptors)
            guard let self else { return }
            let page = EnvironmentTaskController(
                handle: handle, work: .sdkImport, title: String(localized: "Importing SDK"), doneTitle: String(localized: "SDK Imported"),
            )
            page.onFinish = { [weak self] in
                self?.onImport?()
                self?.reloadCatalog()
            }
            navigationController?.pushViewController(page, animated: true)
        }
    }
}

extension SDKCatalogController: UIDocumentPickerDelegate {
    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        if TransferKind(fileName: url.lastPathComponent) != nil {
            TransferOpener.open(url, from: self, pushingOnto: navigationController)
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let target = inbox.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            do {
                try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
                if !FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.copyItem(at: url, to: target)
                }
                importSDK(.inbox(path: url.lastPathComponent))
            } catch { presentNotice(title: "Unable to Import", message: error.readableMessage) }
            return
        }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            presentNotice(title: "Unable to Import", message: String(localized: "Unable to read the file: \(reason)"))
            return
        }
        importSDK(.file(DescriptorSlot(index: 0)), descriptors: [OwnedDescriptor(adopting: descriptor)])
    }
}
