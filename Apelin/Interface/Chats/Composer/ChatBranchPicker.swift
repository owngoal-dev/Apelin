import ApelinCore
import ApelinProtocol
import UIKit

/// The composer's branch button: names the branch a chat's project is on, and switches it (issue #121).
@MainActor
final class ChatBranchPicker {
    private let bar: ComposerModelBar
    private weak var page: UIViewController?
    private let isAgentWorking: (_ project: String) -> Bool
    private var project: String?
    private var labels: [String: String] = [:]
    private var agentWasWorking = false
    private var reading: Task<Void, Never>?
    private var isSwitching = false {
        didSet { bar.branchButton.isEnabled = !isSwitching }
    }

    init(bar: ComposerModelBar, page: UIViewController, isAgentWorking: @escaping (_ project: String) -> Bool) {
        self.bar = bar
        self.page = page
        self.isAgentWorking = isAgentWorking
        bar.branchButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self, let project else { completion([]); return }
            Task { await completion(self.menu(of: project)) }
        }])
    }

    /// Follows the chat on screen. The branch is read again when a chat opens and when the agent's turn in its project ends.
    func show(_ project: String?, isOpening: Bool = false) {
        let isWorking = project.map(isAgentWorking) ?? false
        let turnEnded = agentWasWorking && !isWorking && project == self.project
        agentWasWorking = isWorking
        guard isOpening || turnEnded || project != self.project else { return }
        self.project = project
        refresh()
    }

    func refresh() {
        reading?.cancel()
        guard let project, Self.hasRepository(project) else {
            bar.setBranch(nil)
            return
        }
        bar.setBranch(labels[project])
        reading = Task { [weak self] in
            _ = try? await self?.read(project)
        }
    }

    private func read(_ project: String) async throws -> GitBranchListResponse {
        do {
            let list = try await ApelinService.app.gitBranches(projectID: Self.projectID(of: project))
            try Task.checkCancellation()
            setLabel(Self.label(of: list), for: project)
            return list
        } catch {
            if (error as? ApelinError)?.reason == .notARepository {
                setLabel(nil, for: project)
            }
            throw error
        }
    }

    private func setLabel(_ label: String?, for project: String) {
        labels[project] = label
        if project == self.project {
            bar.setBranch(label)
        }
    }

    private static func label(of list: GitBranchListResponse) -> String {
        list.branch ?? list.head.map { String(localized: "Detached at \(String($0.prefix(7)))") } ?? String(localized: "Branch")
    }

    private static func hasRepository(_ project: String) -> Bool {
        DataFolder.app.project(named: project).map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(".git").path) } ?? false
    }

    private static func projectID(of project: String) async -> String {
        await (try? ProjectSummary.load())?.first { $0.name == project }?.projectID ?? project
    }

    // MARK: - Menu

    private func menu(of project: String) async -> [UIMenuElement] {
        let list: GitBranchListResponse
        do {
            list = try await read(project)
        } catch {
            return [UIAction(title: String(localized: "Branches Unavailable"), subtitle: error.readableMessage, attributes: .disabled) { _ in }]
        }
        let isWorking = isAgentWorking(project)
        var sections: [UIMenuElement] = []
        if isWorking {
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(
                    title: String(localized: "Agent Is Working"), subtitle: String(localized: "You can switch branches when it finishes."),
                    attributes: .disabled,
                ) { _ in },
            ]))
        }
        let current = UIAction(title: Self.label(of: list), state: .on) { _ in }
        let others = BranchMenuTree.items(for: list.branches.filter { $0 != list.branch })
        sections.append(UIMenu(options: .displayInline, children: [current] + elements(others, remote: nil, project: project, isEnabled: !isWorking)))
        if !list.remotes.isEmpty {
            sections.append(UIMenu(title: String(localized: "Remote Branches"), options: .displayInline, children: list.remotes.map { remote in
                UIMenu(
                    title: remote.name, image: UIImage(systemName: "cloud"),
                    children: elements(BranchMenuTree.items(for: remote.branches), remote: remote.name, project: project, isEnabled: !isWorking),
                )
            }))
        }
        sections.append(UIMenu(options: .displayInline, children: [
            UIAction(title: String(localized: "New Branch…"), image: UIImage(systemName: "plus"), attributes: isWorking ? .disabled : []) { [weak self] _ in
                self?.nameNewBranch(in: project)
            },
        ]))
        return sections
    }

    private func elements(_ items: [BranchMenuTree], remote: String?, project: String, isEnabled: Bool) -> [UIMenuElement] {
        items.map { item in
            switch item {
            case let .branch(name, title):
                UIAction(title: title, attributes: isEnabled ? [] : .disabled) { [weak self] _ in
                    self?.change(project, failureTitle: "Unable to Switch Branches") { GitBranchSwitchRequest(projectID: $0, branch: name, remote: remote) }
                }
            case let .folder(title, items):
                UIMenu(title: title, image: UIImage(systemName: "folder"), children: elements(items, remote: remote, project: project, isEnabled: isEnabled))
            }
        }
    }

    // MARK: - Switching

    private func nameNewBranch(in project: String) {
        page?.presentTextInput(
            title: "New Branch", message: "The branch starts from where the project is now. Changes you have not committed stay in the project.",
            placeholder: "Branch Name", doneTitle: "Create",
        ) { [weak self] text in
            let name = text.split(whereSeparator: \.isWhitespace).joined(separator: "-")
            guard !name.isEmpty else { return }
            self?.change(project, failureTitle: "Unable to Create Branch") { GitBranchSwitchRequest(projectID: $0, branch: name, create: true) }
        }
    }

    private func change(_ project: String, failureTitle: String.LocalizationValue, _ request: @escaping (_ projectID: String) -> GitBranchSwitchRequest) {
        guard !isSwitching else { return }
        // A turn may have started while the menu was open.
        guard !isAgentWorking(project) else {
            page?.presentNotice(title: failureTitle, message: "Your agent is working in this project. Try again when it finishes.")
            return
        }
        isSwitching = true
        Task {
            do {
                let response = try await ApelinService.app.gitSwitchBranch(request(Self.projectID(of: project)))
                setLabel(response.branch, for: project)
                ProjectSummary.invalidateCache()
            } catch {
                page?.presentNotice(title: failureTitle, message: Self.explanation(of: error))
            }
            isSwitching = false
            refresh()
        }
    }

    private static func explanation(of error: Error) -> String {
        guard (error as? ApelinError)?.reason == .uncommittedChanges else { return error.readableMessage }
        // The worker's sentence is in English and ends with the files, which are all that is left to say.
        let message = error.readableMessage
        let files = message.range(of: ": ", options: .backwards).map { String(message[$0.upperBound...]) } ?? message
        return String(localized: "Some files have changes that the other branch would overwrite. Ask your agent to commit or discard them, then try again.") + "\n\n" + files
    }
}
