import ApelinProtocol
import UIKit

final class ProjectPickerController: FormTableController {
    var onPick: ((ProjectSummary) -> Void)?
    var onCreate: ((ProjectSummary, _ firstPrompt: String) -> Void)?
    var onDelete: ((ProjectSummary) async throws -> Void)?

    private var projects: [ProjectSummary]
    @objc private dynamic var current: String?

    init(projects: [ProjectSummary], current: String?) {
        self.projects = projects
        self.current = current
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(reloadProjects), name: .apelinProjectsChanged, object: nil)
        title = String(localized: "Projects")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = .icon(systemName: "plus", label: String(localized: "New Project")) { [weak self] in self?.openNewProject() }
        applyProjects()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadProjects(forceRefresh: false)
    }

    @objc private dynamic func reloadProjects() {
        loadProjects(forceRefresh: true)
    }

    private func loadProjects(forceRefresh: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                projects = try await ProjectSummary.load(forceRefresh: forceRefresh)
                applyProjects()
            } catch { presentNotice(title: "Projects Unavailable", message: error.readableMessage) }
        }
    }

    @objc private dynamic func openNewProject() {
        let page = NewProjectController()
        page.onCreate = { [weak self] project, firstPrompt in
            if let firstPrompt, let onCreate = self?.onCreate {
                onCreate(project, firstPrompt)
            } else {
                self?.onPick?(project)
            }
        }
        navigationController?.pushViewController(page, animated: true)
    }

    @objc private dynamic func applyProjects() {
        let kinds: [DevelopmentExtensionKind] = [.workspace, .app, .tweak, .commandLineTool, .preferenceBundle]
        let sections: [FormSection] = kinds.compactMap { kind in
            let matches = projects.filter { $0.kind == kind }.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
            guard !matches.isEmpty else { return nil }
            return FormSection(kind.rawValue, header: kind.displayName, rows: matches.map { project in
                let isOpen = project.name == current
                return .value(
                    project.name, title: project.displayTitle, style: .plain,
                    image: ProjectIcon.image(for: project).map { .rendered($0, id: "proj:\(project.name)") }, imageMaxSize: 36, reserveImageSize: true,
                    textLines: 1, accessory: isOpen ? .checkmark : .none,
                    a11y: FormAccessibility(label: project.displayTitle, traits: isOpen ? [.button, .selected] : .button, isElement: true),
                    swipe: { [weak self] in
                        .destructive(String(localized: "Delete"), fullSwipe: false) { done in done(false); self?.confirmDelete(project) }
                    },
                    menu: { [weak self] in
                        UIMenu(children: [
                            UIAction(title: String(localized: "Rename Project…"), image: UIImage(systemName: "pencil")) { [weak self] _ in
                                if let self {
                                    ProjectActions.rename(project.name, from: self)
                                }
                            },
                            UIAction(title: String(localized: "Delete"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                                self?.confirmDelete(project)
                            },
                        ])
                    },
                ) { [weak self] in
                    guard let self else { return }
                    dismiss(animated: true) { [onPick] in onPick?(project) }
                }
            })
        }
        tableView.backgroundView = projects.isEmpty ? EmptyStateView(
            symbolName: "folder.fill", title: String(localized: "No Projects Yet"), text: String(localized: "Tap “+” to create a project."),
        ) : nil
        apply(sections)
    }

    private func confirmDelete(_ project: ProjectSummary) {
        presentConfirmation(
            title: "Delete Project?",
            message: "This permanently deletes “\(project.displayTitle)” and its files and chats from this device.",
            confirmTitle: "Delete", destructive: true,
        ) { [weak self] in
            guard let self, let onDelete else { return }
            setDeleting(true)
            Task {
                defer { self.setDeleting(false) }
                do {
                    try await onDelete(project)
                    self.projects.removeAll { $0.name == project.name }
                    if self.current == project.name {
                        self.current = nil
                    }
                    self.applyProjects()
                } catch { self.presentNotice(title: "Unable to Delete Project", message: error.readableMessage) }
            }
        }
    }

    @objc private dynamic func setDeleting(_ deleting: Bool) {
        navigationController?.isModalInPresentation = deleting
        tableView.isUserInteractionEnabled = !deleting
        navigationItem.leftBarButtonItem?.isEnabled = !deleting
        navigationItem.rightBarButtonItem?.isEnabled = !deleting
    }
}
