import ApelinCore
import UIKit

/// What a conversation loads besides Apelin's own prompt (issue #74).
final class ConversationInstructionsController: FormTableController {
    private struct Reading: Sendable {
        var allChats: CustomInstructionsStore.Loaded
        var project: CustomInstructionsStore.Loaded?
        var fileName: String?
        var fileText = ""
    }

    private let projectID, projectFolder: String?
    private let store = CustomInstructionsStore(root: DataFolder.app.root)
    private var loader: Task<Void, Never>?

    @objc dynamic static func menuAction(projectID: String?, projectFolder: String?, from presenter: UIViewController) -> UIAction {
        UIAction(title: String(localized: "Custom Instructions…"), image: UIImage(systemName: "text.badge.checkmark")) { [weak presenter] _ in
            presenter?.presentPageAsFormSheet(ConversationInstructionsController(projectID: projectID, projectFolder: projectFolder))
        }
    }

    init(projectID: String?, projectFolder: String?) {
        self.projectID = projectID.flatMap { CustomInstructionsStore.isProjectKey($0) ? $0 : nil }
        self.projectFolder = projectFolder
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Custom Instructions")
        navigationItem.backButtonDisplayMode = .minimal
        apply([FormSection("allChats", header: String(localized: "All Chats"), rows: [.waiting()])], animatingDifferences: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadInstructions()
    }

    @objc private dynamic func reloadInstructions() {
        loader?.cancel()
        formDataSource.beginLoad()
        let (store, projectID) = (store, projectID)
        let projectRoot = projectFolder.flatMap { try? ProjectActions.directory(named: $0) }
        loader = Task { [weak self] in
            do {
                let reading = try await Task.detached { () -> Reading in
                    var reading = try Reading(allChats: store.load(.allChats))
                    if let projectID {
                        reading.project = try store.load(.project(projectID))
                    }
                    if let projectRoot, let found = ProjectInstructionsFile.read(projectRoot: projectRoot) {
                        reading.fileName = found.file
                        reading.fileText = found.text
                    }
                    return reading
                }.value
                guard !Task.isCancelled, let self else { return }
                show(reading)
            } catch {
                guard !Task.isCancelled, let self else { return }
                presentNotice(title: "Unable to Load Instructions", message: "Close this page and try again.")
            }
        }
    }

    private func show(_ reading: Reading) {
        let footer = projectFolder == nil
            ? String(localized: "Your agent reads these when a chat starts, and an open chat picks up changes with your next message. They can’t change approvals or Apelin’s rules.")
            : String(localized: "Your agent reads these when a chat starts, and an open chat picks up changes with your next message. This project’s instructions come before those for all chats, and both before AGENTS.md or CLAUDE.md. None of them can change approvals or Apelin’s rules.")

        func scopeRow(id: String, scope: InstructionsScope, text: String?) -> FormRow {
            .value(
                id, title: text ?? String(localized: "None"), style: .subtitle,
                textColor: text == nil ? .secondaryLabel : nil, textLines: text == nil ? nil : 4, accessory: .disclosureIndicator,
                swipe: text.map { saved in
                    { [weak self] in
                        .destructive(String(localized: "Clear"), symbol: nil) { done in
                            done(false)
                            self?.confirmClearingInstructions(project: scope != .allChats) { [weak self] in self?.clear(scope, replacing: saved) }
                        }
                    }
                },
                onSelect: { [weak self] in self?.navigationController?.pushViewController(InstructionsEditorController(scope: scope), animated: true) },
            )
        }

        var sections = [FormSection(
            "allChats", header: String(localized: "All Chats"), footer: projectFolder == nil ? footer : nil,
            rows: [scopeRow(id: "allChats", scope: .allChats, text: reading.allChats.text.isEmpty ? nil : reading.allChats.text)],
        )]
        if projectFolder != nil {
            if let project = reading.project, let projectID {
                sections.append(FormSection("project", header: String(localized: "This Project"), rows: [
                    scopeRow(id: "project", scope: .project(projectID), text: project.text.isEmpty ? nil : project.text),
                ]))
            }
            let fileRow: FormRow = reading.fileName.map { name in
                .value("file", title: name, detail: reading.fileText, style: .subtitle, detailColor: .secondaryLabel, detailLines: 4, accessory: .disclosureIndicator, onSelect: { [weak self] in
                    self?.navigationController?.pushViewController(ChatCompactionController(summary: reading.fileText, title: name), animated: true)
                })
            } ?? .value("file", title: String(localized: "No AGENTS.md or CLAUDE.md"), style: .subtitle, textColor: .secondaryLabel)
            sections.append(FormSection("file", header: String(localized: "Project Folder"), footer: footer, rows: [fileRow]))
        }
        apply(sections)
        if reading.allChats.setAside != nil || reading.project?.setAside != nil {
            presentNotice(title: "Instructions Couldn’t Be Read", message: "The previous copy was kept aside, so you can write your instructions again here.")
        }
    }

    private func clear(_ scope: InstructionsScope, replacing text: String) {
        let store = store
        Task { [weak self] in
            do { try await Task.detached { try store.save("", for: scope, replacing: text) }.value } catch { self?.presentInstructionsError(error) }
            self?.reloadInstructions()
        }
    }
}
