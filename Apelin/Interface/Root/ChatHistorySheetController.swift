import UIKit

/// Quick conversation history switcher accessible directly from the chat title bar.
final class ChatHistorySheetController: FormTableController, UISearchResultsUpdating {
    private static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private static let relativeDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = true
        formatter.formattingContext = .beginningOfSentence
        return formatter
    }()

    private static let dayHeading = Date.FormatStyle(capitalizationContext: .beginningOfSentence)

    private let runtime: ChatRuntime
    private let currentChatID: UUID?
    private let currentProjectName: String?
    private var projectTitles: [String: String] = [:]
    @objc private dynamic var showsAllProjects: Bool
    @objc private dynamic var query = ""

    var onSelect: ((ChatSummary) -> Void)?

    private lazy var scopeControl: UISegmentedControl = {
        let control = UISegmentedControl(items: [
            String(localized: "This Project"),
            String(localized: "All Chats"),
        ])
        control.selectedSegmentIndex = showsAllProjects ? 1 : 0
        control.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            showsAllProjects = control.selectedSegmentIndex == 1
            rebuild()
        }, for: .valueChanged)
        return control
    }()

    init(runtime: ChatRuntime, currentChatID: UUID?, currentProjectName: String?) {
        self.runtime = runtime
        self.currentChatID = currentChatID
        self.currentProjectName = currentProjectName
        showsAllProjects = currentProjectName == nil
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Conversation History")
        if currentProjectName != nil {
            navigationItem.titleView = scopeControl
        }
        _ = installSearch(placeholder: String(localized: "Search chats"), updater: self)
        loadProjectTitles()
        rebuild()
    }

    @objc private dynamic func loadProjectTitles() {
        Task { [weak self] in
            guard let projects = try? await ProjectSummary.load(), let self else { return }
            projectTitles = Dictionary(projects.map { ($0.name, $0.displayTitle) }) { first, _ in first }
            rebuild()
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != query else { return }
        query = text
        rebuild()
    }

    @objc private dynamic func rebuild() {
        let all = runtime.summaries
        let searching = !query.isEmpty
        let pool: [ChatSummary] = showsAllProjects ? all : all.filter { $0.projectName == currentProjectName }
        let matches: [ChatSummary] = if searching {
            pool.filter { chat in
                if chat.displayTitle.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    return true
                }
                if let project = chat.projectName {
                    let display = projectTitles[project] ?? project
                    if display.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        return true
                    }
                }
                return runtime.searchPreview(for: chat.id).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        } else {
            pool
        }

        guard !matches.isEmpty else {
            tableView.backgroundView = EmptyStateView(
                symbolName: searching ? "magnifyingglass" : "bubble.left.and.bubble.right.fill",
                text: searching ? String(localized: "No matching conversations") : String(localized: "No chats yet."),
                showsText: true,
            )
            apply([])
            return
        }
        tableView.backgroundView = nil

        let order = SidebarOrder.sections(of: matches)
        let byID = Dictionary(uniqueKeysWithValues: matches.map { ($0.id, $0) })
        let now = Date()
        let showProjectLabel = showsAllProjects

        func row(for id: UUID) -> FormRow? {
            guard let chat = byID[id] else { return nil }
            let projectLabel: String? = showProjectLabel ? (chat.projectName.map { projectTitles[$0] ?? $0 } ?? String(localized: "General Chat")) : nil
            let modelLabel = chat.modelName.flatMap { $0.isEmpty ? nil : $0 }
            let timeText = Self.relativeTimeFormatter.localizedString(for: chat.lastInteraction, relativeTo: now)
            let parts = [projectLabel, modelLabel, timeText].compactMap(\.self)
            let detail = parts.dropFirst().reduce(parts.first ?? "") { String(localized: "\($0), \($1)") }
            let accessibilityValue = chat.isWorking
                ? String(localized: "\(String(localized: "Working")), \(detail)")
                : detail
            let selected = chat.id == currentChatID
            return .value(
                chat.id.uuidString,
                title: chat.displayTitle,
                detail: detail,
                style: .stacked,
                detailColor: .secondaryLabel,
                textLines: 1,
                detailLines: 1,
                accessory: selected ? .checkmark : .none,
                spinner: chat.isWorking,
                a11y: FormAccessibility(
                    label: chat.displayTitle,
                    value: accessibilityValue,
                    traits: selected ? [.button, .selected] : .button,
                    isElement: true,
                ),
                onSelect: { [weak self] in
                    guard let self else { return }
                    let presenter = (navigationController ?? self).presentingViewController
                    if let presenter {
                        presenter.dismiss(animated: true) { [onSelect] in
                            onSelect?(chat)
                        }
                    } else {
                        dismiss(animated: true) { [onSelect] in
                            onSelect?(chat)
                        }
                    }
                },
            )
        }

        var sections: [FormSection] = []
        let pinnedRows = order.pinned.compactMap(row(for:))
        if !pinnedRows.isEmpty {
            sections.append(FormSection("pinned", header: String(localized: "Pinned"), rows: pinnedRows))
        }
        for day in order.days {
            let dayRows = day.chats.compactMap(row(for:))
            guard !dayRows.isEmpty else { continue }
            sections.append(FormSection("day:\(Int(day.start.timeIntervalSince1970))", header: Self.dayTitle(for: day.start, now: now), rows: dayRows))
        }
        apply(sections)
    }

    private static func dayTitle(for day: Date, now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) || calendar.isDateInYesterday(day) {
            return relativeDayFormatter.string(from: day)
        }
        if (calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day ?? .max) < 7 {
            return day.formatted(dayHeading.weekday(.wide))
        }
        return day.formatted(calendar.isDate(day, equalTo: now, toGranularity: .year) ? dayHeading.month(.abbreviated).day() : dayHeading.year().month(.abbreviated).day())
    }
}
