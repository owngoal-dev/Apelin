import ApelinCore
import ApelinProtocol
import SPIndicator
import Then
import UIKit
import UniformTypeIdentifiers

final class SkillsController: FormTableController, UISearchResultsUpdating {
    private let folder = SkillFolder(root: DataFolder.app.root.appendingPathComponent("skills", isDirectory: true))
    private var listing: AgentSkillListResponse?
    private var disabledSkills: Set<String> = []
    @objc private dynamic var query = ""
    private var loader: Task<Void, Never>?
    private var detailLoader: Task<Void, Never>?
    private var preferenceWriter: Task<Void, Never>?
    private var loadingSkillName: String?

    deinit {
        loader?.cancel()
        detailLoader?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Skills")
        navigationItem.backButtonDisplayMode = .minimal
        installSearch(placeholder: String(localized: "Search"), updater: self).searchBar.autocapitalizationType = .none
        updateRightBarItems()
        tableView.backgroundView = LoadingView()
        installRefresh { [weak self] in self?.reloadSkills() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadSkills()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        detailLoader?.cancel()
        detailLoader = nil
        if loadingSkillName != nil {
            loadingSkillName = nil
            if let listing {
                show(listing)
            }
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != query else { return }
        query = text
        if let listing {
            show(listing)
        }
    }

    @objc private dynamic func updateRightBarItems() {
        let userSkills = (listing?.skills ?? []).filter { $0.source == .user }
        var items: [UIBarButtonItem] = [
            UIBarButtonItem(systemItem: .add, menu: UIMenu(children: [
                UIAction(title: String(localized: "From Files…"), image: UIImage(systemName: "folder")) { [weak self] _ in self?.pickSkill() },
                UIAction(title: String(localized: "From GitHub…"), image: UIImage(systemName: "link")) { [weak self] _ in self?.importFromGitHub() },
            ])).then { $0.accessibilityLabel = String(localized: "Import Skill") },
        ]
        if userSkills.count > 1 {
            let names = userSkills.map(\.name)
            let anyDisabled = userSkills.contains { disabledSkills.contains($0.name) }
            let anyEnabled = userSkills.contains { !disabledSkills.contains($0.name) }
            var actions: [UIKit.UIAction] = []
            if anyDisabled {
                actions.append(UIKit.UIAction(title: String(localized: "Enable All"), image: UIImage(systemName: "checkmark.circle")) { [weak self] _ in
                    self?.setAllUserSkillsEnabled(true, names: names)
                })
            }
            if anyEnabled {
                actions.append(UIKit.UIAction(title: String(localized: "Disable All"), image: UIImage(systemName: "minus.circle")) { [weak self] _ in
                    self?.setAllUserSkillsEnabled(false, names: names)
                })
            }
            if !actions.isEmpty {
                items.append(UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: UIMenu(children: actions)).then {
                    $0.accessibilityLabel = String(localized: "More")
                })
            }
        }
        navigationItem.rightBarButtonItems = items
    }

    @objc private dynamic func reloadSkills(then check: [String] = []) {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let listing = try await ApelinService.app.agentSkillList(includeBodies: false)
                guard !Task.isCancelled, let self else { return }
                if let pendingWrite = preferenceWriter {
                    await pendingWrite.value
                }
                let disabled = await Task.detached { SkillPreferences.disabledNames(in: DataFolder.app.root) }.value
                guard !Task.isCancelled else { return }
                disabledSkills = disabled
                show(listing)
                if let problem = listing.problems.first(where: { $0.location.map(check.contains) == true }) {
                    presentNotice(title: "Check This Skill", message: problem.message)
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                refreshControl?.endRefreshing()
                if listing == nil {
                    showErrorEmptyState(ToolchainController.unavailableText(error))
                }
            }
        }
    }

    private func show(_ listing: AgentSkillListResponse) {
        self.listing = listing
        refreshControl?.endRefreshing()
        tableView.backgroundView = nil
        updateRightBarItems()

        let filteredSkills: [AgentSkill] = if query.isEmpty {
            listing.skills
        } else {
            listing.skills.filter {
                $0.name.localizedStandardContains(query) || $0.description.localizedStandardContains(query)
            }
        }

        func builtInRow(_ skill: AgentSkill) -> FormRow {
            .value(
                "skill:" + skill.name, title: skill.name, detail: skill.description, style: .explanatory,
                textLines: 1, detailLines: 2, accessory: .disclosureIndicator, spinner: loadingSkillName == skill.name,
                onSelect: { [weak self] in self?.openSkillDetail(skill) },
            )
        }

        func userRow(_ skill: AgentSkill) -> FormRow {
            let enabled = !disabledSkills.contains(skill.name)
            return .value(
                "userSkill:" + skill.name,
                title: skill.name,
                detail: skill.description,
                style: .explanatory,
                textColor: enabled ? nil : .secondaryLabel,
                textLines: 1,
                detailLines: 2,
                spinner: loadingSkillName == skill.name,
                toggle: enabled,
                onToggle: { [weak self] on in
                    self?.setUserSkillEnabled(on, name: skill.name)
                },
                swipe: skill.location.map { loc in { [weak self] in self?.removeSwipe(location: loc, name: skill.name) } },
                menu: { [weak self] in
                    var actions: [UIKit.UIAction] = [
                        UIKit.UIAction(
                            title: enabled ? String(localized: "Disable") : String(localized: "Enable"),
                            image: UIImage(systemName: enabled ? "minus.circle" : "checkmark.circle"),
                        ) { [weak self] _ in
                            self?.setUserSkillEnabled(!enabled, name: skill.name)
                        },
                    ]
                    if let location = skill.location {
                        actions.append(UIKit.UIAction(title: String(localized: "Remove"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                            self?.presentConfirmation(
                                title: "Remove \(skill.name)?",
                                message: "Its files are removed from the skills folder, and chats are no longer offered it.",
                                confirmTitle: "Remove", destructive: true,
                            ) { [weak self] in self?.remove(location, name: skill.name) }
                        })
                    }
                    return UIMenu(children: actions)
                },
                onSelect: { [weak self] in self?.openSkillDetail(skill) },
            )
        }

        let builtInRows = filteredSkills.filter { $0.source == .builtIn }.map(builtInRow)
        let userRows = filteredSkills.filter { $0.source == .user }.map(userRow)

        let userHeader = String(localized: "Your Skills")
        let userFooter = String(localized: """
        Import a folder that holds a SKILL.md or a Markdown file from Files, or skills from a public \
        repository on GitHub. Turn off skills you do not need; when many skills are enabled, chats \
        keep the prompt compact and search additional skills on demand.
        """)

        var sections: [FormSection] = []
        if !builtInRows.isEmpty || query.isEmpty {
            sections.append(FormSection("builtIn", header: String(localized: "Built-in"), rows: builtInRows))
        }
        if !userRows.isEmpty || query.isEmpty {
            sections.append(FormSection(
                "user",
                header: userHeader,
                footer: query.isEmpty ? userFooter : nil,
                rows: userRows.isEmpty ? [.value("empty", title: String(localized: "No skills yet"), style: .stacked, textColor: .secondaryLabel)] : userRows,
            ))
        }
        if sections.isEmpty {
            sections.append(FormSection("emptySearch", rows: [.value("noResults", title: String(localized: "No Results"), style: .plain, textColor: .secondaryLabel, centered: true)]))
        }
        if query.isEmpty, !listing.problems.isEmpty {
            sections.append(FormSection("problems", header: String(localized: "Problems"), rows: listing.problems.map { problem in
                .value(
                    "problem:" + (problem.location ?? "") + "\u{1f}" + problem.message,
                    title: problem.location ?? String(localized: "Skills Folder"), detail: problem.message, style: .stacked, detailLines: 0,
                    swipe: problem.location.map { loc in { [weak self] in self?.removeSwipe(location: loc, name: loc) } },
                )
            }))
        }
        apply(sections)
    }

    private func enqueuePreferenceWrite(_ work: @escaping @Sendable () throws -> Void) {
        let previous = preferenceWriter
        preferenceWriter = Task { [weak self] in
            await previous?.value
            do {
                try await Task.detached {
                    try work()
                }.value
            } catch {
                guard let self else { return }
                presentNotice(title: "Unable to Update Skill", message: error.readableMessage)
                reloadSkills()
            }
        }
    }

    private func setUserSkillEnabled(_ enabled: Bool, name: String) {
        if enabled {
            disabledSkills.remove(name)
        } else {
            disabledSkills.insert(name)
        }
        if let listing {
            show(listing)
        }
        let root = DataFolder.app.root
        enqueuePreferenceWrite {
            try SkillPreferences.setEnabled(enabled, name: name, in: root)
        }
    }

    private func setAllUserSkillsEnabled(_ enabled: Bool, names: [String]) {
        if enabled {
            disabledSkills.subtract(names)
        } else {
            disabledSkills.formUnion(names)
        }
        if let listing {
            show(listing)
        }
        let root = DataFolder.app.root
        enqueuePreferenceWrite {
            try SkillPreferences.setAllEnabled(enabled, names: names, in: root)
        }
    }

    private func openSkillDetail(_ skill: AgentSkill) {
        guard presentedViewController == nil || presentedViewController === navigationItem.searchController else { return }
        if !skill.body.isEmpty {
            navigationController?.pushViewController(
                Self.skillTextPage(name: skill.name, summary: skill.description, text: skill.body, files: skill.files),
                animated: true,
            )
            return
        }
        detailLoader?.cancel()
        loadingSkillName = skill.name
        if let listing {
            show(listing)
        }
        detailLoader = Task { [weak self] in
            defer {
                if let self, loadingSkillName == skill.name {
                    loadingSkillName = nil
                    if let listing {
                        show(listing)
                    }
                }
            }
            do {
                let response = try await ApelinService.app.agentSkillList(includeBodies: true, name: skill.name)
                guard !Task.isCancelled, let self else { return }
                guard let loaded = response.skills.first(where: { $0.name == skill.name }) else {
                    presentNotice(title: "Unable to Open Skill", message: "The item could not be found. It may have been removed.")
                    reloadSkills()
                    return
                }
                guard presentedViewController == nil || presentedViewController === navigationItem.searchController,
                      navigationController?.topViewController === self else { return }
                navigationController?.pushViewController(
                    Self.skillTextPage(name: loaded.name, summary: loaded.description, text: loaded.body, files: loaded.files),
                    animated: true,
                )
            } catch {
                guard !Task.isCancelled, let self else { return }
                presentNotice(title: "Unable to Open Skill", message: error.readableMessage)
            }
        }
    }

    static func skillTextPage(name: String, summary: String, text: String, files: [String], leftBehind: [String] = []) -> MonospacedTextViewController {
        let size = UIFont.preferredFont(forTextStyle: .footnote).pointSize
        let mono = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: size, weight: .regular))
        let page = NSMutableAttributedString(string: summary + "\n\n", attributes: [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.secondaryLabel])
        page.append(NSAttributedString(string: text, attributes: [.font: mono, .foregroundColor: UIColor.label]))
        for (heading, paths) in [(String(localized: "Files"), files), (String(localized: "Left Behind"), leftBehind)] where !paths.isEmpty {
            page.append(NSAttributedString(string: "\n\n" + heading + "\n", attributes: [.font: UIFont.preferredFont(forTextStyle: .headline), .foregroundColor: UIColor.label]))
            page.append(NSAttributedString(string: paths.joined(separator: "\n"), attributes: [.font: mono, .foregroundColor: UIColor.secondaryLabel]))
        }
        return MonospacedTextViewController(title: name, attributedText: page)
    }

    private func removeSwipe(location: String, name: String) -> UISwipeActionsConfiguration {
        .destructive(String(localized: "Remove")) { [weak self] done in
            done(false)
            self?.presentConfirmation(
                title: "Remove \(name)?", message: "Its files are removed from the skills folder, and chats are no longer offered it.",
                confirmTitle: "Remove", destructive: true,
            ) { [weak self] in self?.remove(location, name: name) }
        }
    }

    private func remove(_ location: String, name: String) {
        let folder = folder
        let root = DataFolder.app.root
        let pendingWrite = preferenceWriter
        Task { [weak self] in
            await pendingWrite?.value
            do {
                try await Task.detached {
                    try folder.remove(location)
                    try? SkillPreferences.setEnabled(true, name: name, in: root)
                }.value
                self?.disabledSkills.remove(name)
                SPIndicator.present(title: String(localized: "Removed"), preset: .done, haptic: .success)
            } catch { self?.presentNotice(title: "Unable to Remove Skill", message: error.readableMessage) }
            self?.reloadSkills()
        }
    }

    private func dismissSearchIfActive(then action: @escaping () -> Void) {
        if let search = navigationItem.searchController, search.isActive {
            if search.presentingViewController != nil {
                search.dismiss(animated: true, completion: action)
            } else {
                search.isActive = false
                action()
            }
        } else {
            action()
        }
    }

    @objc private dynamic func importFromGitHub() {
        dismissSearchIfActive { [weak self] in
            guard let self else { return }
            let page = GitHubSkillsController(folder: folder, listing: listing)
            page.onImport = { [weak self] in self?.reloadSkills(then: $0) }
            presentPageAsFormSheet(page)
        }
    }

    @objc private dynamic func pickSkill() {
        dismissSearchIfActive { [weak self] in
            guard let self else { return }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, UTType(filenameExtension: "md", conformingTo: .text) ?? .plainText], asCopy: false)
            picker.delegate = self
            present(picker, animated: true)
        }
    }

    @objc private dynamic func add(_ url: URL, replacing: Bool) {
        let folder = folder
        Task { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                try DataFolder.app.makeLevels(to: folder.root)
                let location = try await Task.detached { try folder.add(url, replacing: replacing) }.value
                SPIndicator.present(title: String(localized: "Imported"), preset: .done, haptic: .success)
                self?.reloadSkills(then: [location])
            } catch let SkillFolder.Failure.exists(location) {
                self?.presentConfirmation(
                    title: "Replace \(location)?", message: "The skills folder already has a skill here. Replacing it removes its files.",
                    confirmTitle: "Replace", destructive: true,
                ) { [weak self] in self?.add(url, replacing: true) }
            } catch let failure as SkillFolder.Failure {
                let message: String.LocalizationValue = switch failure {
                case .tooLarge: "A skill can hold up to 2,000 files and 32 MB."
                case .emptyFrontmatter: "Its SKILL.md has no one-line description, which chats need to know when to use it."
                default: "Choose a folder that holds a SKILL.md, or a Markdown file."
                }
                self?.presentNotice(title: "Unable to Import Skill", message: message)
            } catch { self?.presentNotice(title: "Unable to Import Skill", message: error.readableMessage) }
        }
    }
}

extension SkillsController: UIDocumentPickerDelegate {
    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first {
            add(url, replacing: false)
        }
    }
}
