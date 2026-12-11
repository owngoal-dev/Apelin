import ApelinCore
import ApelinProtocol
import SPIndicator
import Then
import UIKit
import UniformTypeIdentifiers

final class SkillsController: FormTableController {
    private let folder = SkillFolder(root: DataFolder.app.root.appendingPathComponent("skills", isDirectory: true))
    private var listing: AgentSkillListResponse?
    private var loader: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Skills")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .add, menu: UIMenu(children: [
            UIAction(title: String(localized: "From Files…"), image: UIImage(systemName: "folder")) { [weak self] _ in self?.pickSkill() },
            UIAction(title: String(localized: "From GitHub…"), image: UIImage(systemName: "link")) { [weak self] _ in self?.importFromGitHub() },
        ])).then { $0.accessibilityLabel = String(localized: "Import Skill") }
        tableView.backgroundView = LoadingView()
        installRefresh { [weak self] in self?.reloadSkills() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadSkills()
    }

    @objc private dynamic func reloadSkills(then check: [String] = []) {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let listing = try await ApelinService.app.agentSkillList()
                guard !Task.isCancelled, let self else { return }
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
        func skillRow(_ skill: AgentSkill) -> FormRow {
            .value(
                "skill:" + skill.name, title: skill.name, detail: skill.description, style: .explanatory,
                textLines: 1, detailLines: 2, accessory: .disclosureIndicator,
                swipe: skill.location.map { loc in { [weak self] in self?.removeSwipe(location: loc, name: skill.name) } },
                onSelect: { [weak self] in
                    self?.navigationController?.pushViewController(Self.skillTextPage(name: skill.name, summary: skill.description, text: skill.body, files: skill.files), animated: true)
                },
            )
        }
        let user = listing.skills.filter { $0.source == .user }.map(skillRow)
        var sections = [
            FormSection("builtIn", header: String(localized: "Built-in"), rows: listing.skills.filter { $0.source == .builtIn }.map(skillRow)),
            FormSection(
                "user", header: String(localized: "Your Skills"),
                footer: String(localized: """
                Import a folder that holds a SKILL.md or a Markdown file from Files, or skills from a public \
                repository on GitHub. Every chat is offered these skills, and the agent reads one when a task \
                matches its description.
                """),
                rows: user.isEmpty ? [.value("empty", title: String(localized: "No skills yet"), style: .stacked, textColor: .secondaryLabel)] : user,
            ),
        ]
        if !listing.problems.isEmpty {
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
            ) { [weak self] in self?.remove(location) }
        }
    }

    @objc private dynamic func remove(_ location: String) {
        let folder = folder
        Task { [weak self] in
            do {
                try await Task.detached { try folder.remove(location) }.value
                SPIndicator.present(title: String(localized: "Removed"), preset: .done, haptic: .success)
            } catch { self?.presentNotice(title: "Unable to Remove Skill", message: error.readableMessage) }
            self?.reloadSkills()
        }
    }

    @objc private dynamic func importFromGitHub() {
        let page = GitHubSkillsController(folder: folder, listing: listing)
        page.onImport = { [weak self] in self?.reloadSkills(then: $0) }
        presentPageAsFormSheet(page)
    }

    @objc private dynamic func pickSkill() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, UTType(filenameExtension: "md", conformingTo: .text) ?? .plainText], asCopy: false)
        picker.delegate = self
        present(picker, animated: true)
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
