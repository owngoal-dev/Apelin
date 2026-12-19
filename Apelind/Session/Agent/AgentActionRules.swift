import ApelinCore
import ApelinProtocol
import Foundation

// Consolidated host-side authorization rules for agent actions.

private func matches(_ detail: JSONValue, _ pairs: [(String, String?)]) -> Bool {
    pairs.allSatisfy { detail[$0]?.stringValue == $1 }
}

private func packagesCover(_ detail: JSONValue, files: [String], digests: [String]) -> Bool {
    guard digests.count == files.count, case let .array(packages)? = detail["packages"], packages.count == files.count else {
        return false
    }
    return zip(packages, zip(files, digests)).allSatisfy { $0["file"]?.stringValue == $1.0 && $0["digest"]?.stringValue == $1.1 }
}

private func verifyBuiltArtifacts(
    files: [String], digests: [String], projectID: String?, artifacts: ArtifactRegistry, verb: String, scope: String,
) async -> ApelinError? {
    for (file, digest) in zip(files, digests) {
        guard let built = await artifacts.artifact(path: file), InstallDigest.normalized(digest) == built.digest,
              projectID == nil || built.projectID == projectID
        else {
            return ApelinError(.denied, "an agent \(verb) only packages \(scope) builds made, as they made them: \((file as NSString).lastPathComponent) is not one with that digest; build it again with apelin_project_build")
        }
    }
    return nil
}

private func packageCountPhrase(_ count: Int) -> String {
    count == 1 ? "this package" : "these \(count) packages"
}

enum AgentEnvironmentRules {
    static let setupTool = AgentToolName.toolchainSetup.rawValue
    static let importTool = AgentToolName.sdkImport.rawValue

    static func refusal(_ setup: ToolchainSetupRequest, descriptorCount: Int) -> ApelinError? {
        guard descriptorCount == 0, case let .appleCatalog(productID?) = setup.source, !productID.isEmpty else {
            return ApelinError(.denied, "an agent sets up a toolchain only from Apple's catalog, naming its product")
        }
        return nil
    }

    static func refusal(_ request: SDKImportRequest, descriptorCount: Int) -> ApelinError? {
        guard descriptorCount == 0, case let .repository(url, branch) = request.source, !branch.isEmpty else {
            return ApelinError(.denied, "an agent imports an SDK only from an SDK source's repository")
        }
        guard let p = URLComponents(string: url), p.scheme?.lowercased() == "https", p.host?.isEmpty == false,
              p.user == nil, p.password == nil, p.query == nil, p.fragment == nil
        else {
            return ApelinError(.denied, "an SDK source is an HTTPS address with no credentials, query or fragment")
        }
        return nil
    }

    static func covers(_ setup: ToolchainSetupRequest, asked: JSONValue) -> Bool {
        guard case let .appleCatalog(productID?) = setup.source,
              let detail = AgentApprovals.detail(asked, tool: .toolchainSetup, key: "toolchainSetup"),
              detail["productID"]?.stringValue == productID,
              case let .array(components)? = detail["components"]
        else { return false }
        return Set(components.compactMap(\.stringValue)) == Set(setup.components.map(\.rawValue))
    }

    static func covers(_ request: SDKImportRequest, asked: JSONValue) -> Bool {
        guard case let .repository(url, branch) = request.source,
              let detail = AgentApprovals.detail(asked, tool: .sdkImport, key: "sdkImport")
        else { return false }
        return matches(detail, [("url", url), ("branch", branch)])
    }

    static func authorize(_ request: WireRequest, descriptorCount: Int, entry: AgentSessionTable.Entry?, registry: TaskRegistry) async throws {
        guard let entry else { throw ApelinError(.denied, "no agent session for this worker") }
        let covers: (JSONValue) -> Bool
        switch request.operation {
        case .toolchainSetup:
            let setup = try request.decode(ToolchainSetupRequest.self)
            if let refusal = refusal(setup, descriptorCount: descriptorCount) {
                throw refusal
            }
            covers = { Self.covers(setup, asked: $0) }
        case .sdkImport:
            let sdkImport = try request.decode(SDKImportRequest.self)
            if let refusal = refusal(sdkImport, descriptorCount: descriptorCount) {
                throw refusal
            }
            covers = { Self.covers(sdkImport, asked: $0) }
        default: return
        }
        guard entry.mode.asks else { return }
        guard await AgentApprovals.spend(entry: entry, registry: registry, covers: covers) else {
            throw ApelinError(.denied, "approval required: the user has not approved this \(request.operation == .sdkImport ? "SDK import" : "toolchain setup")")
        }
    }
}

enum AgentExternalBuildRules {
    static let detailKey = "externalBuild"

    static func covers(_ build: BuildStartRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .projectBuild, key: detailKey) else { return false }
        return matches(detail, [("projectID", build.projectID), ("configuration", build.configuration.rawValue), ("bootstrap", build.bootstrap?.rawValue)])
    }

    static func authorize(_ build: BuildStartRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry, onlyWhenAsking: false,
            covers: { _, asked in covers(build, asked: asked) },
            refusal: "approval required: the user has not approved this build of the workspace \(build.projectID), which runs its own build script",
        )
    }
}

enum AgentFeedbackRules {
    static let detailKey = "feedback"
    static let editDetailKey = "feedbackEdit"

    static func covers(_ feedback: FeedbackSendRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .feedbackSend, key: detailKey) else { return false }
        return matches(detail, [("repository", FeedbackRules.repository), ("title", feedback.title), ("body", feedback.body)])
    }

    static func covers(_ edit: FeedbackEditRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .feedbackEdit, key: editDetailKey),
              detail["repository"]?.stringValue == FeedbackRules.repository,
              detail["number"]?.doubleValue == Double(edit.number)
        else { return false }
        func optionalMatches(_ v: JSONValue?, _ s: String?) -> Bool {
            switch (v, s) {
            case (nil, nil): true
            case let (.string(a)?, b?): a == b
            default: false
            }
        }
        return optionalMatches(detail["title"], edit.title) && optionalMatches(detail["body"], edit.body)
            && matches(detail, [("currentTitle", edit.expectedTitle), ("currentBody", edit.expectedBody)])
    }

    static func authorize(_ feedback: FeedbackSendRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(feedback, asked: asked) },
            refusal: "approval required: the user has not approved posting this issue on \(FeedbackRules.repository)",
        )
    }

    static func authorize(_ edit: FeedbackEditRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(edit, asked: asked) },
            refusal: "approval required: the user has not approved this edit of issue #\(edit.number) on \(FeedbackRules.repository)",
        )
    }
}

enum AgentForcePushRules {
    static let detailKey = "forcePush"

    static func covers(_ push: GitPushRequest, lease: GitPushLease, project: String, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitPush, key: detailKey), let branch = push.branch else { return false }
        return matches(detail, [
            ("projectID", project), ("remote", push.remote ?? "origin"), ("branch", branch),
            ("url", push.url), ("expectedCommit", lease.expectedCommit), ("localCommit", lease.localCommit),
        ])
    }

    static func authorize(_ push: GitPushRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        guard let lease = push.forceWithLease else { return nil }
        return await AgentApprovals.requireApproval(
            session, registry, onlyWhenAsking: false,
            precheck: { _ in
                push.branch != nil && lease.localCommit != nil ? .ok
                    : .deny(ApelinError(.badRequest, "an agent's forced push names its branch and the local commit it sends"))
            },
            covers: { entry, asked in covers(push, lease: lease, project: entry.project.id, asked: asked) },
            refusal: "approval required, in every mode: the user has not approved overwriting \(push.remote ?? "origin")'s \(push.branch ?? "") at \(lease.expectedCommit) with \(lease.localCommit ?? "")",
        )
    }
}

enum AgentIssueCreateRules {
    static let detailKey = "issueCreate"

    static func covers(_ issue: GitIssueCreateRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitCreateIssue, key: detailKey) else { return false }
        return matches(detail, [("repository", issue.repository), ("title", issue.title), ("body", issue.body)])
    }

    static func authorize(_ issue: GitIssueCreateRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(issue, asked: asked) },
            refusal: "approval required: the user has not approved opening this issue on \(issue.repository)",
        )
    }
}

enum AgentForkRepositoryRules {
    static let detailKey = "repositoryFork"

    static func covers(_ fork: GitRepositoryForkRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitForkRepository, key: detailKey) else { return false }
        let askedDefaultBranchOnly: Bool? = detail["defaultBranchOnly"]?.boolValue
        let matchesDefaultBranchOnly = (askedDefaultBranchOnly ?? false) == (fork.defaultBranchOnly ?? false)
            && (detail["defaultBranchOnly"] == nil || askedDefaultBranchOnly != nil)
        return matchesDefaultBranchOnly && matches(detail, [
            ("repository", fork.repository), ("organization", fork.organization), ("name", fork.name),
        ])
    }

    static func authorize(_ fork: GitRepositoryForkRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(fork, asked: asked) },
            refusal: "approval required: the user has not approved forking \(fork.repository) on GitHub",
        )
    }
}

enum AgentIssueCommentRules {
    static let detailKey = "issueComment"

    static func covers(_ comment: GitIssueCommentRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitCommentIssue, key: detailKey),
              detail["issueNumber"]?.doubleValue == Double(comment.issueNumber)
        else { return false }
        return matches(detail, [("repository", comment.repository), ("body", comment.body)])
    }

    static func authorize(_ comment: GitIssueCommentRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(comment, asked: asked) },
            refusal: "approval required: the user has not approved commenting on issue #\(comment.issueNumber) of \(comment.repository)",
        )
    }
}

enum AgentWorkflowDispatchRules {
    static let detailKey = "workflowDispatch"

    static func covers(_ run: GitWorkflowRunRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitRunWorkflow, key: detailKey) else { return false }
        let requestedInputs = run.inputs ?? [:]
        let askedInputs: [String: String]
        if case let .object(obj)? = detail["inputs"] {
            var parsed: [String: String] = [:]
            for (key, value) in obj {
                guard let text = value.stringValue else { return false }
                parsed[key] = text
            }
            askedInputs = parsed
        } else if detail["inputs"] == nil {
            askedInputs = [:]
        } else {
            return false
        }
        return askedInputs == requestedInputs && matches(detail, [
            ("repository", run.repository), ("workflow", run.workflow), ("ref", run.ref),
        ])
    }

    static func authorize(_ run: GitWorkflowRunRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(run, asked: asked) },
            refusal: "approval required: the user has not approved running workflow \(run.workflow) on \(run.repository) at \(run.ref)",
        )
    }
}

enum AgentProjectDeleteRules {
    static let detailKey = "projectDelete"

    static func target(_ delete: ProjectDeleteRequest, home: String) throws -> ResolvedProject {
        guard !delete.projectID.hasPrefix(ResolvedProject.temporaryIDPrefix) else {
            throw ApelinError(.badRequest, "A temporary chat's folder is no project: it goes with its chat.")
        }
        return try AgentProjects.resolve(home: home, projectID: delete.projectID, projectName: delete.projectName)
    }

    static func covers(_ target: ResolvedProject, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .projectDelete, key: detailKey) else { return false }
        return matches(detail, [("projectID", target.id), ("folder", target.name)])
    }

    static func authorize(_ target: ResolvedProject, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            precheck: { entry in
                target.id != entry.project.id ? .ok
                    : .deny(ApelinError(.denied, "a conversation cannot delete its own project, which it runs in: delete it from General Chat or another project's conversation, or in Projects ▸ All Projects…"))
            },
            covers: { _, asked in covers(target, asked: asked) },
            refusal: "approval required: the user has not approved deleting the project \(target.name)",
        )
    }
}

enum AgentProjectRenameRules {
    static let detailKey = "projectRename"

    static func covers(_ rename: ProjectRenameRequest, target: ResolvedProject, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .projectRename, key: detailKey) else { return false }
        return matches(detail, [("projectID", target.id), ("displayName", rename.displayName)])
    }

    static func authorize(_ rename: ProjectRenameRequest, session: String?, home: String, registry: TaskRegistry) async -> ApelinError? {
        var resolved: ResolvedProject?
        return await AgentApprovals.requireApproval(
            session, registry,
            precheck: { entry in
                do {
                    let target = try AgentProjects.resolve(home: home, projectID: rename.projectID, projectName: nil)
                    if target.id == entry.project.id {
                        return .pass
                    }
                    if rename.onlyIfAutomatic {
                        return .deny(ApelinError(.badRequest, "an automatic rename is for the session's own project"))
                    }
                    resolved = target
                    return .ok
                } catch {
                    return .deny(error as? ApelinError ?? ApelinError(.notFound, "no project has the id \(rename.projectID)"))
                }
            },
            covers: { _, asked in resolved.map { covers(rename, target: $0, asked: asked) } ?? false },
            refusal: { "approval required: the user has not approved renaming the project \(resolved?.name ?? rename.projectID) to “\(rename.displayName)”" },
        )
    }
}

enum AgentPublishRules {
    static let detailKey = "packagePublish"

    static func covers(_ publish: DistributionPublishRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .packagePublish, key: detailKey),
              let repository = publish.repository, detail["repository"]?.stringValue == repository,
              let digests = publish.digests
        else { return false }
        return packagesCover(detail, files: publish.files, digests: digests)
    }

    static func authorize(_ publish: DistributionPublishRequest, session: String?, registry: TaskRegistry, artifacts: ArtifactRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            precheck: { _ in
                guard let repo = publish.repository, !repo.isEmpty, let digests = publish.digests, digests.count == publish.files.count else {
                    return .deny(ApelinError(.badRequest, "an agent's publish names the repository and each package's digest"))
                }
                if let err = await verifyBuiltArtifacts(files: publish.files, digests: digests, projectID: nil, artifacts: artifacts, verb: "publishes", scope: "Apelin's") {
                    return .deny(err)
                }
                return .ok
            },
            covers: { _, asked in covers(publish, asked: asked) },
            refusal: "approval required: the user has not approved publishing \(packageCountPhrase(publish.files.count)) to \(publish.repository ?? "")",
        )
    }
}

enum AgentReleaseRules {
    static let detailKey = "packageRelease"

    static func covers(_ release: DistributionReleaseRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .packageRelease, key: detailKey),
              let tag = release.tag, let commit = release.commit,
              matches(detail, [
                  ("projectID", release.projectID), ("repository", release.repository),
                  ("tag", tag), ("commit", commit), ("notes", release.notes),
              ])
        else { return false }
        return packagesCover(detail, files: release.files, digests: release.digests)
    }

    static func authorize(_ release: DistributionReleaseRequest, session: String?, registry: TaskRegistry, artifacts: ArtifactRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            precheck: { entry in
                guard release.projectID == entry.project.id || release.projectID == entry.project.name else {
                    return .deny(ApelinError(.denied, "an agent releases only its own project's builds, from that project's conversation"))
                }
                guard release.tag != nil, release.commit != nil, release.digests.count == release.files.count else {
                    return .deny(ApelinError(.badRequest, "an agent's release names the tag, the commit and each package's digest"))
                }
                if let err = await verifyBuiltArtifacts(files: release.files, digests: release.digests, projectID: entry.project.id, artifacts: artifacts, verb: "releases", scope: "its project's") {
                    return .deny(err)
                }
                return .ok
            },
            covers: { _, asked in covers(release, asked: asked) },
            refusal: "approval required: the user has not approved releasing \(packageCountPhrase(release.files.count)) as \(release.tag ?? "a release") on \(release.repository)",
        )
    }
}

enum AgentRepositoryCreateRules {
    static let detailKey = "repositoryCreate"

    static func covers(_ create: GitRepositoryCreateRequest, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitCreateRepository, key: detailKey) else { return false }
        return matches(detail, [
            ("owner", create.owner), ("name", create.name),
            ("visibility", create.visibility.rawValue), ("description", create.description),
        ])
    }

    static func authorize(_ create: GitRepositoryCreateRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            covers: { _, asked in covers(create, asked: asked) },
            refusal: "approval required: the user has not approved creating the \(create.visibility.rawValue) repository \(create.owner.map { "\($0)/" } ?? "")\(create.name) on GitHub",
        )
    }
}

enum AgentResetToRemoteRules {
    static let detailKey = "resetToRemote"

    static func covers(_ reset: GitResetToRemoteRequest, project: String, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitResetToRemote, key: detailKey),
              let url = detail["url"]?.stringValue, url == reset.expectedURL
        else { return false }
        return matches(detail, [
            ("projectID", project), ("remote", reset.remote), ("branch", reset.branch),
            ("remoteCommit", reset.expectedRemoteCommit), ("head", reset.expectedHead),
        ])
    }

    static func authorize(_ reset: GitResetToRemoteRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry, onlyWhenAsking: false,
            covers: { entry, asked in reset.expectedURL != nil && covers(reset, project: entry.project.id, asked: asked) },
            refusal: "approval required: the user has not approved making this project exactly \(reset.remote)/\(reset.branch) at \(reset.expectedRemoteCommit.prefix(7)); a reset discards local work and asks in every mode",
        )
    }
}

enum AgentSquashRules {
    static let detailKey = "squash"

    static func covers(_ squash: GitSquashRequest, project: String, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .gitSquash, key: detailKey),
              let base = squash.base, let head = squash.expectedHead, let message = squash.message
        else { return false }
        return matches(detail, [("projectID", project), ("base", base), ("expectedHead", head), ("message", message)])
    }

    static func authorize(_ squash: GitSquashRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        await AgentApprovals.requireApproval(
            session, registry,
            precheck: { _ in squash.preview == true ? .pass : .ok },
            covers: { entry, asked in covers(squash, project: entry.project.id, asked: asked) },
            refusal: "approval required: the user has not approved squashing these commits after \(squash.base ?? "the base") into one with this message",
        )
    }
}

enum AgentScreenRules {
    static func authorize(_ request: WireRequest, caller: Caller, registry: TaskRegistry) async -> ApelinError? {
        guard case let .worker(.agent, session) = caller,
              request.operation == .readUITree || request.operation == .uiAction
        else { return nil }
        var matcher: ((JSONValue) -> Bool)?
        var what = ""
        return await AgentApprovals.requireApproval(
            session, registry, onlyWhenAsking: false,
            precheck: { entry in
                guard entry.asksBeforeScreen else { return .pass }
                do {
                    if request.operation == .readUITree {
                        let tree = try request.decode(ReadUITreeRequest.self)
                        matcher = { Self.covers(tree, asked: $0) }
                        what = "reading the screen"
                    } else {
                        let action = try request.decode(UIActionRequest.self)
                        matcher = { Self.covers(action, asked: $0) }
                        what = "this action on the screen"
                    }
                    return .ok
                } catch {
                    return .deny(ApelinError(.badRequest, "\(request.operation.rawValue) could not be read"))
                }
            },
            covers: { _, asked in matcher?(asked) ?? false },
            refusal: { "approval required: Ask Before Using the Screen is on, and the user has not approved \(what) with this call" },
        )
    }

    static func spend(_ run: AgentRunCodeRequest, entry: AgentSessionTable.Entry, registry: TaskRegistry) async throws {
        guard case let .user(approvalID) = run.approval else {
            throw ApelinError(.denied, "approval required: Ask Before Using the Screen is on, and this command runs a program that opens apps and links or reads and acts on the screen; it needs the user's approval of this call, every time")
        }
        try await AgentApprovals.spendShellRunApproval(
            run, approvalID: approvalID,
            key: run.asRoot == true ? RunCodeApproval.rootCommandDetail : "command",
            requireScreenMarker: true, entry: entry, registry: registry,
            mismatchMessage: "\(approvalID) is not the user's approval of this command, which uses the screen",
        )
    }

    private static func marker(_ asked: JSONValue, operation: AppOperation, tool: AgentToolName) -> JSONValue? {
        guard let marker = AgentApprovals.detail(asked, tool: tool, key: ScreenConsent.detailKey),
              marker["operation"]?.stringValue == operation.rawValue
        else { return nil }
        return marker
    }

    static func covers(_ tree: ReadUITreeRequest, asked: JSONValue) -> Bool {
        guard let shown = try? marker(asked, operation: .readUITree, tool: .screenReadTree)?["request"]?.decode(ReadUITreeRequest.self) else { return false }
        return shown.targetID == tree.targetID
    }

    static func covers(_ action: UIActionRequest, asked: JSONValue) -> Bool {
        guard let shown = try? marker(asked, operation: .uiAction, tool: .screenInteract)?["request"]?.decode(UIActionRequest.self) else { return false }
        return shown.targetID == action.targetID && shown.action == action.action
    }

    static func covers(_ run: AgentRunCodeRequest, asked: JSONValue) -> Bool {
        let key = run.asRoot == true ? RunCodeApproval.rootCommandDetail : "command"
        guard marker(asked, operation: .agentRunCode, tool: .shellRun) != nil,
              AgentApprovals.approvedSpec(asked, key: key) == run.spec
        else { return false }
        return AgentApprovals.directoryName(asked["workingDirectory"]?.stringValue) == AgentApprovals.directoryName(run.workingDirectory)
    }
}

enum AgentUIActionRules {
    static let refusedBundleIDs = [DataFolder.bundleIdentifier]

    static func scoped(_ request: WireRequest, caller: Caller) throws -> WireRequest {
        guard caller.isAgent else { return request }
        var action = try request.decode(UIActionRequest.self)
        action.refusedBundleIDs = refusedBundleIDs
        var scoped = request
        scoped.payload = try JSONCoding.encode(action)
        return scoped
    }
}

enum LoadCheckCancelRules {
    static func refusal(_ cancel: ConfirmLoadedCancelRequest, caller: Caller, registry: TaskRegistry) async -> ApelinError? {
        if case let .worker(.agent, session) = caller {
            guard let session, await AgentSessionTable.shared.started(cancel.taskID, session: session) else {
                return ApelinError(.denied, "an agent stops only the load checks it started")
            }
        }
        guard let record = await registry.record(cancel.taskID) else { return ApelinError(.notFound, "This task could not be found.") }
        guard record.kind == .confirmLoaded else { return ApelinError(.badRequest, "task \(cancel.taskID) is not a load check") }
        return nil
    }
}
