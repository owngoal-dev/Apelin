import ApelinCore
import ApelinProtocol
import SPIndicator
import Then
import UIKit

final class GitHubSkillsController: FormTableController {
    @objc dynamic var onImport: (([String]) -> Void)?

    private let folder: SkillFolder
    private let scanner: GitHubSkillScanner
    private var listing: AgentSkillListResponse?
    private var scan: GitHubSkillScan?
    @objc private dynamic var tickedFolders: Set<String> = []
    @objc private dynamic var isWorking = false

    private lazy var linkField = UITextField.formField(
        placeholder: "https://github.com/", accessibilityLabel: String(localized: "GitHub Link"),
        keyboard: .URL, contentType: .URL, returnKey: .search,
        onChange: { [weak self] in self?.updateRows() }, onReturn: { [weak self] in self?.findSkills() },
    )
    @objc private dynamic lazy var fieldCell = UITableViewCell.formField(linkField, minHeight: 44)
    @objc private dynamic lazy var importButton = UIBarButtonItem.text(String(localized: "Import"), style: .done) { [weak self] in self?.confirmImport() }
    @objc private dynamic lazy var selectAllButton = UIBarButtonItem.text(String(localized: "Select All")) { [weak self] in self?.toggleSelectAll() }

    init(folder: SkillFolder, listing: AgentSkillListResponse?, scanner: GitHubSkillScanner = .live) {
        self.folder = folder
        self.listing = listing
        self.scanner = scanner
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Import from GitHub")
        navigationItem.rightBarButtonItem = importButton
        toolbarItems = [selectAllButton, UIBarButtonItem(systemItem: .flexibleSpace)]
        tableView.keyboardDismissMode = .onDrag
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateToolbar(animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if scan == nil {
            linkField.becomeFirstResponder()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    @objc private dynamic var skillsFooter: String? {
        guard let scan else { return nil }
        let place = scan.place
        let location = place.path.isEmpty ? place.fullName : place.fullName + "/" + place.path
        let commit = String(place.commit.prefix(7))
        let base = place.refIsCommit
            ? String(localized: "From \(location) at commit \(commit).")
            : String(localized: "From \(location) on \(place.ref), at commit \(commit).")
        return scan.omitted > 0
            ? base + "\n\n" + String(localized: "\(scan.omitted) more skills are not listed. To see them, paste a link to a folder in this repository.")
            : base
    }

    @objc private dynamic func updateRows() {
        let link = (linkField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var sections = [
            FormSection(
                "link", header: String(localized: "GitHub Link"),
                footer: String(localized: """
                A public repository, a folder in one, or a SKILL.md. Apelin lists the skills it finds there. \
                Nothing in the repository runs, and hidden files, links and submodules stay behind.
                """),
                rows: [
                    .view("field", cell: fieldCell),
                    .action("find", title: String(localized: "Find Skills"), enabled: !link.isEmpty && !isWorking) { [weak self] in self?.findSkills() },
                ],
            ),
        ]
        if let scan {
            let importable = scan.candidates.filter { $0.problem == nil }
            let unavailable = scan.candidates.filter { $0.problem != nil }
            if !importable.isEmpty || scan.omitted > 0 {
                sections.append(FormSection("skills", header: String(localized: "Skills"), footer: skillsFooter, rows: importable.map { candidate in
                    let ticked = tickedFolders.contains(candidate.folder)
                    let count = String(localized: "\(candidate.files.count) files")
                    return .value(
                        "skill:" + candidate.folder, title: candidate.name, detail: candidate.description, style: .subtitle,
                        image: .symbol(systemName: "checkmark", .semibold), tint: ticked ? .tintColor : .clear,
                        detailColor: .secondaryLabel, detailLines: 3,
                        accessoryView: { [weak self] in
                            let label = UILabel.styled(count, style: .footnote, color: .secondaryLabel, lines: 1).then { $0.isAccessibilityElement = false }
                            let preview = UIButton(type: .detailDisclosure, primaryAction: UIAction { [weak self] _ in self?.preview(candidate) }).then {
                                $0.accessibilityLabel = String(localized: "Preview")
                            }
                            let stack = UIStackView.make([label, preview], axis: .horizontal, spacing: 8, alignment: .center)
                            stack.frame.size = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
                            return stack
                        },
                        enabled: !isWorking,
                        a11y: FormAccessibility(
                            value: count, traits: ticked ? [.button, .selected] : .button,
                            customActions: [FormA11yAction(name: String(localized: "Preview")) { [weak self] in self?.preview(candidate); return true }],
                        ),
                        onSelect: { [weak self] in
                            guard let self, let scan = self.scan, !isWorking else { return }
                            tickedFolders = GitHubSkillImportPlan.toggling(candidate.folder, in: tickedFolders, candidates: scan.candidates)
                            updateRows()
                        },
                    )
                }))
            }
            if !unavailable.isEmpty {
                sections.append(FormSection("unavailable", header: String(localized: "Cannot Be Imported"), rows: unavailable.map { candidate in
                    .value(
                        "unavailable:" + candidate.folder, title: candidate.name, detail: Self.reason(candidate), style: .subtitle,
                        textColor: .secondaryLabel, detailColor: .secondaryLabel, detailLines: 0, accessory: .disclosureIndicator,
                        enabled: !isWorking, a11y: FormAccessibility(traits: .button),
                        onSelect: { [weak self] in self?.preview(candidate) },
                    )
                }))
            }
        }
        apply(sections)
        importButton.isEnabled = !tickedFolders.isEmpty && !isWorking
        updateToolbar(animated: true)
    }

    @objc private dynamic func updateToolbar(animated: Bool) {
        let all = scan.map { GitHubSkillImportPlan.all(of: $0.candidates) } ?? []
        selectAllButton.title = !all.isEmpty && all.isSubset(of: tickedFolders) ? String(localized: "Deselect All") : String(localized: "Select All")
        selectAllButton.isEnabled = !isWorking
        guard viewIfLoaded?.window != nil || !animated else { return }
        navigationController?.setToolbarHidden(all.count < 2, animated: animated)
    }

    static func reason(_ candidate: GitHubSkillCandidate) -> String {
        switch candidate.problem {
        case .notText?: String(localized: "Its SKILL.md is not a text file Apelin can read.")
        case .tooLarge?: String(localized: "Too large. A skill can hold up to 2,000 files and 32 MB, with a SKILL.md of up to 1 MB.")
        case .invalidName?: String(localized: "“\(candidate.name)” is not a name Apelin can use. A name has up to 64 lowercase letters, digits and single hyphens.")
        case .noDescription?: String(localized: "Its SKILL.md has no one-line description, which chats need to know when to use it.")
        case .longDescription?: String(localized: "Its description is longer than 1,024 characters.")
        case .userInvokedOnly?: String(localized: "It runs only when typed as a command, which Apelin’s chats do not support.")
        case .builtIn?: String(localized: "“\(candidate.name)” is the name of a skill built into Apelin.")
        case nil: ""
        }
    }

    @objc private dynamic func toggleSelectAll() {
        guard let scan, !isWorking else { return }
        let all = GitHubSkillImportPlan.all(of: scan.candidates)
        tickedFolders = all.isSubset(of: tickedFolders) ? [] : all
        updateRows()
    }

    private func preview(_ candidate: GitHubSkillCandidate) {
        navigationController?.pushViewController(SkillsController.skillTextPage(
            name: candidate.name, summary: candidate.problem == nil ? candidate.description : Self.reason(candidate),
            text: candidate.instructions, files: candidate.files.map(\.path).filter { $0 != GitHubSkillLink.skillFileName },
            leftBehind: candidate.leftBehind,
        ), animated: true)
    }

    @objc private dynamic func findSkills() {
        guard !isWorking else { return }
        let text = linkField.text ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let link = GitHubSkillLink.parse(text) else {
            presentNotice(title: "Not a GitHub Link", message: "Paste a link to a public repository on GitHub, a folder in one, or a SKILL.md.")
            return
        }
        linkField.resignFirstResponder()
        isWorking = true
        updateRows()
        formDataSource.beginLoad()
        let (scanner, known) = (scanner, listing)
        Task { [weak self] in
            guard let self else { return }
            defer { isWorking = false; updateRows() }
            do {
                let (listing, scan) = try await ProgressCard.run(title: String(localized: "Finding Skills…"), message: link.fullName, cancellable: true, from: self) { update in
                    let listing = await known == nil ? (try? ApelinService.app.agentSkillList(includeBodies: false)) : known
                    let builtIns = Set((listing?.skills ?? []).filter { $0.source == .builtIn }.map(\.name))
                    let scan = try await scanner.scan(link, builtInNames: builtIns) { read, total in
                        await update(ProgressCard.Status(
                            subtitle: link.fullName, fraction: total == 0 ? nil : Double(read) / Double(total),
                            count: total == 0 ? nil : String(localized: "\(read.formatted()) of \(total.formatted())"),
                        ))
                    }
                    return (listing, scan)
                }
                self.listing = listing
                guard !scan.candidates.isEmpty else {
                    presentNotice(title: "No Skills Found", message: "No folder at this link holds a SKILL.md.")
                    return
                }
                self.scan = scan
                tickedFolders = GitHubSkillImportPlan.initialSelection(of: scan.candidates)
            } catch is CancellationError { return } catch {
                presentNotice(title: "Unable to Read from GitHub", message: Self.message(for: error))
            }
        }
    }

    @objc dynamic static func message(for error: Error) -> String {
        guard let failure = error as? GitHubSkillFailure else { return error.readableMessage }
        let (sentence, words): (String, String?) = switch failure {
        case let .repositoryNotFound(name, said): (String(localized: "GitHub has no public repository named “\(name)”. Apelin can import only from public repositories."), said)
        case let .refNotFound(ref, said): (String(localized: "The repository has no branch, tag or commit named “\(ref)”."), said)
        case let .pathNotFound(path): (String(localized: "The repository has nothing at “\(path)”."), nil)
        case let .rateLimited(resetsAt, retryAfter, said):
            if let resetsAt {
                (String(localized: "GitHub limits how often it can be read without signing in. Try again after \(resetsAt.formatted(date: .omitted, time: .shortened))."), said)
            } else if let retryAfter, retryAfter > 0 {
                (String(localized: "GitHub asked Apelin to wait. Try again in \(Duration.seconds(retryAfter).formatted(.units(allowed: [.minutes, .seconds], width: .wide)))."), said)
            } else {
                (String(localized: "GitHub limits how often it can be read without signing in. Try again in a few minutes."), said)
            }
        case let .refused(_, said): (String(localized: "GitHub did not complete the request. Try again later."), said)
        case .tooManyFiles: (String(localized: "This repository has too many files to read at once. Paste a link to the folder that holds the skills."), nil)
        case .unreadable: (String(localized: "GitHub’s answer could not be read."), nil)
        case .changed: (String(localized: "A file downloaded from GitHub did not match the repository. Try again."), nil)
        }
        return words.map { sentence + "\n\n" + String(localized: "GitHub says: “\($0)”") } ?? sentence
    }

    @objc private dynamic func confirmImport() {
        guard let scan, !isWorking else { return }
        let chosen = scan.candidates.filter { tickedFolders.contains($0.folder) && $0.problem == nil }
        guard !chosen.isEmpty else { return }
        let existing = (listing?.skills ?? []).filter { $0.source == .user }.compactMap { s in s.location.map { GitHubSkillImportPlan.Existing(name: s.name, location: $0) } }
        let root = folder.root
        let plan = GitHubSkillImportPlan.replacements(of: chosen.map(\.name), existing: existing) {
            (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent($0).path)) != nil
        }
        let replaced = chosen.map(\.name).filter { plan[$0] != nil }
        let go: () -> Void = { [weak self] in self?.startImport(chosen, from: scan.place, clearing: plan) }
        guard let first = replaced.first else { go(); return }
        if replaced.count == 1 {
            presentConfirmation(title: "Replace “\(first)”?", message: "The skills folder already has a skill named “\(first)”. Replacing it removes its files.", confirmTitle: "Replace", destructive: true, onConfirm: go)
        } else {
            let names = ListFormatter.localizedString(byJoining: replaced)
            presentConfirmation(title: "Replace \(replaced.count) Skills?", message: "The skills folder already has skills named \(names). Replacing them removes their files.", confirmTitle: "Replace", destructive: true, onConfirm: go)
        }
    }

    private func startImport(_ chosen: [GitHubSkillCandidate], from place: GitHubSkillPlace, clearing plan: [String: GitHubSkillImportPlan.Replacement]) {
        guard !isWorking else { return }
        isWorking = true
        updateRows()
        let (scanner, folder, total) = (scanner, folder, chosen.reduce(0) { $0 + $1.files.count })
        Task { [weak self] in
            guard let self else { return }
            do {
                let placed = try await ProgressCard.run(title: String(localized: "Importing Skills…"), message: chosen[0].name, cancellable: true, from: self) { update in
                    let tally = GitHubSkillTally()
                    let staging = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-github-skills-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                    defer { try? FileManager.default.removeItem(at: staging) }
                    for candidate in chosen {
                        let name = candidate.name
                        try await scanner.download(candidate, from: place, into: staging.appendingPathComponent(name, isDirectory: true)) { _ in
                            let done = await tally.next()
                            await update(ProgressCard.Status(
                                subtitle: name, fraction: Double(done) / Double(max(total, 1)),
                                count: String(localized: "\(done.formatted()) of \(total.formatted())"),
                            ))
                        }
                    }
                    try Task.checkCancellation()
                    try DataFolder.app.makeLevels(to: folder.root)
                    return try await Task.detached {
                        try chosen.map { candidate in
                            let replacement = plan[candidate.name]
                            for other in replacement?.elsewhere ?? [] {
                                try folder.remove(other)
                            }
                            return try folder.add(staging.appendingPathComponent(candidate.name, isDirectory: true), replacing: replacement?.atPlace ?? false)
                        }
                    }.value
                }
                isWorking = false
                SPIndicator.present(title: String(localized: "Imported"), preset: .done, haptic: .success)
                let onImport = onImport
                navigationController?.dismiss(animated: true) { onImport?(placed) }
            } catch is CancellationError {
                isWorking = false
                updateRows()
            } catch {
                isWorking = false
                updateRows()
                onImport?([])
                presentNotice(title: "Unable to Import Skills", message: Self.importMessage(for: error))
            }
        }
    }

    @objc dynamic static func importMessage(for error: Error) -> String {
        switch error {
        case let SkillFolder.Failure.exists(location): String(localized: "The skills folder already has “\(location)”. Find the skills again, then import.")
        case SkillFolder.Failure.tooLarge: String(localized: "A skill can hold up to 2,000 files and 32 MB.")
        default: message(for: error)
        }
    }
}

private actor GitHubSkillTally {
    private var done = 0
    func next() -> Int {
        done += 1
        return done
    }
}
