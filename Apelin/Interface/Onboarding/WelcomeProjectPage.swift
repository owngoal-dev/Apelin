// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Table/action-bar layout copied from Irisin's WelcomeRepositoriesController.
import ApelinCore
import ApelinProtocol
import UIKit

final class WelcomeProjectPage: WelcomeListPage {
    private var extensions: [DevelopmentExtension] = [.emptyWorkspace]
    @objc private dynamic var creating = false
    private var loader: Task<Void, Never>?
    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "First Project")
        next { [weak self] in self?.flow.showNotifications() }
        updateRows()
        formList.dataSource.beginLoad()
        loader = Task { [weak self] in
            guard let catalog = try? await ApelinService.app.extensionList(), !Task.isCancelled, let self else { return }
            let usable = catalog.extensions.filter { $0.problems.isEmpty && !$0.templates.isEmpty }
            guard !usable.isEmpty else { return }
            extensions = usable
            updateRows()
        }
    }

    @objc private dynamic func updateRows() {
        let createdID = flow.project == nil ? nil : flow.projectTemplateID
        let sections = [Self.introSection(String(localized: "Pick a template to start your first project. You can also create one later from the sidebar."))]
            + extensions.map { item in
                FormSection(item.id, header: item.displayName, footer: item.kind.templateDescription, rows: item.templates.map { template in
                    let created = template.id == createdID
                    return .value(
                        "template:\(template.id)", title: template.displayName, style: .plain, textLines: 1,
                        accessory: created ? .checkmark : .disclosureIndicator,
                        a11y: created ? FormAccessibility(traits: .selected) : nil,
                        onSelect: { [weak self] in
                            guard let self else { return }
                            if flow.project != nil {
                                flow.showNotifications()
                            } else {
                                create(template: template, kind: item.kind)
                            }
                        },
                    )
                })
            }
        apply(sections)
    }

    private func create(template: TemplateSummary, kind: DevelopmentExtensionKind) {
        guard !creating else { return }
        creating = true
        tableView.isUserInteractionEnabled = false
        Task { [weak self] in
            guard let self else { return }
            defer {
                creating = false
                tableView.isUserInteractionEnabled = true
            }
            do {
                let existing = await (try? ProjectSummary.load()) ?? []
                let draft = ProjectCreationDraft(avoiding: existing.map(\.name))
                let created = try await ApelinService.app.projectCreate(ProjectCreateRequest(templateID: template.id, name: draft.trimmedName, automaticallyName: true))
                NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                flow.project = ProjectSummary(name: created.name, kind: kind, displayName: created.name, projectID: created.projectID, automaticallyNamed: true)
                flow.projectTemplateID = template.id
                updateRows()
                presentNotice(
                    title: "Project Ready",
                    message: String(localized: "Your new project “\(created.name)” is ready. Your agent will give it a better name later."),
                    dismissTitle: "Continue",
                ) { [weak self] in self?.flow.showNotifications() }
            } catch { presentNotice(title: "Unable to Create Project", message: error.readableMessage) }
        }
    }
}

private extension DevelopmentExtension {
    static let emptyWorkspace = DevelopmentExtension(
        id: "wiki.qaq.apelin.workspace", version: "1", kind: .workspace, displayName: String(localized: "Workspace"),
        templates: [TemplateSummary(id: "wiki.qaq.apelin.workspace/empty", displayName: String(localized: "Empty"))],
    )
}

extension DevelopmentExtensionKind {
    var templateDescription: String {
        switch self {
        case .workspace: String(localized: "Start with an empty workspace. No SDK or toolchain is required.")
        case .app: String(localized: "Create UIKit apps with Objective-C or Swift.")
        case .commandLineTool: String(localized: "Build tools that run in a terminal.")
        case .tweak: String(localized: "Customize apps and SpringBoard.")
        case .preferenceBundle: String(localized: "Add settings pages for your tweaks.")
        }
    }
}
