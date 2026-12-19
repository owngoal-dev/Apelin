import enum ApelinCore.ProjectDisplayName
import enum ApelinProtocol.AgentToolName
import enum ApelinProtocol.FeedbackRules
import struct ApelinProtocol.GitIssueCommentRequest
import struct ApelinProtocol.GitIssueCreateRequest
import struct ApelinProtocol.GitRepositoryCreateRequest
import struct ApelinProtocol.GitRepositoryForkRequest
import enum ApelinProtocol.GitRepositoryVisibility
import struct ApelinProtocol.GitStatusResponse
import struct ApelinProtocol.GitWorkflowListRequest
import struct ApelinProtocol.GitWorkflowRunListRequest
import struct ApelinProtocol.GitWorkflowRunRequest
import Foundation
import KWWKAI

extension ToolRunner {
    func gatherFacts(_ tool: InvocationFacts.Tool, arguments: JSONValue) async throws -> InvocationFacts {
        guard case let .local(name) = tool else { return InvocationFacts(tool: tool) }
        var facts = InvocationFacts(tool: tool)
        if GitRemoteTools.namingRemote.contains(name) {
            try GitRemoteTools.checkName(arguments.argNonEmptyString("remote"))
        }
        switch name {
        case .fileWrite, .fileEdit, .fileCreate:
            let path = try arguments.requireString("path")
            // Skip project .git walk at the gate; the file tool's own resolve walks once.
            facts.pathCheck = check { _ = try root.resolveForWrite(path, findingGitPointers: false) }
        case .fileRead:
            let path = try arguments.requireString("path")
            facts.pathCheck = check { _ = try readRoot(for: path).resolveExisting(path) }
        case .fileList, .fileGrep, .fileFind:
            let path = arguments.argString("path") ?? "."
            facts.pathCheck = check { _ = try readRoot(for: path).resolveExisting(path) }
        case .fileExtract:
            let path = try arguments.requireString("path"), destination = try arguments.requireString("destination")
            facts.pathCheck = check {
                _ = try root.resolveExisting(path)
                _ = try root.resolveForWrite(destination, findingGitPointers: false)
            }
        case .fileShow:
            facts.pathCheck = (arguments.argStrings("paths") ?? []).map { p in check { _ = try root.resolveExisting(p) } }.first { $0 != .inside } ?? .inside
        case .shellRun:
            let command = try CommandClassifier.classify(arguments)
            let cwd = arguments.argString("cwd") ?? "."
            facts.command = command
            facts.runsAsRoot = arguments.argBool("root") ?? false
            facts.pathCheck = root.mayReach(cwd) ? .inside : .outside(cwd)
            facts.workingDirectory = cwd
            if command.screenProgram != nil {
                facts.detail = .screenControl(.command(command, asRoot: facts.runsAsRoot))
            }
        case .screenReadTree:
            facts.detail = .screenControl(.readTree(targetID: arguments.argString("target_id")))
        case .screenInteract:
            facts.detail = try .screenControl(.interact(targetID: arguments.argString("target_id"), action: Self.uiAction(arguments)))
        case .projectBuild:
            if let script = ProjectBuildSystem.externalScript(in: root) {
                facts.detail = .externalBuild(ExternalBuildApproval(
                    projectID: project.id, script: script,
                    configuration: arguments.argNonEmptyString("configuration") ?? "debug",
                    bootstrap: arguments.argNonEmptyString("bootstrap"),
                ))
            } else {
                facts.description = try? await digests.state(of: .build, for: project)
            }
        case .packageInstall:
            if ProjectBuildSystem.read(in: root) == .external {
                let artifact = try arguments.requireString("artifact_id")
                guard let state = try? await digests.packagingState(ofArtifact: artifact, for: project) else {
                    throw ToolArgumentError("No build of this workspace made a package \(artifact): build it again with apelin_project_build, then install the artifact that build answers.")
                }
                facts.description = state
            } else {
                facts.description = try? await digests.state(of: .packaging, for: project)
            }
        case .packageRemove:
            let removal = try await removalToAsk(arguments)
            facts.detail = .packageRemoval(installationID: removal.installationID)
            facts.removedPackage = removal.listed
        case .webFetch: _ = try WebFetch.target(arguments.requireString("url"))
        case .gitRemoteSet: try GitRemoteTools.checkSet(arguments)
        case .gitResetToRemote: facts.detail = try await .resetToRemote(resetToAsk(arguments))
        case .gitRemoteRemove: try GitRemoteTools.checkName(arguments.argNonEmptyString("name"))
        case .gitPush:
            var branch = arguments.argNonEmptyString("branch")
            if branch == nil {
                branch = try? await host.gitStatus().branch
            }
            var target = GitPushTarget(remote: arguments.argNonEmptyString("remote") ?? "origin", branch: branch, url: arguments.argNonEmptyString("url"))
            if arguments.argBool("force_with_lease") == true {
                switch try await forcePush(target) {
                case let .force(force): facts.detail = .forcePush(force)
                case let .unforced(why): target.unforced = why; facts.detail = .gitPush(remote: target.remote, branch: target.branch)
                }
            } else {
                facts.detail = .gitPush(remote: target.remote, branch: target.branch)
            }
            facts.push = target
        case .gitSquash: facts.detail = try await .squash(squashPlan(arguments))
        case .gitSetAuthor: facts.detail = .gitSettings(summary: "the commit author")
        case .gitSaveCredential:
            let hostName = arguments.argString("host") ?? ""
            guard hostName.trimmingCharacters(in: .whitespaces).lowercased() != "github.com" else {
                throw ToolArgumentError("github.com takes no token here: ask the user to sign in with Sign In with GitHub in Settings ▸ Git.")
            }
            facts.detail = .gitSettings(summary: "the credential for \(hostName) (user \(arguments.argString("username") ?? ""))")
        case .gitRemoveCredential:
            facts.detail = .gitSettings(summary: "the credential for \(arguments.argString("host") ?? "")")
        case .gitCreateRepository:
            guard let visibility = arguments.argString("visibility").flatMap(GitRepositoryVisibility.init(rawValue:)) else {
                throw ToolArgumentError("Not created: visibility is public or private, as the user chose; ask them when they have not said.")
            }
            let request = try GitRepositoryCreateRequest(
                name: arguments.requireString("name").trimmingCharacters(in: .whitespaces), visibility: visibility,
                owner: arguments.argNonEmptyString("owner"), description: arguments.argNonEmptyString("description"),
            )
            if let problem = request.problem {
                throw ToolArgumentError("Not created: \(problem)")
            }
            facts.detail = .repositoryCreate(RepositoryCreateApproval(owner: request.owner, name: request.name, visibility: request.visibility, description: request.description))
        case .gitForkRepository:
            let request = try GitRepositoryForkRequest(
                repository: arguments.requireString("repository").trimmingCharacters(in: .whitespaces),
                organization: arguments.argNonEmptyString("organization")?.trimmingCharacters(in: .whitespaces),
                name: arguments.argNonEmptyString("name")?.trimmingCharacters(in: .whitespaces),
                defaultBranchOnly: arguments.argBool("default_branch_only"),
            )
            if let problem = request.problem {
                throw ToolArgumentError("Not forked: \(problem)")
            }
            facts.detail = .repositoryFork(RepositoryForkApproval(
                repository: request.repository,
                organization: request.organization,
                name: request.name,
                defaultBranchOnly: request.defaultBranchOnly,
            ))
        case .gitCreateIssue:
            let request = try GitIssueCreateRequest(
                repository: arguments.requireString("repository").trimmingCharacters(in: .whitespaces),
                title: arguments.requireString("title").trimmingCharacters(in: .whitespaces),
                body: arguments.requireString("body"),
            )
            if let problem = request.problem {
                throw ToolArgumentError("Nothing was posted: \(problem)")
            }
            guard request.repository.lowercased() != FeedbackRules.repository.lowercased() else {
                throw ToolArgumentError("Nothing was posted: feedback about Apelin itself goes to \(FeedbackRules.repository) with apelin_feedback_send.")
            }
            if let refusal = FeedbackRules.refusal(title: request.title, body: request.body) {
                throw ToolArgumentError("Nothing was posted: \(refusal.explanation).")
            }
            facts.detail = .issueCreate(IssueCreateApproval(repository: request.repository, title: request.title, body: request.body))
        case .gitCommentIssue:
            guard let issueNumber = arguments.argInt("issue_number") else {
                throw ToolArgumentError("Nothing was posted: missing integer argument 'issue_number'.")
            }
            let request = try GitIssueCommentRequest(
                repository: arguments.requireString("repository").trimmingCharacters(in: .whitespaces),
                issueNumber: issueNumber,
                body: arguments.requireString("body"),
            )
            if let problem = request.problem {
                throw ToolArgumentError("Nothing was posted: \(problem)")
            }
            if let refusal = FeedbackRules.editRefusal(title: nil, body: request.body) {
                throw ToolArgumentError("Nothing was posted: \(refusal.explanation).")
            }
            facts.detail = .issueComment(IssueCommentApproval(repository: request.repository, issueNumber: request.issueNumber, body: request.body))
        case .gitListWorkflows:
            let request = try GitWorkflowListRequest(repository: arguments.requireString("repository").trimmingCharacters(in: .whitespaces))
            if let problem = request.problem {
                throw ToolArgumentError(problem)
            }
        case .gitRunWorkflow:
            var inputs: [String: String]?
            if case let .object(fields) = arguments, let rawInputs = fields["inputs"], rawInputs != .null {
                guard case let .object(dict) = rawInputs else {
                    throw ToolArgumentError("Nothing was dispatched: inputs must be an object mapping strings to strings.")
                }
                var parsed: [String: String] = [:]
                for (key, value) in dict {
                    switch value {
                    case let .string(text): parsed[key] = text
                    case let .bool(flag): parsed[key] = flag ? "true" : "false"
                    case let .int(number): parsed[key] = String(number)
                    case let .double(number): parsed[key] = String(number)
                    default: throw ToolArgumentError("Nothing was dispatched: workflow input '\(key)' must be a string.")
                    }
                }
                if !parsed.isEmpty {
                    inputs = parsed
                }
            }
            let request = try GitWorkflowRunRequest(
                repository: arguments.requireString("repository").trimmingCharacters(in: .whitespaces),
                workflow: arguments.requireString("workflow").trimmingCharacters(in: .whitespaces),
                ref: arguments.requireString("ref").trimmingCharacters(in: .whitespaces),
                inputs: inputs,
            )
            if let problem = request.problem {
                throw ToolArgumentError("Nothing was dispatched: \(problem)")
            }
            facts.detail = .workflowDispatch(WorkflowDispatchApproval(
                repository: request.repository,
                workflow: request.workflow,
                ref: request.ref,
                inputs: request.inputs,
            ))
        case .gitListWorkflowRuns:
            let request = try GitWorkflowRunListRequest(
                repository: arguments.requireString("repository").trimmingCharacters(in: .whitespaces),
                workflow: arguments.argNonEmptyString("workflow")?.trimmingCharacters(in: .whitespaces),
                branch: arguments.argNonEmptyString("branch")?.trimmingCharacters(in: .whitespaces),
                limit: arguments.argInt("limit"),
            )
            if let problem = request.problem {
                throw ToolArgumentError(problem)
            }
        case .packageConfirmLoaded where arguments.argBool("respring") == true:
            facts.tool = .local(.deviceRespring)
        case .conversationCreate, .conversationSend, .conversationList, .conversationRead:
            try gatherProjectReach(name, arguments: arguments, into: &facts)
        case .toolchainSetup: facts.detail = try await .toolchainSetup(setupToAsk(arguments))
        case .sdkImport: facts.detail = try await .sdkImport(importToAsk(arguments))
        case .projectRename: try gatherRename(arguments, into: &facts)
        case .projectDelete: facts.detail = try .projectDelete(deletionToAsk(arguments))
        case .skillSave: facts.detail = try .skillChange(skillTools().change(saving: arguments))
        case .skillRemove: facts.detail = try .skillChange(skillTools().change(removing: arguments))
        case .feedbackSend:
            let title = try arguments.requireString("title").trimmingCharacters(in: .whitespaces), body = try arguments.requireString("body")
            if let refusal = FeedbackRules.refusal(title: title, body: body) {
                throw ToolArgumentError("Not sent: \(refusal.explanation).")
            }
            facts.detail = .feedback(IssueCreateApproval(repository: FeedbackRules.repository, title: title, body: body))
        case .feedbackEdit:
            let issue: FeedbackReadToolResponse
            do { issue = try await host.readFeedback(number: FeedbackEdit.number(arguments)) }
            catch let failure as ToolFailure { throw ToolFailure(message: "Nothing was changed: " + failure.message) }
            facts.detail = try .feedbackEdit(FeedbackEdit.approval(for: arguments, issue: issue))
        case .packagePublish:
            let ids = try PackagePublish.buildIDs(arguments)
            facts.detail = try await .packagePublish(PackagePublish.approval(for: ids, publication: host.packagePublication(buildIDs: ids)))
        case .packageRelease:
            let ids = try PackageRelease.buildIDs(arguments)
            facts.detail = try await .packageRelease(PackageRelease.approval(for: ids, arguments: arguments, facts: host.packageReleaseFacts(buildIDs: ids), project: project))
        case .projectSetEnvironment:
            facts.pathCheck = check { _ = try root.resolveForWrite(ProjectEnvironmentEdit.fileName, findingGitPointers: false) }
        default: break
        }
        return facts
    }

    private func gatherProjectReach(_ name: AgentToolName, arguments: JSONValue, into facts: inout InvocationFacts) throws {
        guard let reference = arguments.argNonEmptyString("project") else {
            guard !project.isTemporary || name == .conversationList else {
                throw ToolArgumentError("General Chat has no conversations of its own: name the project with project (its projectID or folder name; apelin_conversation_list gives each conversation's, apelin_project_list every project's)")
            }
            return
        }
        let target = try host.resolveProject(reference)
        guard target.id != project.id else { return }
        guard !target.isTemporary else { throw ToolDeniedError(message: "a temporary chat's conversations are the user's alone") }
        facts.targetProject = target
        let action = switch name {
        case .conversationCreate: "create"
        case .conversationSend: "send"
        case .conversationList: "list"
        default: "read"
        }
        facts.detail = .otherProject(OtherProjectApproval(
            action: action, projectID: target.id, projectName: target.name.rawValue,
            sessionID: arguments.argNonEmptyString("session_id"),
            text: name == .conversationCreate ? arguments.argString("prompt") : name == .conversationSend ? arguments.argString("text") : nil,
        ))
    }

    private func gatherRename(_ arguments: JSONValue, into facts: inout InvocationFacts) throws {
        let name = try arguments.requireString("display_name").trimmingCharacters(in: .whitespaces)
        guard ProjectDisplayName.isValid(name) else {
            throw ToolArgumentError("The name is 1 to \(ProjectDisplayName.maximumLength) characters on one line.")
        }
        let target: ProjectIdentity
        if let reference = arguments.argNonEmptyString("project") {
            target = try host.resolveProject(reference)
        } else if project.isTemporary {
            throw ToolArgumentError("General Chat has no project of its own: name it with project (its projectID or folder name, as apelin_project_list answers them)")
        } else {
            target = project
        }
        guard !target.isTemporary else { throw ToolDeniedError(message: "a temporary chat has no project to rename") }
        facts.targetProject = target
        guard target.id != project.id else { return }
        guard arguments.argBool("automatic") != true else {
            throw ToolArgumentError("automatic naming is for this conversation's own project; rename another only when the user asks, without automatic")
        }
        let listed = try? host.projects().projects.first { $0.projectID == target.id }
        facts.detail = .projectRename(ProjectRenameApproval(
            projectID: target.id, folder: target.name.rawValue,
            currentName: listed?.displayName ?? target.name.rawValue, displayName: name,
        ))
    }

    private func deletionToAsk(_ arguments: JSONValue) throws -> ProjectDeleteApproval {
        let target = try host.resolveProject(arguments.requireString("project"))
        guard !target.isTemporary else { throw ToolDeniedError(message: "a temporary chat has no project to delete") }
        guard target.id != project.id else {
            throw ToolDeniedError(message: "this conversation's own project cannot be deleted from here, since this conversation runs in it: the user deletes it in Projects ▸ All Projects…, or asks from General Chat or another project's conversation")
        }
        let listed = try? host.projects().projects.first { $0.projectID == target.id }
        return ProjectDeleteApproval(projectID: target.id, folder: target.name.rawValue, displayName: listed?.displayName ?? target.name.rawValue)
    }

    private func setupToAsk(_ arguments: JSONValue) async throws -> ToolchainSetupApproval {
        let listed = try await host.toolchains()
        if let problem = listed.catalogProblem, listed.available.isEmpty {
            throw ToolDeniedError(message: "Apple's catalog could not be read: \(problem)")
        }
        let product: AvailableToolchain
        if let id = arguments.argNonEmptyString("product_id") {
            guard let match = listed.available.first(where: { $0.productID == id }) else {
                throw ToolArgumentError("no release \(id) in apelin_toolchain_list's available")
            }
            product = match
        } else if let version = arguments.argNonEmptyString("version") {
            guard let match = listed.available.first(where: { $0.version == version }) else {
                throw ToolArgumentError("no Command Line Tools \(version) in apelin_toolchain_list's available")
            }
            product = match
        } else {
            guard let newest = listed.available.first(where: { $0.unavailable == nil }) else {
                throw ToolDeniedError(message: "no release in Apple's catalog can be set up on this device")
            }
            product = newest
        }
        if let reason = product.unavailable {
            throw ToolDeniedError(message: "Command Line Tools \(product.version) cannot be set up here: \(reason)")
        }
        let swift = arguments.argBool("swift") ?? false
        if swift, product.swift == nil {
            throw ToolDeniedError(message: product.swiftUnavailable ?? "Command Line Tools \(product.version) offers no Swift on this device; set it up without Swift or choose another release")
        }
        let components = swift ? ["c", "swift"] : ["c"]
        if let installed = listed.installed.first(where: { $0.version == product.version && components.allSatisfy($0.components.contains) && $0.problem == nil && $0.outdated == nil }) {
            throw ToolArgumentError("Command Line Tools \(product.version) is already set up as \(installed.id); bind it with apelin_project_set_environment")
        }
        return ToolchainSetupApproval(productID: product.productID, version: product.version, components: components, sizeBytes: product.sizeBytes > 0 ? product.sizeBytes : nil)
    }

    private func importToAsk(_ arguments: JSONValue) async throws -> SDKImportApproval {
        let version = try arguments.requireString("version").trimmingCharacters(in: .whitespaces)
        let listed = try await host.sdks()
        if let registered = listed.installed.first(where: { $0.version == version }) {
            throw ToolArgumentError("iPhoneOS \(version) is already registered as \(registered.id); bind it with apelin_project_set_environment")
        }
        let source = arguments.argNonEmptyString("source")
        guard let offer = listed.available.first(where: { $0.version == version && (source == nil || $0.source == source) }) else {
            let problems = listed.sourceProblems.isEmpty ? "" : " (\(listed.sourceProblems.joined(separator: "; ")))"
            throw ToolArgumentError("no enabled source offers iPhoneOS \(version)\(source.map { " in \($0)" } ?? "")\(problems); apelin_sdk_list names what they offer")
        }
        return SDKImportApproval(source: offer.source, url: offer.sourceURL, branch: offer.branch, version: offer.version)
    }

    private func removalToAsk(_ arguments: JSONValue) async throws -> (installationID: String, listed: ListedInstallation?) {
        switch (arguments.argNonEmptyString("installation_id"), arguments.argNonEmptyString("package_id")) {
        case (nil, nil):
            throw ToolArgumentError("Give installation_id, from apelin_package_install or apelin_package_list, or package_id.")
        case (.some, .some):
            throw ToolArgumentError("Give installation_id or package_id, not both.")
        case let (installationID?, nil):
            guard let all = try? await host.installations() else { return (installationID, nil) }
            guard let listed = all.installations.first(where: { $0.installationID == installationID }) else {
                if all.truncated {
                    return (installationID, nil)
                }
                throw ToolDeniedError(message: "Apelin has no installation \(installationID) it can remove: the package is gone, a later install replaced it, or the id is not one apelin_package_install or apelin_package_list gave." + Self.removable(in: all.installations))
            }
            guard listed.removable else { throw ToolDeniedError(message: Self.notRemovable(listed)) }
            return (installationID, listed)
        case let (nil, packageID?):
            let rows = try await host.installations(packageID: packageID).installations
            guard let row = rows.first(where: \.removable) else {
                throw ToolDeniedError(message: rows.first.map(Self.notRemovable)
                    ?? "Apelin has no installation of \(packageID) on this device: it did not install it, or the package is gone. A package installed some other way is the user's to remove with their package manager; apelin_package_list lists what Apelin installed.")
            }
            return (row.installationID, row)
        }
    }

    private static func notRemovable(_ listed: ListedInstallation) -> String {
        "Apelin cannot remove \(listed.packageID) \(listed.version) (installation \(listed.installationID)): \(listed.reason ?? "it is not removable now.")"
    }

    func removableInstead() async -> String {
        guard let listed = try? await host.installations().installations else { return "" }
        return Self.removable(in: listed)
    }

    private static func removable(in listed: [ListedInstallation]) -> String {
        let removable = listed.filter(\.removable)
        guard !removable.isEmpty else { return " Apelin has no installation it can remove on this device." }
        let shown = removable.prefix(10).map { "\($0.installationID) (\($0.packageID) \($0.version)\($0.project.map { ", project \($0)" } ?? ""))" }
        return " Apelin can remove: \(shown.joined(separator: "; "))\(removable.count > shown.count ? "; more in apelin_package_list" : "")."
    }

    nonisolated func repositoryStatus(within seconds: Double) async -> GitStatusResponse? {
        let host = host
        return try? await Deadline.within(.seconds(seconds)) { try await host.gitStatus() }
    }

    private func check(_ resolve: () throws -> Void) -> InvocationFacts.PathCheck {
        do { try resolve(); return .inside }
        catch let error as PathPolicyError {
            switch error {
            case let .outsideRoot(path), let .symlinkRefused(path): return .outside(path)
            case .embeddedNUL: return .outside("a path with a NUL byte")
            default: return .inside
            }
        } catch { return .inside }
    }
}
