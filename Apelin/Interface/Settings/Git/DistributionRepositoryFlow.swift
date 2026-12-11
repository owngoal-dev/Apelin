import ApelinProtocol
import SPIndicator
import UIKit

@MainActor
final class DistributionRepositoryFlow {
    @objc private dynamic weak var presenter: UIViewController?
    private let onChange: () -> Void
    @objc private dynamic var isPreparingCreation = false

    init(presenter: UIViewController, onChange: @escaping () -> Void) {
        self.presenter = presenter
        self.onChange = onChange
    }

    @objc dynamic func create(onLoadingChange: @escaping (Bool) -> Void = { _ in }) {
        guard !isPreparingCreation else { return }
        isPreparingCreation = true
        onLoadingChange(true)
        Task { [weak self] in
            guard let self else { onLoadingChange(false); return }
            let answer = try? await ApelinService.app.distributionRepositoryList(repositories: true)
            isPreparingCreation = false
            onLoadingChange(false)
            guard let account = answer?.account, let organizations = answer?.organizations, !organizations.isEmpty else { askName(owner: nil); return }
            let alert = UIAlertController(
                title: String(localized: "Choose an Owner"),
                message: String(localized: "Create the repository on your account or in one of your organizations."), preferredStyle: .alert,
            )
            alert.addAction(UIAlertAction(title: account, style: .default) { [weak self] _ in self?.askName(owner: nil) })
            for org in organizations {
                alert.addAction(UIAlertAction(title: org, style: .default) { [weak self] _ in self?.askName(owner: org) })
            }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            presenter?.present(alert, animated: true)
        }
    }

    @objc private dynamic func askName(owner: String?) {
        let message = owner.map { String(localized: "A public repository in the organization \($0), published with GitHub Pages as a package source.") }
            ?? String(localized: "A public repository on your GitHub account, published with GitHub Pages as a package source.")
        presenter?.presentASCIIInput(
            title: String(localized: "Create Distribution Repository"), message: message,
            text: "packages", placeholder: "packages", accessibilityLabel: String(localized: "Repository Name"),
            confirmTitle: String(localized: "Create"),
        ) { [weak self] name in
            self?.start(work: .distributionCreate, title: String(localized: "Creating Repository"), doneTitle: String(localized: "Repository Ready")) {
                try await ApelinService.app.distributionRepositoryCreate(name: name, owner: owner)
            }
        }
    }

    @objc dynamic func pick() {
        presenter?.navigationController?.pushViewController(DistributionRepositoryPickerController { [weak self] in self?.confirmLink($0) }, animated: true)
    }

    private func confirmLink(_ candidate: DistributionRepositoryCandidate) {
        presenter?.presentConfirmation(
            title: "Link \(candidate.fullName)?",
            message: "Apelin clones it as a project, adds the package index’s files it lacks — a GitHub Pages workflow and an index script — without changing any it has, pushes them, and turns on GitHub Pages.",
            confirmTitle: "Link",
        ) { [weak self] in
            self?.start(work: .distributionLink, title: String(localized: "Linking Repository"), doneTitle: String(localized: "Repository Linked")) {
                try await ApelinService.app.distributionRepositoryLink(fullName: candidate.fullName)
            }
        }
    }

    func confirmUpdate(_ repository: DistributionRepository) {
        presenter?.presentConfirmation(
            title: "Update \(repository.fullName)?",
            message: "This overwrites the repository’s home page, README, icon, GitHub Pages workflow and index script with Apelin’s current template, replacing any changes made to them, then commits and pushes. Packages, depictions and banners stay as they are.",
            confirmTitle: "Update", destructive: true,
        ) { [weak self] in
            self?.start(work: .distributionLink, title: String(localized: "Updating Repository"), doneTitle: String(localized: "Repository Updated")) {
                try await ApelinService.app.distributionRepositoryLink(fullName: repository.fullName, overwrite: true)
            }
        }
    }

    func confirmUnlink(_ repository: DistributionRepository) {
        presenter?.presentConfirmation(
            title: "Unlink \(repository.fullName)?",
            message: "“Distribute…” stops publishing to it. The repository on GitHub and its project stay as they are.",
            confirmTitle: "Unlink", destructive: true,
        ) { [weak self] in
            Task { [weak self] in
                do {
                    try await ApelinService.app.distributionRepositoryUnlink()
                    SPIndicator.present(title: String(localized: "Unlinked"), preset: .done, haptic: .success)
                } catch { self?.presenter?.presentNotice(title: "Unable to Unlink", message: error.readableMessage) }
                self?.onChange()
            }
        }
    }

    private func start(work: EnvironmentTaskProgress.Work, title: String, doneTitle: String, _ request: @escaping () async throws -> TaskHandle) {
        Task { [weak self] in
            guard let self, let navigation = presenter?.navigationController else { return }
            do {
                let handle = try await request()
                let page = EnvironmentTaskController(handle: handle, work: work, title: title, doneTitle: doneTitle)
                page.onFinish = { [weak self] in self?.onChange() }
                var stack = navigation.viewControllers
                if stack.last is DistributionRepositoryPickerController {
                    stack.removeLast()
                }
                navigation.setViewControllers(stack + [page], animated: true)
            } catch { presenter?.presentNotice(title: "Unable to Start", message: error.readableMessage) }
        }
    }
}
