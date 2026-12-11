import enum ApelinProtocol.AgentToolName
import struct ApelinProtocol.GitBranchComparison
import enum ApelinProtocol.GitRemoteName
import enum ApelinProtocol.GitRemoteURL
import Foundation
import KWWKAI

/// Remote validation (#32), force-push/squash planning (#29), and reset-to-remote preview (#32).
enum GitRemoteTools {
    static let namingRemote: Set<AgentToolName> = [.gitFetch, .gitPull, .gitPush, .gitResetToRemote]

    static func checkName(_ name: String?) throws {
        guard let name else { return }
        if GitRemoteName.looksLikeAddress(name) {
            throw ToolArgumentError("“\(name)” is an address, not a remote's name: a remote is a name such as origin. To use that repository, add it with git_remote_set (a name and this url), or point an existing remote there, then name the remote here.")
        }
        if let problem = GitRemoteName.existingProblem(name) {
            throw ToolArgumentError(problem)
        }
    }

    static func checkSet(_ arguments: JSONValue) throws {
        let name = try arguments.requireString("name")
        try checkName(name)
        if let problem = GitRemoteName.problem(name) {
            throw ToolArgumentError(problem)
        }
        if let problem = try GitRemoteURL.problem(arguments.requireString("url")) {
            throw ToolArgumentError("Nothing was changed: \(problem)")
        }
    }
}

extension ToolRunner {
    enum ForcePushPlan {
        case force(ForcePushApproval)
        case unforced(String)
    }

    func forcePush(_ target: GitPushTarget) async throws -> ForcePushPlan {
        guard let branch = target.branch else {
            throw ToolFailure(message: "Nothing was pushed: no branch is checked out, so name the branch to force-push.")
        }
        let fetched: GitTaskToolResponse
        do { fetched = try await host.gitFetch(remote: target.remote, branch: branch) }
        catch {
            throw ToolFailure(message: "Nothing was pushed: a forced push first fetches \(target.remote) to show the user what it would overwrite, and that failed. \(error.localizedDescription) A forced push goes to a remote the project already has.")
        }
        guard let comparison = fetched.comparison else {
            throw ToolFailure(message: "Nothing was pushed: the fetch did not say what \(target.remote) has for \(branch).")
        }
        return try Self.forcePushPlan(comparison, target: target, projectID: project.id)
    }

    static func forcePushPlan(_ comparison: GitBranchComparison, target: GitPushTarget, projectID: String) throws -> ForcePushPlan {
        let branch = comparison.branch
        if let url = target.url, url != comparison.pushURL {
            let actual = comparison.pushURL ?? "an address Apelin does not push to"
            throw ToolFailure(message: "Nothing was pushed: \(target.remote) pushes to \(actual), not \(url). A forced push goes to the remote as the project has it: name the remote that points to \(url), or leave url out.")
        }
        guard let expected = comparison.remote else {
            return .unforced("\(target.remote) has no branch \(branch), so nothing there is overwritten: it is pushed without force, as a new branch.")
        }
        guard comparison.remoteOnlyCount > 0 else {
            return .unforced("\(target.remote)'s \(branch), at \(ApprovalPolicy.shortCommit(expected)), is already part of this \(branch), so nothing on it is lost: it is pushed without force.")
        }
        guard let pushURL = comparison.pushURL else {
            throw ToolFailure(message: "Nothing was pushed: \(target.remote) does not push to an HTTPS address, which is the only kind Apelin pushes to.")
        }
        return .force(ForcePushApproval(
            projectID: projectID, remote: target.remote, url: pushURL, branch: branch,
            expectedCommit: expected, localCommit: comparison.local, localSubject: comparison.localSubject,
            overwritten: comparison.remoteOnly, overwrittenCount: comparison.remoteOnlyCount,
        ))
    }

    static func forcedPushNote(_ force: ForcePushApproval) -> String {
        let commits = force.overwrittenCount == 1 ? "1 commit" : "\(force.overwrittenCount) commits"
        return "Forced: \(force.remote)'s \(force.branch) was at \(force.expectedCommit) and is at \(force.localCommit) now; \(commits) that only it had are no longer on the branch. Tell the user, naming both commits."
    }

    func squashPlan(_ arguments: JSONValue) async throws -> SquashApproval {
        let message = try arguments.requireString("message").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { throw ToolArgumentError("Nothing was squashed: the message is empty.") }
        let count = arguments.argInt("count")
        let base = arguments.argNonEmptyString("base")
        guard (count == nil) != (base == nil) else {
            throw ToolArgumentError("Nothing was squashed: give count or base, one of the two.")
        }
        let preview = try await host.gitSquash(base: base, count: count, preview: true)
        return SquashApproval(
            projectID: project.id, branch: preview.branch, base: preview.base,
            expectedHead: preview.previousHead, message: message,
            commits: preview.commits, count: preview.count, upstream: preview.upstream, published: preview.published,
        )
    }

    func squash(_ plan: SquashApproval?) async throws -> GitSquashToolResponse {
        guard let plan else { throw ToolArgumentError("Nothing was squashed: what to combine could not be read.") }
        let squashed = try await host.gitSquash(base: plan.base, message: plan.message, expectedHead: plan.expectedHead, preview: false)
        var note = "Squashed \(squashed.count) commits on \(squashed.branch) into \(squashed.commit ?? "one"). The old head, \(squashed.previousHead), stays in the branch's reflog."
        if let upstream = squashed.upstream, squashed.published > 0 {
            note += " \(upstream) still has the old commits: publishing this needs git_push with force_with_lease, only if the user asks for that forced push."
        }
        return GitSquashToolResponse(squashed: squashed, note: note)
    }

    func resetToAsk(_ arguments: JSONValue) async throws -> ResetToRemoteApproval {
        let remote = arguments.argNonEmptyString("remote") ?? "origin"
        let preview: GitResetPreviewToolResponse
        do { preview = try await host.gitResetPreview(remote: remote, branch: arguments.argNonEmptyString("branch")) }
        catch let failure as ToolFailure { throw ToolFailure(message: "Nothing was changed: " + failure.message) }
        let reset = preview.approval
        guard !preview.upToDate else {
            throw ToolArgumentError("Nothing to do: the project already is \(reset.remote)/\(reset.branch) at \(reset.remoteCommit.prefix(7)), with no local change.")
        }
        return reset
    }
}
