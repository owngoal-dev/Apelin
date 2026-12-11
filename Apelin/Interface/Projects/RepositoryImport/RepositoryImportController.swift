import AlertController
import ApelinCore
import ApelinProtocol
import SPIndicator
import Then
import UIKit

@MainActor
enum RepositoryImportFlow {
    private weak static var current: RepositoryImportController?

    static func open(_ request: RepositoryImportPlan.Request, from root: UIViewController, onOpen: @escaping (ProjectSummary, _ imported: Bool) -> Void) {
        switch RepositoryImportPlan.arrival(of: request, current: current?.openRequest) {
        case .showCurrent: return
        case .busy:
            SPIndicator.present(title: String(localized: "Import Under Way"), message: String(localized: "Finish or cancel the current import first."), preset: .error, haptic: .warning)
        case .start:
            let page = RepositoryImportController(request: request)
            page.onOpen = onOpen
            current = page
            present(page, over: root)
        }
    }

    static func reportUnreadableLink() {
        SPIndicator.present(title: String(localized: "Unable to Import"), message: String(localized: "This link names no HTTPS repository Apelin can import."), preset: .error, haptic: .error)
    }

    private static func present(_ page: RepositoryImportController, over root: UIViewController) {
        DispatchQueue.main.async { [weak root] in
            guard let root, current === page else { return }
            var top = root
            while let presented = top.presentedViewController {
                if presented is AlertViewController || presented is UIAlertController {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { present(page, over: root) }
                    return
                }
                if presented.isBeingDismissed || presented.isBeingPresented {
                    if let transition = presented.transitionCoordinator {
                        transition.animate(alongsideTransition: nil) { _ in present(page, over: root) }
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { present(page, over: root) }
                    }
                    return
                }
                top = presented
            }
            top.presentPageAsFormSheet(page)
        }
    }
}

final class RepositoryImportController: FormTableController {
    var onOpen: ((ProjectSummary, _ imported: Bool) -> Void)?
    let request: RepositoryImportPlan.Request
    var openRequest: RepositoryImportPlan.Request? {
        isClosed ? nil : request
    }

    @objc private dynamic var isClosed = false
    @objc private dynamic var isImporting = false
    @objc private dynamic var isLoaded = false
    @objc private dynamic var takenNames: [String] = []
    private var existing: [ProjectSummary] = []
    @objc private dynamic var nameEdited = false

    private lazy var nameField = UITextField.formField(
        placeholder: String(localized: "Project Name"), accessibilityLabel: String(localized: "Project Name"),
        text: RepositoryImportPlan.suggestedName(for: request.address, taken: []), returnKey: .done,
        onChange: { [weak self] in
            self?.nameEdited = true
            self?.updateImportButton()
        },
        onReturn: {
            [weak self] in if self?.canImport == true {
                self?.startImport()
            }
        },
    )
    @objc private dynamic lazy var nameCell = UITableViewCell.formField(nameField, minHeight: 44)
    @objc private dynamic lazy var importButton = UIBarButtonItem.text(String(localized: "Import"), style: .done) { [weak self] in self?.startImport() }
    @objc private dynamic lazy var importingIndicator = UIBarButtonItem.spinner(label: String(localized: "Importing Project…"))

    init(request: RepositoryImportPlan.Request) {
        self.request = request
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Import Repository")
        navigationItem.rightBarButtonItem = importButton
        tableView.keyboardDismissMode = .onDrag
        updateRows()
        updateImportButton()
        formDataSource.beginLoad()
        Task { [weak self] in
            guard let self else { return }
            let projects = await (try? ProjectSummary.load()) ?? []
            let matching = await Self.projects(in: projects, withOrigin: request.address)
            guard !isClosed else { return }
            takenNames = projects.map(\.name)
            existing = matching
            if !nameEdited {
                nameField.text = RepositoryImportPlan.suggestedName(for: request.address, taken: takenNames)
            }
            isLoaded = true
            updateRows()
            updateImportButton()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController?.isBeingDismissed ?? isBeingDismissed {
            isClosed = true
        }
    }

    private static func projects(in projects: [ProjectSummary], withOrigin address: String) async -> [ProjectSummary] {
        guard let wanted = RepositoryImportPlan.comparable(address) else { return [] }
        let folder = DataFolder.app
        return await Task.detached {
            projects.filter { project in
                guard let url = folder.project(named: project.name), let root = CanonicalPath.resolve(url.path),
                      let data = BoundedFile.read(root + "/.git/config", inside: root, limit: 64 << 10),
                      let origin = RepositoryImportPlan.origin(inGitConfig: String(decoding: data, as: UTF8.self))
                else { return false }
                return RepositoryImportPlan.comparable(origin) == wanted
            }
        }.value
    }

    @objc private dynamic func updateRows() {
        var sections = [FormSection(
            "repository", header: String(localized: "Git Repository"),
            footer: String(localized: "Apelin downloads the repository into a new project and opens it. Nothing in it runs, and nothing is sent to your agent."),
            rows: [
                .value("address", title: request.address, style: .plain, textFont: .preferredFont(forTextStyle: .body), textLines: 0, textLineBreak: .byCharWrapping, copyText: request.address),
                .value("branch", title: String(localized: "Branch"), detail: request.branch ?? String(localized: "Default Branch"), textFont: .preferredFont(forTextStyle: .body), detailFont: .preferredFont(forTextStyle: .body), textLines: 0, detailLines: 0, copyText: request.branch),
            ],
        )]
        if !existing.isEmpty {
            sections.append(FormSection(
                "existing", header: String(localized: "Already Imported"),
                footer: String(localized: "This repository is already a project on this device. Open it, or import it again as a new project with another name."),
                rows: existing.map { project in
                    let label = String(localized: "Open “\(project.displayTitle)”")
                    return .value(
                        "existing:" + project.name, title: label, style: .plain,
                        image: ProjectIcon.image(for: project).map { .rendered($0, id: "proj:\(project.name)") }, imageMaxSize: 29, reserveImageSize: true,
                        textColor: .tintColor, textFont: .preferredFont(forTextStyle: .body), textLines: 0, enabled: !isImporting,
                        a11y: FormAccessibility(label: label, traits: .button, isElement: true),
                        onSelect: { [weak self] in
                            guard let self, !isImporting else { return }
                            close { [onOpen] in onOpen?(project, false) }
                        },
                    )
                },
            ))
        }
        sections.append(FormSection("name", header: String(localized: "Name on This Device"), rows: [.view("name", cell: nameCell)]))
        apply(sections)
    }

    @objc private dynamic var trimmedName: String {
        (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private dynamic var canImport: Bool {
        isLoaded && !isImporting && ProjectName.validate(trimmedName) == nil
    }

    @objc private dynamic func updateImportButton() {
        importButton.isEnabled = canImport
    }

    @objc private dynamic func setImporting(_ importing: Bool) {
        isImporting = importing
        navigationItem.rightBarButtonItem = importing ? importingIndicator : importButton
        navigationItem.leftBarButtonItem?.isEnabled = !importing
        navigationController?.isModalInPresentation = importing
        tableView.isUserInteractionEnabled = !importing
        updateImportButton()
    }

    @objc private dynamic func startImport() {
        guard canImport else { return }
        let name = trimmedName
        if takenNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            presentNotice(title: "Name Already Used", message: "Another project is already named “\(name)”. Choose another name.") { [weak self] in self?.nameField.becomeFirstResponder() }
            return
        }
        view.endEditing(true)
        setImporting(true)
        Task { [weak self, request] in
            guard let self else { return }
            do {
                let project = try await ProgressCard.run(title: String(localized: "Importing Project…"), message: request.address, cancellable: true, from: self) { update in
                    try await RepositoryImporter.run(request, name: name, update: update)
                }
                NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                SPIndicator.present(title: String(localized: "Project Imported"), preset: .done, haptic: .success)
                close { [onOpen] in onOpen?(project, true) }
            } catch is CancellationError { setImporting(false) } catch {
                setImporting(false)
                report(error)
            }
        }
    }

    @objc private dynamic func report(_ error: Error) {
        if (error as? ApelinError)?.code == .conflict {
            presentNotice(title: "Name Already Used", message: error.readableMessage) { [weak self] in self?.nameField.becomeFirstResponder() }
            return
        }
        guard let failure = error as? RepositoryImportFailure else { presentNotice(title: "Unable to Import", message: error.readableMessage); return }
        let host = URLComponents(string: request.address)?.host?.lowercased() ?? ""
        let needsSignIn = failure.reason == ApelinError.Reason.authenticationRequired.rawValue
        let gitHubSignInMessage = String(localized: "This repository needs a GitHub sign-in. Sign In with GitHub in Settings ▸ Git, then import again.")
        if needsSignIn, host == "github.com", failure.leftProject == nil {
            presentConfirmation(title: "Sign In with GitHub", message: String.LocalizationValue(gitHubSignInMessage), confirmTitle: "Open Settings") { [weak self] in
                if let self {
                    SettingsViewController.presentGit(from: self)
                }
            }
            return
        }
        var message = (needsSignIn && host == "github.com") ? gitHubSignInMessage
            : needsSignIn ? String(localized: "\(host) asks for a sign-in. Give your agent a token for it in a chat, which it saves for Apelin, then import again.")
            : failure.message
        if let left = failure.leftProject {
            message += "\n\n" + String(localized: "Apelin could not remove the project “\(left)”. Delete it in All Projects.")
        }
        presentNotice(title: "Unable to Import", message: message)
    }

    @objc private dynamic func close(then: @escaping () -> Void) {
        isClosed = true
        guard let navigation = navigationController, navigation.presentingViewController != nil else { then(); return }
        navigation.dismiss(animated: true, completion: then)
    }
}
