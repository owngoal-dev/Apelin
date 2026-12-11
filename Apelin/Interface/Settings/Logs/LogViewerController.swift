import SnapKit
import UIKit

final class LogViewerController: UIViewController, UITableViewDelegate, UISearchResultsUpdating {
    private struct Row: Hashable, Sendable {
        let index: Int
        let line: JournalLine
    }

    private let tableView = FirstFillTableView(frame: .zero, style: .plain)
    private let file: JournalFile
    private let isCurrent: Bool
    private let pacing = ListPacing()
    private let pageTitle: String
    private var parsed: [JournalLine] = []
    private var shown: [JournalLine] = []
    private var selectedLevels = Set(JournalLevel.allCases)
    @objc private dynamic var selectedCategories: Set<String> = []
    @objc private dynamic var searchText = ""
    @objc private dynamic var hiddenPrefixCount = 0
    @objc private dynamic var lastReadLength = -1
    @objc private dynamic var tail: Timer?
    private var work: Task<Void, Never>?

    private lazy var dataSource = UITableViewDiffableDataSource<Int, Row>(tableView: tableView) { tableView, _, row in
        let cell = tableView.dequeueReusableCell(withIdentifier: "LogCell") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "LogCell")
        Self.configure(cell, with: row.line)
        return cell
    }

    init(file: JournalFile, isCurrent: Bool, title: String) {
        self.file = file
        self.isCurrent = isCurrent
        pageTitle = title
        super.init(nibName: nil, bundle: nil)
        lastReadLength = fileLength
        work = Task { [weak self] in
            let lines = await Task.detached { JournalLines.parse(Self.text(of: file, hiding: 0)) }.value
            guard let self, !Task.isCancelled else { return }
            work = nil
            parsed = lines
            if isViewLoaded {
                applyFilters(stickToBottom: true)
            }
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(file:isCurrent:title:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = pageTitle
        view.backgroundColor = .pageBackground
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .deferredMoreMenu { [weak self] in self?.menuItems() ?? [] }
        let search = installSearch(placeholder: String(localized: "Search"), updater: self)
        search.searchBar.autocapitalizationType = .none
        search.searchBar.autocorrectionType = .no

        tableView.dataSource = dataSource
        tableView.delegate = self
        tableView.estimatedRowHeight = 60
        tableView.rowHeight = UITableView.automaticDimension
        tableView.separatorStyle = .singleLine
        tableView.backgroundColor = .pageBackground
        tableView.keyboardDismissMode = .onDrag
        view.addSubview(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        if work == nil {
            applyFilters(stickToBottom: true)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard isCurrent || file.sessionID != nil else { return }
        tail?.invalidate()
        tail = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfFileGrew() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        tail?.invalidate()
        tail = nil
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text?.trimmingCharacters(in: .whitespaces) ?? ""
        guard text != searchText else { return }
        searchText = text
        applyFilters(stickToBottom: false)
    }

    @objc private dynamic func applyFilters(stickToBottom: Bool, growing: Bool = false) {
        shown = parsed.filter { line in
            selectedLevels.contains(line.level)
                && (selectedCategories.isEmpty || selectedCategories.contains(line.category))
                && (searchText.isEmpty || line.fullText.localizedCaseInsensitiveContains(searchText))
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
        snapshot.appendSections([0])
        snapshot.appendItems(shown.enumerated().map { Row(index: $0.offset, line: $0.element) })
        guard tableView.isFilled else {
            pacing.begin()
            dataSource.applyFirst(snapshot, to: tableView) {
                [weak self] in if stickToBottom {
                    self?.scrollToBottom(animated: false)
                }
            }
            return
        }
        if !growing {
            pacing.begin()
        }
        let animated = pacing.animatesChange(in: tableView)
        dataSource.applyChange(snapshot, to: tableView, animated: animated) {
            [weak self] in if stickToBottom {
                self?.scrollToBottom(animated: animated)
            }
        }
    }

    @objc private dynamic var isNearBottom: Bool {
        tableView.contentSize.height <= tableView.bounds.height
            || tableView.contentSize.height - tableView.contentOffset.y - tableView.bounds.height + tableView.adjustedContentInset.bottom < 60
    }

    @objc private dynamic func scrollToBottom(animated: Bool) {
        guard !shown.isEmpty, !tableView.isTracking, !tableView.isDecelerating else { return }
        tableView.scrollToRow(at: IndexPath(row: shown.count - 1, section: 0), at: .bottom, animated: animated)
    }

    private nonisolated static func text(of file: JournalFile, hiding count: Int) -> String {
        let parts = [file.previous, file.url].compactMap { url -> String? in
            url.flatMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) }
        }
        return String(parts.joined().dropFirst(count))
    }

    @objc private dynamic var fileLength: Int {
        (try? FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? Int) ?? -1
    }

    @objc private dynamic func reloadIfFileGrew() {
        if fileLength != lastReadLength {
            reload(growing: true)
        }
    }

    @objc private dynamic func reload(growing: Bool) {
        work?.cancel()
        work = nil
        lastReadLength = fileLength
        parsed = JournalLines.parse(Self.text(of: file, hiding: hiddenPrefixCount))
        applyFilters(stickToBottom: isNearBottom, growing: growing)
    }

    @objc private dynamic func menuItems() -> [UIMenuElement] {
        let levelMenu = UIMenu(title: String(localized: "Filter by Level"), image: UIImage(systemName: "slider.horizontal.3"), children: JournalLevel.allCases.map { level in
            UIAction(title: Self.name(of: level), state: selectedLevels.contains(level) ? .on : .off) { [weak self] _ in
                guard let self else { return }
                toggle(&selectedLevels, value: level)
            }
        })
        let categories = Set(parsed.map(\.category))
        let categoryActions: [UIAction] = categories.isEmpty ? [UIAction(title: String(localized: "No Categories"), attributes: .disabled) { _ in }] : [
            UIAction(title: String(localized: "All Categories"), state: selectedCategories.isEmpty ? .on : .off) { [weak self] _ in
                self?.selectedCategories.removeAll()
                self?.applyFilters(stickToBottom: false)
            },
        ] + categories.sorted().map { category in
            UIAction(title: category, state: selectedCategories.contains(category) ? .on : .off) { [weak self] _ in
                guard let self else { return }
                toggle(&selectedCategories, value: category)
            }
        }
        let errorsOnly = UIAction(
            title: String(localized: "Errors Only"), image: UIImage(systemName: "exclamationmark.triangle"),
            attributes: .keepsMenuPresented, state: selectedLevels == [.error, .critical] ? .on : .off,
        ) { [weak self] action in
            guard let self else { return }
            selectedLevels = selectedLevels == [.error, .critical] ? Set(JournalLevel.allCases) : [.error, .critical]
            action.state = selectedLevels == [.error, .critical] ? .on : .off
            applyFilters(stickToBottom: false)
        }
        var fileActions = [UIAction(title: String(localized: "Share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.shareLog() }]
        if isCurrent {
            fileActions.append(UIAction(title: String(localized: "Clear"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.clearLog() })
        }
        return [
            levelMenu,
            UIMenu(title: String(localized: "Filter by Category"), image: UIImage(systemName: "tag"), children: categoryActions),
            UIMenu(options: .displayInline, children: [errorsOnly]),
            UIMenu(options: .displayInline, children: fileActions),
        ]
    }

    private func toggle<T: Hashable>(_ set: inout Set<T>, value: T) {
        if !set.insert(value).inserted {
            set.remove(value)
        }
        applyFilters(stickToBottom: false)
    }

    @objc private dynamic func shareLog() {
        let text = Self.text(of: file, hiding: hiddenPrefixCount)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(file.shareName)
        let items: [Any] = (try? text.write(to: copy, atomically: true, encoding: .utf8)) != nil ? [copy] : [text]
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
        present(sheet, animated: true)
    }

    @objc private dynamic func clearLog() {
        hiddenPrefixCount = Self.text(of: file, hiding: 0).count
        reload(growing: false)
    }

    @objc dynamic func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let line = dataSource.itemIdentifier(for: indexPath)?.line else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = line.fullText },
                UIAction(title: String(localized: "Copy Message"), image: UIImage(systemName: "text.quote")) { _ in UIPasteboard.general.string = line.message },
            ])
        }
    }

    private static func name(of level: JournalLevel) -> String {
        switch level {
        case .verbose: String(localized: "Verbose")
        case .info: String(localized: "Info")
        case .warning: String(localized: "Warning")
        case .error: String(localized: "Error")
        case .critical: String(localized: "Critical")
        }
    }

    private static func configure(_ cell: UITableViewCell, with logLine: JournalLine) {
        var content = UIListContentConfiguration.subtitleCell()
        let font = UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .regular)
        content.text = logLine.message
        content.textProperties.font = font
        content.textProperties.numberOfLines = 0
        content.secondaryText = logLine.timestamp.isEmpty ? logLine.category : "\(logLine.timestamp) • \(logLine.category)"
        content.secondaryTextProperties.font = font
        content.secondaryTextProperties.numberOfLines = 1
        let (textColor, detailColor, bgColor): (UIColor, UIColor, UIColor) = switch logLine.level {
        case .verbose: (.logVerbose, .logVerboseDetail, .pageBackground)
        case .info: (.label, .secondaryLabel, .pageBackground)
        case .warning: (.logProblem, .logProblemDetail, .pageBackground)
        case .error: (.logProblem, .logProblemDetail, .logErrorBackground)
        case .critical: (.logProblem, .logProblemDetail, .logCriticalBackground)
        }
        content.textProperties.color = textColor
        content.secondaryTextProperties.color = detailColor
        cell.backgroundColor = bgColor
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = logLine.message
        cell.accessibilityValue = [name(of: logLine.level), content.secondaryText ?? ""].joined(separator: ", ")
    }
}
