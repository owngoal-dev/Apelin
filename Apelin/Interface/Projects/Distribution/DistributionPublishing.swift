import ApelinCore
import ApelinProtocol
import SPIndicator
import UIKit

@MainActor
enum DistributionPublishing {
    struct Item {
        var path: String?
        var digest, version, title: String

        init(path: String?, digest: String, packageID: String, version: String, bootstrap: BuildBootstrap) {
            self.path = path
            self.digest = digest
            self.version = version
            title = "\(packageID) \(version) (\(bootstrap.rawValue))"
        }
    }

    private struct ReleaseDraft {
        var projectID, tag, commit: String
        var files: [(path: String, digest: String)]
        var titles: [String]
    }

    static func share(_ item: Item, from presenter: UIViewController, anchor: any UIPopoverPresentationControllerSourceItem, onShared: @escaping () -> Void = {}) async {
        do {
            let file = try await Task.detached { try DistributionPackages.verify(path: item.path, digest: item.digest) }.value
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceItem = anchor
            sheet.completionWithItemsHandler = { _, completed, _, _ in
                guard completed else { return }
                SharedPackages.record(item.digest)
                onShared()
            }
            presenter.present(sheet, animated: true)
        } catch { presenter.presentNotice(title: "Unable to Share", message: error.readableMessage) }
    }

    static func publish(_ items: [Item], from presenter: UIViewController) async {
        do {
            guard let linked = try await ApelinService.app.distributionRepositoryList(repositories: false).linked else {
                openGitSettings(indicator: String(localized: "No Package Repository"), from: presenter)
                return
            }
            let files = try await verify(items)
            let packages = items.map(\.title).joined(separator: "\n")
            presenter.presentConfirmation(
                title: "Publish to \(linked.fullName)?",
                message: "\(packages)\n\nEach package goes into the repository’s debs folder as it was built, in one commit that is pushed. Devices with \(linked.sourceURL) see the update within a few minutes.",
                confirmTitle: "Publish",
            ) { [weak presenter] in
                Task { [weak presenter] in
                    do {
                        let handle = try await ApelinService.app.distributionPublish(files: files.map(\.path), digests: files.map(\.digest), repository: linked.fullName)
                        let page = EnvironmentTaskController(handle: handle, work: .distributionPublish, title: String(localized: "Publishing Package"), doneTitle: String(localized: "Published"))
                        presenter?.navigationController?.pushViewController(page, animated: true)
                    } catch { presenter?.presentNotice(title: "Unable to Publish", message: error.readableMessage) }
                }
            }
        } catch { presenter.presentNotice(title: "Unable to Publish", message: error.readableMessage) }
    }

    static func release(_ items: [Item], projectName: String, from presenter: UIViewController) async {
        do {
            let settings = try await ApelinService.app.gitSettings()
            guard settings.credentials.contains(where: { $0.host == "github.com" }) else {
                openGitSettings(indicator: String(localized: "Sign In with GitHub First"), from: presenter)
                return
            }
            let versions = Set(items.map(\.version))
            guard versions.count == 1, let version = versions.first else {
                presenter.presentNotice(title: "Packages of Different Versions", message: "A release holds one version of a package. Choose packages of the same version.")
                return
            }
            guard let tag = DistributionReleaseRequest.tag(forVersion: version) else {
                presenter.presentNotice(title: "Unsupported Version", message: "The release tag is v followed by the version, which can use only letters, digits, periods, hyphens and underscores. Change version \(version), then build again.")
                return
            }
            let project = try await DistributionProject.resolve(named: projectName)
            guard let commit = try await ApelinService.app.gitStatus(projectID: project.id).head else {
                presenter.presentNotice(title: "No Commit to Release", message: "Commit this project and push it to GitHub, then publish the release.")
                return
            }
            let files = try await verify(items)
            let remotes = try await ApelinService.app.gitRemoteList(projectID: project.id).remotes
            let draft = ReleaseDraft(projectID: project.id, tag: tag, commit: commit, files: files, titles: items.map(\.title))
            let ordered = remotes.filter { $0.name == "origin" } + remotes.filter { $0.name != "origin" }
            if let repository = ordered.lazy.compactMap({ $0.url.flatMap(GitHubName.fullName(remoteURL:)) }).first {
                confirm(draft, repository: repository, from: presenter)
            } else {
                askRepository(from: presenter) { [weak presenter] repository in
                    if let presenter {
                        confirm(draft, repository: repository, from: presenter)
                    }
                }
            }
        } catch { presenter.presentNotice(title: "Unable to Publish Release", message: error.readableMessage) }
    }

    private static func verify(_ items: [Item]) async throws -> [(path: String, digest: String)] {
        try await Task.detached {
            try items.map { try (DistributionPackages.verify(path: $0.path, digest: $0.digest).path, $0.digest) }
        }.value
    }

    private static func openGitSettings(indicator: String, from presenter: UIViewController) {
        guard presenter.presentedViewController == nil else { return }
        SPIndicator.present(title: indicator, preset: .error, haptic: .warning)
        SettingsViewController.presentGit(from: presenter)
    }

    private static func askRepository(from presenter: UIViewController, then: @escaping @MainActor (String) -> Void) {
        presenter.presentASCIIInput(
            title: String(localized: "GitHub Repository"),
            message: String(localized: "This project has no GitHub remote. Enter the repository to publish to as owner/name. This project’s commit must already be pushed there."),
            placeholder: "owner/name", accessibilityLabel: String(localized: "GitHub Repository"),
            confirmTitle: String(localized: "Continue"),
        ) { [weak presenter] name in
            guard GitHubName.isFullName(name) else {
                presenter?.presentNotice(title: "Invalid Repository", message: "Enter the repository as owner/name, such as octocat/hello-world.")
                return
            }
            then(name)
        }
    }

    private static func confirm(_ draft: ReleaseDraft, repository: String, from presenter: UIViewController) {
        let packages = draft.titles.joined(separator: "\n")
        let commit = String(draft.commit.prefix(7))
        presenter.presentConfirmation(
            title: "Publish \(draft.tag) to GitHub?",
            message: "\(packages)\n\nThe release \(draft.tag) of \(repository) is tagged at commit \(commit), which must already be on GitHub. Each package is uploaded as it was built, with a SHA256SUMS file.",
            confirmTitle: "Publish",
        ) { [weak presenter] in
            guard let presenter else { return }
            start(draft, repository: repository, from: presenter)
        }
    }

    private static func start(_ draft: ReleaseDraft, repository: String, from presenter: UIViewController) {
        Task { [weak presenter] in
            guard let presenter else { return }
            do {
                let result: DistributionReleaseResult = try await TaskRunner.runEnvironmentTask(
                    title: String(localized: "Publishing to GitHub…"), message: "\(repository) \(draft.tag)",
                    work: .distributionRelease, cancellable: true, from: presenter,
                    start: {
                        try await ApelinService.app.distributionRelease(DistributionReleaseRequest(
                            projectID: draft.projectID, repository: repository, files: draft.files.map(\.path),
                            digests: draft.files.map(\.digest), tag: draft.tag, commit: draft.commit,
                        ))
                    },
                    status: { ProgressCard.Status(subtitle: $0.stage.map(EnvironmentTaskProgress.activeTitle(of:)) ?? "") },
                    onEvent: { event, result in
                        if event.kind == "result" {
                            result = try? event.payload?.decode(DistributionReleaseResult.self)
                        } else if event.kind == TaskEvent.stateKind, let value = event.payload?["result"] {
                            result = (try? value.decode(DistributionReleaseResult.self)) ?? result
                        }
                    },
                    finish: { progress, result in
                        guard progress.state == .succeeded, let result else { throw ApelinError(.internal, progress.outcomeMessage) }
                        return result
                    },
                )
                let summary = (result.uploaded.isEmpty && result.checksums == "unchanged" && !result.created)
                    ? String(localized: "The release \(result.tag) of \(result.repository) already had these packages.")
                    : String(localized: "The release \(result.tag) of \(result.repository) is published.")
                let message = ([summary] + result.warnings).joined(separator: "\n\n")
                if let url = URL(string: result.url), url.scheme?.lowercased() == "https" {
                    presenter.presentConfirmation(title: "Release Published", message: String.LocalizationValue(message), cancelTitle: "Done", confirmTitle: "Open Release") {
                        UIApplication.shared.open(url)
                    }
                } else {
                    presenter.presentNotice(title: "Release Published", message: message)
                }
            } catch is CancellationError {} catch {
                presenter.presentNotice(title: "Unable to Publish Release", message: error.readableMessage)
            }
        }
    }
}
