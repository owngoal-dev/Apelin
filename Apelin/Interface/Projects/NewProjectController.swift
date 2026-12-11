import ApelinCore
import ApelinProtocol
import UIKit

final class NewProjectController: FormTableController {
    var onCreate: ((ProjectSummary, _ firstPrompt: String?) -> Void)?

    private struct Choice {
        let template: TemplateSummary
        let kind: DevelopmentExtensionKind
    }

    private static let emptyWorkspace = Choice(
        template: TemplateSummary(id: "wiki.qaq.apelin.workspace/empty", displayName: "Empty", summary: "An empty workspace. No SDK or toolchain is required."),
        kind: .workspace,
    )

    private var choices = [NewProjectController.emptyWorkspace]
    @objc private dynamic var selectedID = NewProjectController.emptyWorkspace.template.id
    private var draft = ProjectCreationDraft()
    @objc private dynamic var loading = false

    private lazy var nameField = UITextField.formField(
        placeholder: draft.suggestion, accessibilityLabel: String(localized: "Project Name"),
        autocapitalization: .sentences, returnKey: .done,
        onChange: { [weak self] in self?.nameChanged() },
        onReturn: {
            [weak self] in if self?.canCreate == true {
                self?.createProject()
            }
        },
    )
    private lazy var repositoryField = UITextField.formField(
        placeholder: String(localized: "https://github.com/owner/repository"), accessibilityLabel: String(localized: "Git Repository"),
        keyboard: .URL, contentType: .URL, returnKey: .done,
        onReturn: {
            [weak self] in if self?.canCreate == true {
                self?.createProject()
            }
        },
    )
    @objc private dynamic lazy var nameCell = UITableViewCell.formField(nameField, minHeight: 44)
    @objc private dynamic lazy var repositoryCell = UITableViewCell.formField(repositoryField, minHeight: 44)
    @objc private dynamic lazy var createButton = UIBarButtonItem.text(String(localized: "Create")) { [weak self] in self?.createProject() }
    @objc private dynamic lazy var creatingIndicator = UIBarButtonItem.spinner(label: String(localized: "Creating Project…"))

    @objc dynamic var canCreate: Bool {
        !loading && draft.isValid
    }

    @objc private dynamic var importsRepository: Bool {
        selectedID == Self.emptyWorkspace.template.id
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "New Project")
        tableView.keyboardDismissMode = .onDrag
        navigationItem.rightBarButtonItem = createButton
        createButton.isEnabled = canCreate
        updateRows()
        formDataSource.beginLoad()
        Task { [weak self] in
            guard let self else { return }
            let existing = await (try? ProjectSummary.load()) ?? []
            guard !Task.isCancelled else { return }
            draft.avoidExisting(existing.map(\.name))
            nameField.placeholder = draft.suggestion
            createButton.isEnabled = canCreate
            do {
                let catalog = try await ApelinService.app.extensionList()
                guard !Task.isCancelled else { return }
                var seen = Set<String>()
                let available = catalog.extensions.filter(\.problems.isEmpty).flatMap { item in
                    item.templates.map { Choice(template: $0, kind: item.kind) }
                }.filter { seen.insert($0.template.id).inserted }
                guard !available.isEmpty else { return }
                choices = available
                if !available.contains(where: { $0.template.id == self.selectedID }) {
                    selectedID = (available.first { $0.kind == .workspace } ?? available[0]).template.id
                }
                updateRows()
            } catch { presentNotice(title: "Templates Unavailable", message: error.readableMessage) }
        }
    }

    @objc private dynamic func updateRows() {
        var sections = [FormSection(
            "name", header: String(localized: "Name"),
            footer: String(localized: "Leave it empty to use the name shown for now. Your agent will name the project once it knows what you’re making."),
            rows: [.view("name", cell: nameCell) { [weak self] in self?.nameField.becomeFirstResponder() }],
        )]
        for kind in DevelopmentExtensionKind.displayOrder {
            let group = choices.filter { $0.kind == kind }
            guard !group.isEmpty else { continue }
            if kind == .workspace, importsRepository {
                sections.append(FormSection(
                    "repository", header: String(localized: "Git Repository"),
                    footer: String(localized: "Optional. Your agent imports the repository into the new project and works out how to build it."),
                    rows: [.view("repository", cell: repositoryCell) { [weak self] in self?.repositoryField.becomeFirstResponder() }],
                ))
            }
            sections.append(FormSection("kind.\(kind.rawValue)", header: kind.displayName, rows: group.map { choice in
                let selected = choice.template.id == selectedID
                let title = String(localized: String.LocalizationValue(choice.template.displayName))
                let detail = choice.template.summary.map { String(localized: String.LocalizationValue($0)) }
                return .value(
                    "template:" + choice.template.id, title: title, detail: detail, style: .explanatory,
                    image: ProjectIcon.image(for: choice.kind).map { .rendered($0, id: "kind:\(choice.kind.rawValue)") }, imageMaxSize: 36, reserveImageSize: true,
                    detailColor: .secondaryLabel, accessory: selected ? .checkmark : .none,
                    a11y: FormAccessibility(label: [title, detail].compactMap(\.self).joined(separator: ", "), traits: selected ? [.button, .selected] : .button, isElement: true),
                    onSelect: { [weak self] in
                        self?.selectedID = choice.template.id
                        self?.updateRows()
                    },
                )
            }))
        }
        apply(sections)
    }

    @objc private dynamic func nameChanged() {
        draft.edit(nameField.text ?? "")
        createButton.isEnabled = canCreate
    }

    @objc private dynamic func setCreating(_ creating: Bool) {
        loading = creating
        navigationItem.rightBarButtonItem = creating ? creatingIndicator : createButton
        navigationItem.leftBarButtonItem?.isEnabled = !creating
        navigationItem.hidesBackButton = creating
        navigationController?.isModalInPresentation = creating
        tableView.isUserInteractionEnabled = !creating
        createButton.isEnabled = canCreate
    }

    @objc private dynamic static func isImportable(_ address: String) -> Bool {
        guard let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
        else { return false }
        return true
    }

    @objc dynamic func createProject() {
        guard canCreate, let entry = choices.first(where: { $0.template.id == selectedID }) else { return }
        let rawAddress = importsRepository ? (repositoryField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let address = rawAddress.isEmpty ? nil : rawAddress
        if let address, !Self.isImportable(address) {
            presentNotice(title: "Check the Repository Address", message: "Enter an HTTPS address, such as https://github.com/owner/repository, with no username or token in it. Save a token in Settings ▸ Git instead.")
            return
        }
        let firstPrompt = address.map { String(localized: "Import the Git repository \($0) into this workspace with git_clone, then work out how to build it and tell me what you find.") }
        view.endEditing(true)
        let (name, automaticallyName) = (draft.trimmedName, draft.automaticallyName)
        setCreating(true)
        Task {
            defer { setCreating(false) }
            do {
                let created = try await ApelinService.app.projectCreate(ProjectCreateRequest(templateID: entry.template.id, name: name, automaticallyName: automaticallyName))
                NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                let project = ProjectSummary(name: created.name, kind: entry.kind, displayName: created.name, projectID: created.projectID, automaticallyNamed: automaticallyName)
                dismiss(animated: true) { [onCreate] in onCreate?(project, firstPrompt) }
            } catch { presentNotice(title: "Unable to Create Project", message: error.readableMessage) }
        }
    }
}

extension Notification.Name {
    static let apelinProjectsChanged = Notification.Name("wiki.qaq.apelin.projectsChanged")
}
