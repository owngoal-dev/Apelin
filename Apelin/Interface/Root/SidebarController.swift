import SnapKit
import Then
import UIKit

final class SidebarController: UIViewController, UISearchResultsUpdating, UITableViewDelegate {
    private enum Section: Hashable {
        case pinned, day(Date)
    }

    private struct SidebarRow: Equatable {
        let id: UUID
        let title: String
        let subtitle: String?
        let status: ChatRowStatusView.Status?
    }

    private static let relativeDayFormatter = DateFormatter().then {
        $0.dateStyle = .medium
        $0.timeStyle = .none
        $0.doesRelativeDateFormatting = true
        $0.formattingContext = .beginningOfSentence
    }

    private static let dayHeading = Date.FormatStyle(capitalizationContext: .beginningOfSentence)
    private static let selectionColor = UIColor(light: UIColor.black.withAlphaComponent(0.1), dark: UIColor.white.withAlphaComponent(0.1))

    var onSelect: ((ChatSummary?, _ picked: Bool) -> Void)?
    @objc dynamic var onProjectsLoaded: (() -> Void)?
    @objc dynamic var onSendPrompt: ((String) -> Void)?
    @objc private(set) dynamic var hasLoadedProjects = false
    var runtime: ChatRuntime!

    private var projects: [ProjectSummary] = []
    private let projectMonitor = ProjectCatalogMonitor()
    private var chats: [ChatSummary] = []
    @objc private dynamic var query = ""
    @objc private dynamic var selectedID: UUID?
    @objc private dynamic var showingAllChats = false {
        didSet {
            UserDefaults.standard.set(showingAllChats, forKey: "chat.showingAllChats")
            showProject()
            guard oldValue != showingAllChats else { return }
            dataSource.resetPacing()
            refresh()
        }
    }

    private var project: ProjectSummary? {
        didSet {
            UserDefaults.standard.set(project?.name, forKey: "chat.selectedProject")
            showProject()
            guard oldValue?.name != project?.name else { return }
            dataSource.resetPacing()
            refresh()
        }
    }

    @objc private dynamic lazy var projectMenuButton = UIBarButtonItem(
        image: UIImage(systemName: "folder"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] in $0(self?.projectMenu().children ?? []) }]),
    ).then {
        $0.preferredMenuElementOrder = .fixed
        $0.accessibilityLabel = String(localized: "Projects")
    }

    private let defaultEmptyView = EmptyStateView(symbolName: "bubble.left.and.bubble.right.fill", text: String(localized: "No chats yet. Tap “New Chat” to start one."), showsText: false)
    private let searchEmptyView = EmptyStateView(symbolName: "magnifyingglass", text: String(localized: "No matching conversations"), showsText: true)

    private let tableView = FirstFillTableView(frame: .zero, style: .insetGrouped).then {
        $0.backgroundColor = .panelBackground
        $0.selectionFollowsFocus = false
        $0.alwaysBounceVertical = true
        $0.register(UITableViewCell.self, forCellReuseIdentifier: "chat")
    }

    private lazy var dataSource = TableDataSource<Section, UUID, SidebarRow>(tableView: tableView, identifier: \.id) { table, indexPath, row in
        let cell = table.dequeueReusableCell(withIdentifier: "chat", for: indexPath)
        var content = UIListContentConfiguration.cell()
        content.text = row.title
        content.textProperties.numberOfLines = 1
        if let subtitle = row.subtitle {
            content.secondaryText = subtitle
            content.secondaryTextProperties.numberOfLines = 1
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
            content.secondaryTextProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        let statusView = row.status != nil ? (cell.accessoryView as? ChatRowStatusView ?? ChatRowStatusView()) : nil
        (statusView ?? cell.accessoryView as? ChatRowStatusView)?.show(row.status)
        cell.accessoryView = statusView
        cell.isAccessibilityElement = true
        cell.accessibilityValue = row.status.map { $0 == .working ? String(localized: "Working") : String(localized: "Unread") }
        cell.configurationUpdateHandler = { cell, state in
            var background = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
            background.backgroundColor = (state.isSelected || state.isHighlighted) ? Self.selectionColor : background.backgroundColor
            cell.backgroundConfiguration = background
        }
        return cell
    }.then {
        $0.allowsEditing = true
        $0.defaultRowAnimation = .fade
        $0.headerTitle = { Self.title(for: $0) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        showingAllChats = UserDefaults.standard.bool(forKey: "chat.showingAllChats")
        projectMonitor.start()
        view.backgroundColor = .panelBackground
        navigationItem.style = .editor
        navigationItem.preferredSearchBarPlacement = .stacked
        navigationItem.hidesSearchBarWhenScrolling = true
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(image: UIImage(systemName: "plus"), menu: UIMenu(children: [
                UIAction(title: String(localized: "New Chat"), image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in self?.startNewChat() },
                UIAction(title: String(localized: "New Project"), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in
                    let page = NewProjectController()
                    page.onCreate = { [weak self] project, firstPrompt in self?.openCreatedProject(project, firstPrompt: firstPrompt) }
                    self?.presentPageAsFormSheet(page)
                },
            ])).then {
                $0.preferredMenuElementOrder = .fixed
                $0.accessibilityLabel = String(localized: "New")
            },
        ]
        showProject()
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(projectsChanged), name: .apelinProjectsChanged, object: nil)
        Task { await refreshProjects() }

        var newChatConfig = UIButton.Configuration.plain()
        newChatConfig.title = String(localized: "New Chat")
        newChatConfig.image = UIImage(systemName: "square.and.pencil")
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        newChatConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        newChatConfig.imagePadding = 6
        newChatConfig.baseForegroundColor = .label
        newChatConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { $0.merging(AttributeContainer([.font: font])) }
        toolbarItems = [
            UIBarButtonItem(customView: UIButton(configuration: newChatConfig, primaryAction: UIAction { [weak self] _ in self?.startNewChat() })),
            .flexibleSpace(),
            projectMenuButton,
            UIBarButtonItem(image: UIImage(systemName: "gearshape"), primaryAction: UIAction { [weak self] _ in self?.presentPageAsFormSheet(SettingsViewController()) })
                .then { $0.accessibilityLabel = String(localized: "Settings") },
        ]
        tableView.backgroundView = defaultEmptyView
        tableView.delegate = self
        view.addSubview(tableView)
        setContentScrollView(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }
        applySnapshot(select: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard navigationItem.searchController == nil else { return }
        navigationItem.searchController = UISearchController(searchResultsController: nil).then {
            $0.searchResultsUpdater = self
            $0.obscuresBackgroundDuringPresentation = false
            $0.searchBar.placeholder = String(localized: "Search chats")
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(false, animated: animated)
    }

    func select(_ summary: ChatSummary) {
        if !showingAllChats, project?.name != summary.projectName {
            project = summary.projectName.map { name in projects.first { $0.name == name } ?? ProjectSummary(name: name, kind: .workspace) }
        }
        UserDefaults.standard.set(summary.projectName, forKey: "chat.selectedProject")
        pick(summary)
    }

    @objc dynamic func refresh() {
        let previous = Dictionary(uniqueKeysWithValues: chats.map { ($0.id, $0.isPinned) })
        chats = showingAllChats ? runtime.summaries : runtime.summaries.filter { $0.projectName == project?.name }
        guard isViewLoaded else { return }
        let pinChanged = chats.contains { chat in previous[chat.id].map { $0 != chat.isPinned } ?? false }
        applySnapshot(animatingDifferences: pinChanged ? (tableView.window != nil && !UIAccessibility.isReduceMotionEnabled) : nil)
    }

    private func switchProject(to candidate: ProjectSummary?) {
        let wasAll = showingAllChats
        showingAllChats = false
        guard wasAll || candidate?.name != project?.name else { project = candidate; return }
        project = candidate
        pick(SidebarOrder.newest(chats))
    }

    private func showAllChatsMode() {
        guard !showingAllChats else { return }
        showingAllChats = true
    }

    private func pick(_ chat: ChatSummary?, picked: Bool = false) {
        selectedID = chat?.id
        applySnapshot(select: true)
        onSelect?(chat, picked)
    }

    private func chat(at indexPath: IndexPath) -> ChatSummary? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return chats.first { $0.id == id } ?? runtime.records[id]?.summary
    }

    private func applySnapshot(select: Bool = false, animatingDifferences: Bool? = nil) {
        let projectTitles = Dictionary(projects.map { ($0.name, $0.displayTitle) }) { first, _ in first }
        let searching = !query.isEmpty
        let shown: [ChatSummary] = if searching {
            runtime.summaries.filter { chat in
                if chat.displayTitle.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    return true
                }
                if let name = chat.projectName {
                    let title = projectTitles[name] ?? name
                    if title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        return true
                    }
                }
                return runtime.searchPreview(for: chat.id).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        } else {
            chats
        }
        let showProjectSubtitle = searching || showingAllChats
        let order = SidebarOrder.sections(of: shown)
        let byID = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, $0) })
        let rows = { (ids: [UUID]) in
            ids.compactMap { byID[$0] }.map { chat in
                let subtitle: String? = showProjectSubtitle
                    ? (chat.projectName.map { projectTitles[$0] ?? $0 } ?? String(localized: "General Chat"))
                    : nil
                return SidebarRow(
                    id: chat.id,
                    title: chat.displayTitle,
                    subtitle: subtitle,
                    status: chat.isWorking ? .working : (chat.showsUnread ? .unread : nil),
                )
            }
        }
        // Keep .pinned in the snapshot so pinning animates as a move rather than a section fade.
        let sections: [(Section, [SidebarRow])] = [(.pinned, rows(order.pinned))] + order.days.map { (.day($0.start), rows($0.chats)) }
        if shown.isEmpty {
            let emptyView = searching ? searchEmptyView : defaultEmptyView
            if tableView.backgroundView !== emptyView {
                tableView.backgroundView = emptyView
            }
            emptyView.isHidden = false
        } else {
            tableView.backgroundView?.isHidden = true
        }
        dataSource.update(sections, reconfigure: true, animatingDifferences: animatingDifferences) { [weak self] in
            guard let self, select else { return }
            dataSource.select(selectedID)
        }
    }

    @objc dynamic func startNewChat(picked: Bool = true) {
        let targetProject = showingAllChats ? nil : project?.name
        let chat = runtime.newChat(project: targetProject, preferring: selectedID)
        chats = showingAllChats ? runtime.summaries : runtime.summaries.filter { $0.projectName == project?.name }
        pick(chat, picked: picked)
        if let indexPath = dataSource.indexPath(for: chat.id), tableView.indexPathsForVisibleRows?.contains(indexPath) != true {
            tableView.scrollToRow(at: indexPath, at: .none, animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }

    func delete(_ id: UUID, from origin: ChatDeletion.Origin, presenter: UIViewController? = nil) {
        guard let chat = runtime.records[id]?.summary else { return }
        guard let confirmation = ChatDeletion.confirmation(for: chat, from: origin) else { delete(id); return }
        let name = chat.displayTitle, isWorking = confirmation == .stopAndDelete
        (presenter ?? self).presentConfirmation(
            title: "Delete Conversation?",
            message: isWorking
                ? "“\(name)” is still working. It will be stopped, then deleted with its messages. This cannot be undone."
                : "“\(name)” and its messages will be deleted. This cannot be undone.",
            confirmTitle: isWorking ? "Stop and Delete" : "Delete", destructive: true,
        ) { [weak self] in self?.delete(id) }
    }

    @objc(apelin_delete:) private dynamic func delete(_ id: UUID) {
        Task {
            if runtime.records[id]?.summary.isWorking == true {
                try? await runtime.stop(id)
            }
            do {
                try await runtime.delete(id)
                if selectedID == id {
                    selectedID = nil
                    onSelect?(nil, false)
                }
                refresh()
            } catch { presentNotice(title: "Unable to Delete Chat", message: error.readableMessage) }
        }
    }

    private static func title(for section: Section) -> String {
        guard case let .day(day) = section else { return String(localized: "Pinned") }
        let now = Date(), calendar = Calendar.current
        if calendar.isDateInToday(day) || calendar.isDateInYesterday(day) {
            return relativeDayFormatter.string(from: day)
        }
        if (calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day ?? .max) < 7 {
            return day.formatted(dayHeading.weekday(.wide))
        }
        return day.formatted(calendar.isDate(day, equalTo: now, toGranularity: .year) ? dayHeading.month(.abbreviated).day() : dayHeading.year().month(.abbreviated).day())
    }

    @objc private dynamic func showProject() {
        if showingAllChats {
            title = String(localized: "All Chats")
            projectMenuButton.image = UIImage(systemName: "tray.2")
            projectMenuButton.accessibilityValue = String(localized: "All Chats")
            return
        }
        title = project?.displayTitle ?? String(localized: "Apelin")
        projectMenuButton.image = project.flatMap { ProjectIcon.menuImage(for: $0) } ?? UIImage(systemName: "folder")
        projectMenuButton.accessibilityValue = project?.displayTitle ?? String(localized: "General Chat")
    }

    @objc private dynamic func projectMenu() -> UIMenu {
        let open = showingAllChats ? nil : project?.name
        let byName = Dictionary(projects.map { ($0.name, $0) }) { first, _ in first }
        let order = ProjectMenuOrder.split(projects.map(\.name), created: byName.compactMapValues(\.created), chats: runtime.summaries, open: open)
        let unread = ChatUnread.Counts(runtime.summaries)
        let totalUnread = unread.general + unread.projects.values.reduce(0, +)
        let switchAction = { [weak self] (name: String) -> UIAction? in
            byName[name].map { candidate in
                UIAction(title: ChatUnread.menuTitle(candidate.displayTitle, unread: unread.projects[name] ?? 0), state: !((self?.showingAllChats) ?? false) && name == open ? .on : .off) { [weak self] _ in self?.switchProject(to: candidate) }
            }
        }
        var switches: [UIMenuElement] = order.top.compactMap(switchAction)
        if !order.more.isEmpty {
            switches.append(UIMenu(title: ChatUnread.menuTitle(String(localized: "More Projects"), unread: unread.total(of: order.more)), children: order.more.compactMap(switchAction)))
        }
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [
                UIAction(title: ChatUnread.menuTitle(String(localized: "All Chats"), unread: totalUnread), state: showingAllChats ? .on : .off) { [weak self] _ in self?.showAllChatsMode() },
                UIAction(title: ChatUnread.menuTitle(String(localized: "General Chat"), unread: unread.general), state: !showingAllChats && project == nil ? .on : .off) { [weak self] _ in self?.switchProject(to: nil) },
            ]),
            UIMenu(options: .displayInline, children: switches),
            UIMenu(options: .displayInline, children: [UIAction(title: String(localized: "All Projects…")) { [weak self] _ in self?.openProjectPicker() }]),
        ])
    }

    @objc private dynamic func projectsChanged() {
        Task { await refreshProjects(forceRefresh: true) }
    }

    private func refreshProjects(forceRefresh: Bool = false) async {
        do {
            projects = try await ProjectSummary.load(forceRefresh: forceRefresh)
            let deleted = await runtime.forgetDeletedProjects()
            CustomInstructionsUpkeep.removeGoneProjects()
            if let name = project?.name, deleted.contains(name) {
                if showingAllChats {
                    project = nil
                } else {
                    switchProject(to: nil)
                }
            } else if let name = project?.name, let resolved = projects.first(where: { $0.name == name }), resolved != project {
                project = resolved
            } else if let name = UserDefaults.standard.string(forKey: "chat.selectedProject"),
                      let saved = projects.first(where: { $0.name == name }), project == nil
            {
                project = saved
            }
            showProject()
            if isViewLoaded, showingAllChats || !query.isEmpty {
                applySnapshot(select: true)
            }
            if !hasLoadedProjects {
                hasLoadedProjects = true
                onProjectsLoaded?()
            }
        } catch { presentNotice(title: "Projects Unavailable", message: error.readableMessage) }
    }

    func openCreatedProject(_ project: ProjectSummary, firstPrompt: String? = nil) {
        ProjectSummary.invalidateCache()
        showingAllChats = false
        projects.removeAll { $0.name == project.name }
        projects.append(project)
        self.project = project
        startNewChat()
        if let firstPrompt {
            onSendPrompt?(firstPrompt)
        }
    }

    @objc private dynamic func openProjectPicker() {
        let picker = ProjectPickerController(projects: projects, current: showingAllChats ? nil : project?.name)
        picker.onPick = { [weak self] in self?.switchProject(to: $0) }
        picker.onCreate = { [weak self] project, firstPrompt in self?.openCreatedProject(project, firstPrompt: firstPrompt) }
        picker.onDelete = { [weak self] project in
            guard let self else { return }
            try await runtime.deleteProject(project.name)
            ProjectSummary.invalidateCache()
            projects.removeAll { $0.name == project.name }
            if self.project?.name == project.name {
                if showingAllChats {
                    self.project = nil
                } else {
                    switchProject(to: nil)
                }
            }
            showProject()
            NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
        }
        presentPageAsFormSheet(picker)
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespaces)
        guard text != query else { return }
        query = text
        dataSource.resetPacing()
        applySnapshot(select: query.isEmpty)
    }

    @objc dynamic func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        tableView.numberOfRows(inSection: section) == 0 ? .leastNormalMagnitude : UITableView.automaticDimension
    }

    @objc dynamic func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        tableView.numberOfRows(inSection: section) == 0 ? .leastNormalMagnitude : UITableView.automaticDimension
    }

    @objc dynamic func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        let picked = chat(at: indexPath)
        selectedID = picked?.id
        if let picked {
            if !showingAllChats, project?.name != picked.projectName {
                project = picked.projectName.map { name in projects.first { $0.name == name } ?? ProjectSummary(name: name, kind: .workspace) }
            }
            UserDefaults.standard.set(picked.projectName, forKey: "chat.selectedProject")
        }
        onSelect?(picked, true)
    }

    @objc dynamic func tableView(_: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        chat(at: indexPath).map { chat in
            UISwipeActionsConfiguration(actions: ChatRowAction.leadingSwipe(for: chat).map { swipeAction($0, for: chat.id) })
        }
    }

    @objc dynamic func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let chat = chat(at: indexPath) else { return UISwipeActionsConfiguration(actions: []) }
        let config = UISwipeActionsConfiguration(actions: ChatRowAction.trailingSwipe(for: chat).map { swipeAction($0, for: chat.id) })
        config.performsFirstActionWithFullSwipe = !chat.isWorking
        return config
    }

    @objc dynamic func tableView(_: UITableView, didEndEditingRowAt _: IndexPath?) {
        dataSource.select(selectedID)
    }

    @objc dynamic func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let chat = chat(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: ChatRowAction.menu(for: chat).compactMap { self?.menuAction($0, for: chat.id) })
        }
    }

    private func perform(_ action: ChatRowAction, for id: UUID) {
        switch action {
        case .pin, .unpin:
            runtime.togglePin(id)
            refresh()
        case .stop:
            Task {
                do { try await runtime.stop(id) }
                catch { presentNotice(title: "Unable to Stop", message: error.readableMessage) }
            }
        case .delete:
            delete(id, from: .sidebarRow)
        }
    }

    private func swipeAction(_ action: ChatRowAction, for id: UUID) -> UIContextualAction {
        let meta = action.meta
        let item = UIContextualAction(style: action == .delete ? .destructive : .normal, title: meta.title) { [weak self] _, _, completion in
            completion(action != .delete)
            if action == .pin || action == .unpin {
                DispatchQueue.main.async { self?.perform(action, for: id) }
            } else {
                self?.perform(action, for: id)
            }
        }
        item.image = UIImage(systemName: meta.swipeSymbol)
        if let color = meta.color {
            item.backgroundColor = color
        }
        return item
    }

    private func menuAction(_ action: ChatRowAction, for id: UUID) -> UIAction {
        let meta = action.meta
        return UIAction(title: meta.title, image: UIImage(systemName: meta.symbol), attributes: action == .delete ? .destructive : []) { [weak self] _ in
            self?.perform(action, for: id)
        }
    }
}

private extension ChatRowAction {
    var meta: (title: String, symbol: String, swipeSymbol: String, color: UIColor?) {
        switch self {
        case .pin: (String(localized: "Pin"), "pin", "pin.fill", .systemOrange)
        case .unpin: (String(localized: "Unpin"), "pin.slash", "pin.slash.fill", .systemOrange)
        case .stop: (String(localized: "Stop"), "stop.fill", "stop.fill", .darkGray)
        case .delete: (String(localized: "Delete"), "trash", "trash.fill", nil)
        }
    }
}
