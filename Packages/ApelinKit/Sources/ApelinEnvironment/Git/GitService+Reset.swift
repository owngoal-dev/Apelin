import ApelinCore
import ApelinGit
import ApelinProject
import ApelinProtocol
import Foundation

/// "Remote wins" reset (issue #32): previews what a reset to a remote branch
/// would lose, then resets while settling Apelin's manifest and icon.
public extension GitService {
    typealias ResetTarget = RemoteTarget

    private struct ResetResult: Encodable {
        let remote, branch, commit: String
        let previousHead, backupBranch: String?
        let projectFile: GitProjectFile
    }

    func prepareResetPreview(_ request: GitResetPreviewRequest) throws -> ResetTarget {
        try remoteTarget(projectID: request.projectID, remote: request.remote, branch: request.branch)
    }

    func prepareReset(_ request: GitResetToRemoteRequest) throws -> ResetTarget {
        let target = try remoteTarget(projectID: request.projectID, remote: request.remote, branch: request.branch)
        guard GitRepository.isCommitID(request.expectedRemoteCommit),
              request.expectedHead.map(GitRepository.isCommitID) ?? true
        else { throw ApelinError(.badRequest, "expectedRemoteCommit and expectedHead are commit IDs") }
        if let expected = request.expectedURL, expected != target.url {
            throw ApelinError(.conflict, "\(request.remote) points to \(target.url) now, not \(expected) as shown: nothing was changed")
        }
        return target
    }

    func resetPreview(_ target: ResetTarget, reporter: TaskReporter) throws -> JSONValue {
        reporter.stage("fetching")
        let branch = try Self.mapping {
            try target.repository.fetchBranch(remote: target.remote, branch: target.branch, credentials: credentialLookup, progress: Self.fetchProgress(reporter))
        }
        let plan = try Self.mapping { try target.repository.resetPlan(remote: target.remote, branch: branch) }
        let files = try settledFiles(target, remoteCommit: plan.remoteCommit)
        let listed = GitResetPreview.listed
        return try JSONValue(encoding: GitResetPreview(
            remote: target.remote, url: target.url, branch: branch,
            remoteCommit: plan.remoteCommit, remoteSubject: plan.remoteSubject,
            head: plan.head, currentBranch: plan.currentBranch,
            unrelatedHistories: plan.unrelatedHistories, lostCommitCount: plan.lostCommitCount,
            lostCommits: plan.lostCommits.prefix(listed).map { GitCommitLine(commit: $0.commit, subject: $0.subject) },
            changedFileCount: plan.changedFiles.count,
            changedFiles: plan.changedFiles.prefix(listed).map { GitStatusEntry(path: $0.path, index: $0.index, worktree: $0.worktree) },
            overwrittenFileCount: plan.overwrittenFiles.count,
            overwrittenFiles: Array(plan.overwrittenFiles.prefix(listed)),
            projectFile: files.file, upToDate: plan.upToDate,
        ))
    }

    func reset(_ target: ResetTarget, _ request: GitResetToRemoteRequest, reporter: TaskReporter) throws -> JSONValue {
        reporter.stage("fetching")
        _ = try Self.mapping {
            try target.repository.fetchBranch(remote: target.remote, branch: request.branch, credentials: credentialLookup, progress: Self.fetchProgress(reporter))
        }
        try reporter.checkCancelled()
        let files = try settledFiles(target, remoteCommit: request.expectedRemoteCommit)
        reporter.stage("resetting")
        let backupAuthor = (try? author(name: nil, email: nil, repository: target.repository))
            ?? GitSignature(name: "Apelin", email: "apelin@localhost.invalid")
        let result = try Self.mapping {
            try target.repository.reset(
                toRemote: target.remote, branch: request.branch,
                expectedRemoteCommit: request.expectedRemoteCommit, expectedHead: request.expectedHead,
                backupAuthor: backupAuthor, settled: files.settled, excluding: files.excluded,
            )
        }
        return try JSONValue(encoding: ResetResult(
            remote: target.remote, branch: result.branch, commit: result.commit,
            previousHead: result.previousHead, backupBranch: result.backupBranch, projectFile: files.file,
        ))
    }

    /// Settles `apelin-project.json` (preserving project identity) and `apelin-icon.png`
    /// against `remoteCommit`, excluding files the remote lacks.
    private func settledFiles(_ target: ResetTarget, remoteCommit: String) throws -> (settled: [String: Data], excluded: [String], file: GitProjectFile) {
        var settled: [String: Data] = [:]
        var excluded: [String] = []
        var file = GitProjectFile.project
        for name in [RepositoryManifest.fileName, "apelin-icon.png"] {
            let theirs = try Self.mapping { try target.repository.fileContents(name, inCommit: remoteCommit) }
            if let theirs, name == RepositoryManifest.fileName {
                let manifest = RepositoryManifest(ownID: target.project.projectID, mayTakeTheirs: target.project.projectID == nil, root: target.project.root, projects: projects)
                settled[name] = try manifest.settle(theirs)
                file = manifest.file
            } else if theirs == nil, let ours = try? ProjectFiles.read(name, in: target.project.root) {
                settled[name] = ours
                excluded.append("/" + name)
            }
        }
        return (settled, excluded, file)
    }
}
