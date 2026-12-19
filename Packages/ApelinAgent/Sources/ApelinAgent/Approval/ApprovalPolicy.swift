import enum ApelinProtocol.AgentToolName
import CryptoKit
import Foundation
import KWWKAI

struct ApprovalPresets: Sendable, Hashable, Codable {
    var readTools, systemTools: Set<AgentToolName>
    var commands: [CommandPreset]

    static let `default` = ApprovalPresets(
        readTools: Set(AgentToolName.allCases.filter { $0.risk == .readOnly && !$0.isSensitiveRead }),
        systemTools: [.deviceRespring],
        commands: ["ls", "cat", "head", "tail", "wc", "file", "stat"].map { CommandPreset(name: $0, executable: $0) }
            + [("plutil", "-p"), ("git", "status"), ("git", "diff"), ("git", "log")].map { CommandPreset(name: "\($0) \($1)", executable: $0, argumentPrefix: [$1]) },
    )
}

struct InvocationFacts: Sendable, Hashable {
    enum PathCheck: Sendable, Hashable { case inside, outside(String) }
    enum Tool: Sendable, Hashable { case local(AgentToolName), toolExtension(ExtensionTool) }

    var tool: Tool
    var pathCheck: PathCheck?
    var command: RunCodeInvocation?
    var description: DescriptionState?
    var workingDirectory = "."
    var runsAsRoot = false
    var detail: ApprovalDetail = .none
    var removedPackage: ListedInstallation?
    var push: GitPushTarget?
    var targetProject: ProjectIdentity?
}

struct GitPushTarget: Sendable, Hashable {
    var remote: String
    var branch: String?
    var url: String?
    var unforced: String?
}

enum GateVerdict: Sendable, Hashable { case allow(ApprovalEvidence), ask(reason: String, detail: ApprovalDetail), deny(String) }

struct ApprovalPolicy: Sendable, Hashable {
    var mode: ApprovalMode
    var presets: ApprovalPresets = .default
    var asksBeforeScreen = true

    func evaluate(_ facts: InvocationFacts, root: ScopedRoot) -> GateVerdict {
        if case let .outside(path)? = facts.pathCheck {
            return .deny("\(path) is outside the project")
        }
        if asksBeforeScreen, Self.usesScreen(facts) {
            guard case .screenControl = facts.detail else { return .ask(reason: "What this call does on the screen could not be read. \(Self.screenNote)", detail: .none) }
            return Self.askDetail(facts)
        }
        if case .local(.gitPush) = facts.tool, case .forcePush = facts.detail {
            return Self.askDetail(facts)
        }
        if case .local(.shellRun) = facts.tool, facts.runsAsRoot {
            guard mode != .full else { return .allow(.relaxed) }
            guard let command = facts.command else { return .ask(reason: "Apelin could not read this command. Review it before running.", detail: .none) }
            return .ask(reason: "Runs as root, with full control of this device. Each command that runs as root needs your approval.", detail: .rootCommand(command))
        }
        if case .local(.gitResetToRemote) = facts.tool {
            guard case .resetToRemote = facts.detail else { return .ask(reason: "What this reset would discard could not be read.", detail: .none) }
            return Self.askDetail(facts)
        }
        guard mode == .confirm else { return .allow(.relaxed) }

        switch facts.tool {
        case let .toolExtension(tool):
            return .ask(reason: "\(tool.name) is a tool of \(tool.extensionName) \(tool.extensionVersion), an agent tool extension that runs in its own process. Review it before running.", detail: .none)
        case let .local(tool):
            if tool.isConversation, case .otherProject = facts.detail {
                return Self.askDetail(facts)
            }
            switch tool.risk {
            case .writeProject:
                if tool == .projectRename, case .projectRename = facts.detail {
                    return Self.askDetail(facts)
                }
                return .allow(.notRequired)
            case .readOnly:
                return presets.readTools.contains(tool) ? .allow(.preset(tool.rawValue)) : .ask(reason: "This action is not in your approved presets. Review it before running.", detail: .none)
            case .system:
                return evaluateSystem(tool, facts: facts, root: root)
            }
        }
    }

    private static func usesScreen(_ facts: InvocationFacts) -> Bool {
        switch facts.tool {
        case .local(.screenReadTree), .local(.screenInteract): true
        case .local(.shellRun): facts.command?.screenProgram != nil
        default: false
        }
    }

    private func evaluateSystem(_ tool: AgentToolName, facts: InvocationFacts, root: ScopedRoot) -> GateVerdict {
        switch tool {
        case .deviceRespring, .screenInteract:
            return presets.systemTools.contains(tool) ? .allow(.preset(tool.rawValue)) : .ask(reason: "This action changes this device. Review it before running.", detail: .none)
        case .toolchainSelfTest:
            return .ask(reason: "Runs the toolchain's self-test again: small programs are compiled, signed and run as mobile, and the results recorded.", detail: .none)
        case .shellRun:
            guard let command = facts.command else { return .ask(reason: "Apelin could not read this command. Review it before running.", detail: .none) }
            if case let .argv(argv) = command, let preset = presets.commands.first(where: { $0.matches(argv, root: root, workingDirectory: facts.workingDirectory) }) {
                return .allow(.preset(preset.name))
            }
            let reason = switch command {
            case .argv: "This command is not in your approved presets. Review it before running."
            case .shell: "This command uses shell features such as pipes or redirection. Review it before running."
            case .script: "Scripts require approval each time they run."
            }
            return .ask(reason: reason, detail: .command(command))
        case .projectBuild, .packageInstall:
            if tool == .projectBuild, case .externalBuild = facts.detail {
                return Self.askDetail(facts)
            }
            let kind: DescriptionKind = tool == .projectBuild ? .build : .packaging
            guard let state = facts.description else { return .ask(reason: "The \(kind.rawValue) description could not be checked.", detail: .none) }
            switch state.baseline {
            case .matchesTemplate: return .allow(.templateMatch(digest: state.digest))
            case .approved: return .allow(.digestApproved(digest: state.digest))
            case let .changed(diff):
                return .ask(reason: "The \(kind.rawValue) description changed since the template or your last approval. Review the changes before continuing.", detail: .descriptionChanged(kind: kind, digest: state.digest, diff: diff))
            }
        case .gitSetAuthor, .gitSaveCredential, .gitRemoveCredential:
            let summary = switch facts.detail {
            case let .gitSettings(s): s
            default: "a change to the git settings"
            }
            return .ask(reason: "This changes \(summary) for every project. Each change needs your approval.", detail: .gitSettings(summary: summary))
        default:
            return facts.detail == .none ? .ask(reason: Self.missingDetailReason(for: tool), detail: .none) : Self.askDetail(facts)
        }
    }

    private static func askDetail(_ facts: InvocationFacts) -> GateVerdict {
        .ask(reason: reason(for: facts.detail, facts: facts), detail: facts.detail)
    }

    private static func missingDetailReason(for tool: AgentToolName) -> String {
        switch tool {
        case .skillSave, .skillRemove: "The skill to change could not be read."
        case .toolchainSetup: "The toolchain to set up could not be identified."
        case .sdkImport: "The SDK to import could not be identified."
        case .projectDelete: "The project to delete could not be identified."
        case .gitPush: "Where this push goes could not be read."
        case .gitSquash: "What this squash combines could not be read."
        case .feedbackSend: "The feedback to send could not be read."
        case .feedbackEdit: "The edit to make could not be read."
        case .gitCreateRepository: "The repository to create could not be read."
        case .gitForkRepository: "The repository to fork could not be read."
        case .gitCreateIssue: "The issue to open could not be read."
        case .gitCommentIssue: "The issue comment to post could not be read."
        case .gitRunWorkflow: "The workflow to run could not be read."
        case .packagePublish: "The packages to publish could not be read."
        case .packageRelease: "The packages to release could not be read."
        case .packageRemove: "The package to remove could not be identified."
        default: "This action changes this device. Review it before running."
        }
    }

    static func reason(for detail: ApprovalDetail, facts: InvocationFacts) -> String {
        switch detail {
        case let .skillChange(change):
            return "\(change.action == "remove" ? "Removes the skill \(change.name) from the skills folder." : "Saves the skill \(change.name)\(change.replacing ? ", replacing the one of that name," : "") to the skills folder: every later conversation, in every project, lists it and may follow it.") Each change to the skills needs your approval."
        case let .toolchainSetup(setup):
            let size = setup.sizeBytes.map { " (\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)))" } ?? ""
            return "Sets up Command Line Tools \(setup.version) (\(setup.components.contains("swift") ? "C and Swift" : "C")) on this device: Apple's package\(size) is downloaded from Apple, adapted, installed as a package through Irisin for every project and self-tested; if no registered SDK fits it, one is imported from an enabled SDK source first. Each install needs your approval."
        case let .sdkImport(sdk): return "Imports the iPhoneOS \(sdk.version) SDK onto this device from \(sdk.source) (branch \(sdk.branch) of \(sdk.url)): one branch is downloaded, checked and registered for every project. Each import needs your approval."
        case let .projectRename(r): return "Renames the project \(r.folder) (shown as “\(r.currentName)”) to “\(r.displayName)”. The folder and its identifiers stay. Each rename of another project needs your approval."
        case let .projectDelete(d): return "Deletes the project \(d.folder) (shown as “\(d.displayName)”) from this device: its folder with every file in it, and its conversations, which are closed first. This cannot be undone. Each deletion needs your approval."
        case let .gitPush(remote, branch):
            return "Pushing \(branch ?? "the checked-out branch") to \(facts.push?.url.map { "\(remote) at \($0)" } ?? remote) publishes its commits.\(facts.push?.unforced.map { " \($0)" } ?? "") Each push needs your approval."
        case let .forcePush(force):
            let named = force.overwritten.prefix(5).map { "\(shortCommit($0.commit)) “\($0.subject)”" }
            let more = force.overwrittenCount > named.count ? ", and \(force.overwrittenCount - named.count) more" : ""
            return "Force-pushes \(force.branch) to \(force.url.map { "\(force.remote) (\($0))" } ?? force.remote), overwriting its history there: the remote's \(force.branch), at \(shortCommit(force.expectedCommit)), is replaced by this project's \(shortCommit(force.localCommit)) “\(force.localSubject)”, and \(force.overwrittenCount == 1 ? "1 commit" : "\(force.overwrittenCount) commits") on the remote will no longer be on \(force.branch): \(named.joined(separator: ", "))\(more). This cannot be undone from Apelin. If the remote's \(force.branch) changes before the push, nothing is pushed. Each forced push needs your approval, in every mode."
        case let .squash(squash):
            let named = squash.commits.prefix(10).map { "\(shortCommit($0.commit)) “\($0.subject)”" }
            let more = squash.count > named.count ? ", and \(squash.count - named.count) more" : ""
            let published = squash.published > 0 ? squash.upstream.map { " \($0) already has \(squash.published == squash.count ? "all of them" : "\(squash.published) of them"): publishing the squash will need a forced push, which asks on its own." } ?? "" : ""
            return "Squashes \(squash.count) commits on \(squash.branch) into one with the message below, on \(shortCommit(squash.base)): \(named.joined(separator: ", "))\(more). The files stay as they are and nothing is pushed; the old commits stay in the branch's reflog.\(published) Each squash needs your approval."
        case let .feedback(f): return "Posts this title and body as a public issue on \(f.repository) under your GitHub account, where anyone can read it; Apelin adds its version, the iOS version and the bootstrap below it. Each one needs your approval."
        case let .feedbackEdit(e): return "Replaces the \([e.title.map { _ in "title" }, e.body.map { _ in "body" }].compactMap(\.self).joined(separator: " and ")) of issue #\(e.number) on \(e.repository), which your GitHub account opened and anyone can read, with the text below; the line Apelin added below the body stays as it is. Each edit needs your approval."
        case let .repositoryCreate(r): return "Creates the empty \(r.visibility.rawValue) repository \(r.owner.map { "\($0)/\(r.name) on GitHub" } ?? "\(r.name) on your GitHub account"), where \(r.visibility == .public ? "anyone can see it" : "only people given access can see it"). Each repository needs your approval."
        case let .repositoryFork(f):
            let destination = f.organization.map { "into organization \($0)" } ?? "to your GitHub account"
            let renamed = f.name.map { " as \($0)" } ?? ""
            let branchNote = f.defaultBranchOnly == true ? " (default branch only)" : ""
            return "Forks \(f.repository) \(destination)\(renamed)\(branchNote) on GitHub. Each fork needs your approval."
        case let .issueCreate(i): return "Opens this issue on \(i.repository) under your GitHub account, where everyone who can see that repository can read it; Apelin adds its version, the iOS version and the bootstrap below it. Each one needs your approval."
        case let .issueComment(c): return "Posts this comment on issue #\(c.issueNumber) of \(c.repository) under your GitHub account, where everyone who can see that repository can read it; Apelin adds its version, the iOS version and the bootstrap below it. Each comment needs your approval."
        case let .workflowDispatch(w): return "Runs GitHub Actions workflow \(w.workflow) on \(w.repository) at ref \(w.ref) under your GitHub account. Each workflow dispatch needs your approval."
        case let .packagePublish(pub):
            let (what, builds, pronoun, list) = packageSummary(pub.packages)
            return "Publishes \(what) to your package repository \(pub.repository) on GitHub, as \(builds) made \(pronoun): \(list). Anyone who adds its source\(pub.sourceURL.map { " (\($0))" } ?? "") can install \(pronoun), and a version published there cannot be published again with other contents. Each publication needs your approval."
        case let .packageRelease(rel):
            let (what, builds, pronoun, list) = packageSummary(rel.packages)
            return "Publishes \(what) on GitHub as the release \(rel.tag) of \(rel.repository), tagged at commit \(rel.commit.prefix(7)), as \(builds) made \(pronoun): \(list). Anyone who can see the repository can download \(pronoun), a source that indexes its releases offers \(pronoun) to everyone who adds it, and a release's files are never replaced. Each release needs your approval."
        case let .externalBuild(b): return "Runs this workspace's own build script, \(b.script), as mobile with the prepared toolchain: it can run any code in the repository. Each build of a workspace needs your approval."
        case .packageRemoval:
            guard let removed = facts.removedPackage else { return "Removing a package requires your approval." }
            return "Removing \(removed.packageID) \(removed.version)\((removed.project ?? removed.projectID).map { ", installed by the project \($0)," } ?? "") requires your approval."
        case let .otherProject(reach):
            let full = reach.text ?? ""
            let text = full.count > 400 ? String(full.prefix(400)) + "…" : full
            let what = switch reach.action {
            case "create": "opens a conversation in the project \(reach.projectName) whose agent reads this as your message: “\(text)”"
            case "send": "sends a conversation of the project \(reach.projectName) this as your message: “\(text)”"
            case "list": "lists the conversations of the project \(reach.projectName)"
            default: "reads a conversation of the project \(reach.projectName)"
            }
            return "This \(what). Each call that reaches another project needs your approval."
        case let .resetToRemote(reset): return reset.reason
        case let .screenControl(use): return "\(screenPhrase(use)) \(screenNote)"
        case let .gitSettings(summary): return "This changes \(summary) for every project. Each change needs your approval."
        case .none, .descriptionChanged, .command, .rootCommand: return "This action changes this device. Review it before running."
        }
    }

    private static func packageSummary(_ packages: [PackagePublishApproval.Package]) -> (what: String, builds: String, pronoun: String, list: String) {
        let one = packages.count == 1
        let list = packages.map { "\($0.packageID) \($0.version) for \($0.bootstrap) (\($0.architecture))" }.joined(separator: "; ")
        return (one ? "this package" : "these \(packages.count) packages", one ? "its build" : "their builds", one ? "it" : "them", list)
    }

    private static let screenNote = "Ask Before Using the Screen is on, so each use of the screen needs your approval, in every mode."

    private static func screenPhrase(_ use: ScreenControlApproval) -> String {
        let app: (String?) -> String = { $0.map { "the app \($0)" } ?? "the app in front, whichever it is" }
        return switch use {
        case let .readTree(targetID): "Reads what is on the screen: the text and controls of \(app(targetID))."
        case let .interact(_, .pressButton(button)): actionPhrase(.pressButton(button)) + "."
        case let .interact(targetID, action): "\(actionPhrase(action)) in \(app(targetID))."
        case let .command(invocation, _): commandPhrase(invocation)
        }
    }

    private static func actionPhrase(_ action: UIAction) -> String {
        let fmt: (Double) -> String = { $0.rounded() == $0 && abs($0) < 1e9 ? String(Int($0)) : String($0) }
        let point: (Double, Double) -> String = { "(\(fmt($0)), \(fmt($1)))" }
        return switch action {
        case let .tap(x, y): "Taps the screen at \(point(x, y))"
        case let .tapElement(id): id.hasPrefix("text:") ? "Taps “\(id.dropFirst(5))”" : "Taps the element \(id)"
        case let .typeText(text): "Types “\(text.count > 200 ? String(text.prefix(200)) + "…" : text)”"
        case let .swipe(x1, y1, x2, y2, _): "Swipes from \(point(x1, y1)) to \(point(x2, y2))"
        case let .pressButton(button):
            switch button {
            case "wake": "Presses wake, which turns the screen on"
            case "unlock": "Unlocks the device, with the passcode saved in Apelin's Settings when it is locked, and goes to the Home Screen"
            case "home": "Presses Home, which sends the app in front to the home screen"
            case "lock": "Presses the side button, which turns the screen off and locks the device"
            default: "Presses \(button)"
            }
        }
    }

    private static func commandPhrase(_ invocation: RunCodeInvocation) -> String {
        if case let .argv(argv) = invocation, let program = argv.first, (program as NSString).lastPathComponent.lowercased() == "icli", argv.count >= 4, !argv[3].hasPrefix("-") {
            switch (argv[1], argv[2]) {
            case ("url", "open"): return "Opens \(argv[3]) on this device, in the app that handles it, which comes to the front."
            case ("app", "launch"): return "Opens the app \(argv[3]) on this device, which comes to the front."
            default: break
            }
        }
        return switch invocation.screenProgram {
        case "uiopen": "Runs uiopen, which opens an app or a link on this device and brings it to the front."
        case "uishoot": "Runs uishoot, which takes a screenshot of whatever is on the screen."
        default: "Runs icli, which can open apps and links, read what is on the screen and act on it, whatever app is in front."
        }
    }

    static func shortCommit(_ commit: String) -> String {
        String(commit.prefix(7))
    }
}

enum ApprovalFingerprint {
    static func make(tool: String, arguments: JSONValue, workingDirectory: String, projectID: String, digest: String?) -> String {
        let material: JSONValue = .object(["tool": .string(tool), "arguments": arguments, "cwd": .string(workingDirectory), "project": .string(projectID), "digest": digest.map { .string($0) } ?? .null])
        return SHA256.hash(data: Data(material.canonicalJSON.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
