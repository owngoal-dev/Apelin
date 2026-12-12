@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import struct ApelinToolCore.ToolManifestPolicy
import Darwin
import Foundation
import KWWKAgent
import KWWKAI

struct TemporaryHome {
    let home: URL
    let dataRoot: ApelinDataRoot
    let project: ProjectIdentity
    let projectURL: URL

    init(projectName: String = "Hello", projectID: String? = nil) throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("apelin-agent-tests-\(UUID().uuidString)", isDirectory: true)
        dataRoot = ApelinDataRoot(home: home)
        let id = projectID ?? "project-\(UUID().uuidString.prefix(8))"
        project = try ProjectIdentity(id: id, name: ProjectName(projectName))
        projectURL = dataRoot.project(named: project.name)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
    }

    func write(_ relative: String, _ content: String) throws {
        let url = projectURL.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    func read(_ relative: String) throws -> String {
        try String(contentsOf: projectURL.appendingPathComponent(relative), encoding: .utf8)
    }

    private func writeJSON(_ obj: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]).write(to: url)
    }

    @discardableResult
    func addProject(name: String, id: String, displayName: String? = nil, external: Bool = false) throws -> ProjectIdentity {
        let identity = try ProjectIdentity(id: id, name: ProjectName(name))
        var obj: [String: Any] = ["projectID": id]
        if let displayName {
            obj["displayName"] = displayName
        }
        if external {
            obj["kind"] = "workspace"
        }
        try writeJSON(obj, to: dataRoot.project(named: identity.name).appendingPathComponent("apelin-project.json"))
        return identity
    }

    @discardableResult
    func writeBuildArtifact(
        buildID: String, projectID: String? = nil, configuration: String = "Release", bootstrap: String = "roothide",
        packageID: String = "com.example.clock", version: String = "1.0.0", architecture: String = "iphoneos-arm64e",
        digest: String = "sha256:aaa", packagingDigest: String? = nil, createFile: Bool = true,
    ) throws -> URL {
        let debDir = dataRoot.url.appendingPathComponent("Builds/packages", isDirectory: true)
        try FileManager.default.createDirectory(at: debDir, withIntermediateDirectories: true)
        let deb = debDir.appendingPathComponent("\(packageID)_\(version)_\(architecture).deb")
        if createFile {
            try Data("deb-\(buildID)".utf8).write(to: deb)
        }
        var obj: [String: Any] = [
            "buildID": buildID, "projectID": projectID ?? project.id, "configuration": configuration, "bootstrap": bootstrap,
            "packageID": packageID, "packageVersion": version, "architecture": architecture, "path": deb.path, "digest": digest,
        ]
        if let packagingDigest {
            obj["packagingDigest"] = packagingDigest
        }
        try writeJSON(obj, to: dataRoot.url.appendingPathComponent("Builds/artifacts/\(buildID).json"))
        return deb
    }

    func linkDistribution(fullName: String, sourceURL: String? = "https://someone.github.io/packages/", projectID: String) throws {
        var obj: [String: Any] = ["fullName": fullName, "projectID": projectID]
        if let sourceURL {
            obj["sourceURL"] = sourceURL
        }
        try writeJSON(obj, to: dataRoot.url.appendingPathComponent("Settings/distribution.json"))
    }

    func host(
        _ transport: FakeHost = .standard(), sessionID: String = UUID().uuidString,
        project: ProjectIdentity? = nil, temporaryID: String? = nil, modelChoice: SessionModelChoice = SessionModelChoice(),
    ) -> HostClient {
        let p = project ?? self.project
        return HostClient(
            service: ApelinService(transport: transport), sessionID: sessionID, project: p,
            projectURL: dataRoot.workspace(for: p.name, temporaryID: temporaryID), projectsURL: dataRoot.projects, modelChoice: modelChoice,
        )
    }

    func session(
        id: String = UUID().uuidString, provider: ProviderConfiguration, mode: ApprovalMode = .relaxed,
        approval: ApprovalPolicy? = nil, temporaryID: String? = nil, project: ProjectIdentity? = nil,
        thinking: ThinkingLevel = .off, serviceTier: ServiceTier? = nil, modelLimits: AgentModelLimits? = nil,
        maxTurns: Int? = nil, installRoot: String? = nil, systemState: SystemStateSource = .device,
        network: NetworkPath = NetworkPath { true }, hostRestarted: Bool = false,
        toolExtensionPolicy: ToolManifestPolicy = ToolManifestPolicy(), fake: FakeHost = .standard(),
        digests: (any ApprovalDigestStore)? = MockDigestLedger(), credentials: any CredentialSource = DeliveredCredentialSource(),
    ) async throws -> AgentSession {
        let p = project ?? self.project
        let config = AgentSessionConfiguration(
            id: id, project: p, temporaryID: temporaryID, provider: provider, approval: approval ?? ApprovalPolicy(mode: mode),
            dataRoot: dataRoot, thinking: thinking, serviceTier: serviceTier, modelLimits: modelLimits, maxTurns: maxTurns,
            installRoot: installRoot, systemState: systemState, network: network, hostRestarted: hostRestarted,
            toolExtensionPolicy: toolExtensionPolicy,
        )
        return try await AgentSession(
            configuration: config, host: host(fake, sessionID: id, project: p, temporaryID: temporaryID),
            digests: digests, credentials: credentials,
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: home)
    }
}

final class FakeHost: ApelinTransport, @unchecked Sendable {
    typealias Answer = @Sendable (WireRequest) throws -> (Encodable & Sendable, [OwnedDescriptor])

    private let lock = PthreadLock()
    private var answers: [AppOperation: Answer] = [:]
    private var taskBatches: [String: TaskEventBatch] = [:]
    private var log: [WireRequest] = []

    func on(_ operation: AppOperation, _ answer: @escaping Answer) {
        lock.withLock { answers[operation] = answer }
    }

    func on(_ operation: AppOperation, reply: some Encodable & Sendable) {
        on(operation) { _ in (reply, []) }
    }

    func fail(_ operation: AppOperation, _ error: ApelinError) {
        on(operation) { _ in throw error }
    }

    func onTask(
        _ startOp: AppOperation, attach attachOp: AppOperation? = nil, kind: TaskKind = .environment,
        taskID: String = "task-1", events: [(String, ApelinCore.JSONValue?)],
    ) {
        let b = batch(taskID, events)
        lock.withLock { taskBatches[taskID] = b }
        on(startOp, reply: TaskHandle(taskID: TaskID(taskID), kind: kind))
        on(attachOp ?? kind.attachOperation) { [weak self] (req: WireRequest) -> (any Encodable & Sendable, [OwnedDescriptor]) in
            let id = (try? JSONDecoder().decode(ApelinCore.JSONValue.self, from: req.payload))?["taskID"]?.stringValue ?? taskID
            return (self?.lock.withLock { self?.taskBatches[id] } ?? batch(id, [stateEvent(.succeeded)]), [])
        }
    }

    var requests: [WireRequest] {
        lock.withLock { log }
    }

    var operations: [AppOperation] {
        lock.withLock { log.map(\.operation) }
    }

    func requests<R: OperationRequest>(_: R.Type) -> [R] {
        requests.filter { $0.operation == R.operation }.compactMap { try? $0.decode(R.self) }
    }

    func clearRequests() {
        lock.withLock { log.removeAll() }
    }

    func call(_ request: WireRequest, descriptors _: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        let answer = lock.withLock { () -> Answer? in log.append(request); return answers[request.operation] }
        guard let answer else { return (.failure(request.requestID, .unimplemented(request.operation)), []) }
        do {
            let (value, descriptors) = try answer(request)
            return (.success(request.requestID, AnyEncodable(value)), descriptors)
        } catch let error as ApelinError { return (.failure(request.requestID, error), []) }
    }

    static func standard() -> FakeHost {
        let host = FakeHost()
        for op: AppOperation in [
            .respring, .gitStage, .gitUnstage, .gitRemoteRemove, .gitAuthorSet, .gitCredentialSet,
            .gitCredentialRemove, .agentPrompt, .agentAbort, .agentClose, .toolHostClose,
        ] {
            host.on(op, reply: Acknowledged())
        }
        host.on(.agentRunCode, reply: AgentRunCodeResponse(exitCode: 0, stdout: "ok", stderr: ""))
        host.onTask(.buildStart, kind: .build, taskID: "build-1", events: [
            ("artifact", try? ApelinCore.JSONValue(encoding: BuildArtifact(artifactID: "artifact-1", digest: "deb-digest-1", packageID: "wiki.qaq.hello", version: "1.0", buildID: "build-1", path: "/tmp/hello.deb"))),
            stateEvent(.succeeded),
        ])
        host.onTask(.installPackage, kind: .install, taskID: "tx-1", events: [
            ("result", try? ApelinCore.JSONValue(encoding: InstallResult(installationID: "inst-1", transactionID: "tx-1", packageID: "wiki.qaq.hello", version: "1.0"))),
            stateEvent(.succeeded),
        ])
        host.onTask(.removePackage, kind: .install, taskID: "tx-2", events: [stateEvent(.succeeded)])
        let loaded = ApelinProtocol.ConfirmLoadedResponse(loaded: true, evidence: [
            LoadEvidence(kind: "log", passed: true, detail: "Hello loaded build-1"), LoadEvidence(kind: "filter", passed: true, detail: "matches"),
        ])
        host.onTask(.confirmLoaded, kind: .confirmLoaded, taskID: "confirm-1", events: [(TaskEvent.stateKind, .object([
            "state": .string(TaskState.succeeded.rawValue),
            ApelinProtocol.ConfirmLoadedResponse.stateMember: (try? ApelinCore.JSONValue(encoding: loaded)) ?? .null,
        ]))])
        host.on(.logStream, reply: batch("log-1", [stateEvent(.succeeded)]))
        host.on(.crashList, reply: CrashListResponse(reports: []))
        host.on(.crashOpen) { _ in (CrashOpenResponse(descriptor: DescriptorSlot(index: 0), size: 0), [descriptor(holding: Data())]) }
        host.on(.crashSymbolicate) { req in try (CrashSymbolicateResponse(id: req.decode(CrashSymbolicateRequest.self).id, process: "App"), []) }
        host.on(.captureScreen) { _ in (ApelinProtocol.CaptureScreenResponse(image: DescriptorSlot(index: 0), width: 1, height: 1), [descriptor(holding: Data([0x89, 0x50, 0x4E, 0x47]))]) }
        host.on(.readUITree, reply: ApelinProtocol.ReadUITreeResponse(tree: .object(["elements": .array([])])))
        host.on(.uiAction, reply: ApelinProtocol.UIActionResponse())
        host.on(.sdkList, reply: SDKListResponse(sdks: [SDKRecord(id: "iPhoneOS16.5", canonicalName: "iPhoneOS16.5", version: "16.5", path: "/nonexistent", digest: "sha256:sdk")]))
        host.on(.projectCheck, reply: ProjectCheckResponse(passed: true, diagnostics: []))
        host.on(.extensionList, reply: ExtensionListResponse(extensions: [DevelopmentExtension(
            id: "wiki.qaq.apelin.dev.tweak", version: "1.0", kind: .tweak, displayName: "Tweak",
            templates: [TemplateSummary(id: "wiki.qaq.apelin.dev.tweak/tweak", displayName: "Tweak", parameters: [
                TemplateParameter(name: "filter", kind: "string", defaultValue: .string("com.apple.springboard")),
            ])],
        )]))
        host.on(.projectCreate) { let r = try $0.decode(ProjectCreateRequest.self); return (ProjectCreateResponse(projectID: "project-1", name: r.name, path: "/Projects/\(r.name)"), []) }
        host.on(.projectRename) { let r = try $0.decode(ProjectRenameRequest.self); return (ProjectRenameResponse(projectID: r.projectID, displayName: r.displayName, changed: true), []) }
        host.on(.projectDelete) { let r = try $0.decode(ProjectDeleteRequest.self); return (ProjectDeleteResponse(projectID: r.projectID, projectName: r.projectName ?? ""), []) }
        host.on(.gitStatus, reply: GitStatusResponse(branch: "main", head: "abc123", entries: []))
        host.on(.gitDiff, reply: GitDiffResponse(diff: ""))
        host.on(.gitCommit, reply: GitCommitResponse(commitID: "def456"))
        host.on(.gitInit, reply: GitInitResponse(branch: "main"))
        let comp = GitBranchComparison(branch: "main", local: "abc123", localSubject: "Mine", remote: "abc123")
        host.onTask(.gitFetch, taskID: "git-fetch", events: [
            ("result", .object(["remote": .string("origin"), "updated": .array([]), "comparison": (try? ApelinCore.JSONValue(encoding: comp)) ?? .null])),
            stateEvent(.succeeded),
        ])
        host.onTask(.gitPull, taskID: "git-pull", events: [("result", .object(["branch": .string("main"), "upToDate": .bool(true)])), stateEvent(.succeeded)])
        host.onTask(.gitPush, taskID: "git-push", events: [("result", .object(["remote": .string("origin"), "branch": .string("main"), "commit": .string("abc123")])), stateEvent(.succeeded)])
        host.onTask(.gitCloneInto, taskID: "git-clone", events: [("result", .object(["branch": .string("main"), "commit": .string("abc123")])), stateEvent(.succeeded)])
        host.onTask(.archiveExtract, taskID: "extract", events: [("result", .object(["extracted": .number(2), "skipped": .number(0)])), stateEvent(.succeeded)])
        host.on(.gitRemoteList, reply: GitRemoteListResponse(remotes: []))
        host.on(.gitRemoteSet) { let r = try $0.decode(GitRemoteSetRequest.self); return (GitRemoteSetResponse(remote: GitRemoteSummary(name: r.name, url: r.url)), []) }
        host.on(.gitSettings, reply: GitSettingsResponse(credentials: [GitCredentialSummary(host: "github.com", username: "octocat")]))
        host.on(.gitRepositoryCreate) {
            let r = try $0.decode(GitRepositoryCreateRequest.self)
            let full = (r.owner ?? "someone") + "/" + r.name
            return (GitRepositoryCreateResponse(fullName: full, cloneURL: "https://github.com/\(full).git", url: "https://github.com/\(full)"), [])
        }
        host.on(.gitIssueCreate) { let r = try $0.decode(GitIssueCreateRequest.self); return (GitIssueCreateResponse(number: 7, url: "https://github.com/\(r.repository)/issues/7", repository: r.repository), []) }
        host.on(.feedbackSend, reply: FeedbackSendResponse(number: 7, url: "https://github.com/owngoal-dev/Apelin/issues/7"))
        host.on(.feedbackRead, reply: FeedbackReadResponse(
            number: 12, url: "https://github.com/owngoal-dev/Apelin/issues/12", title: "The build log stops early",
            body: "It ends before the link step.", footer: "Sent with Apelin 0.2.7 (18) · iOS 17.3.1 · rootless",
            author: "someone", state: "open", isAuthor: true,
        ))
        host.on(.feedbackEdit) {
            let r = try $0.decode(FeedbackEditRequest.self)
            return (FeedbackEditResponse(number: r.number, url: "https://github.com/owngoal-dev/Apelin/issues/\(r.number)", title: r.title ?? r.expectedTitle, body: r.body ?? r.expectedBody), [])
        }
        host.on(.agentOpen, reply: AgentOpenResponse(sessionID: "child-session", task: TaskHandle(taskID: TaskID("child-task"), kind: .agent)))
        host.on(.agentList, reply: AgentListResponse(sessions: []))
        host.on(.agentAttach, reply: batch("child-task", [("finished", .object(["reason": .string("completed")]))]))
        host.on(.toolchainStatus, reply: ToolchainStatusResponse(toolchains: [], activeTasks: []))
        host.on(.toolchainCatalog, reply: ToolchainCatalogResponse(products: []))
        host.on(.toolHostOpen, reply: ToolHostOpenResponse(sessionID: "tool-session-1"))
        host.on(.toolHostCall) { try (ToolHostCallResponse(text: "\($0.decode(ToolHostCallRequest.self).tool) ran"), []) }
        return host
    }
}

struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

func batch(_ taskID: String, _ events: [(String, ApelinCore.JSONValue?)]) -> TaskEventBatch {
    let numbered = events.enumerated().map { TaskEvent(seq: EventSeq(UInt64($0.offset + 1)), kind: $0.element.0, payload: $0.element.1) }
    let state = numbered.last { $0.kind == TaskEvent.stateKind }?.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)) ?? .running
    return TaskEventBatch(taskID: TaskID(taskID), events: numbered, state: state, lastSeq: numbered.last?.seq ?? .start, finished: state.isTerminal)
}

func stateEvent(_ state: TaskState, _ message: String? = nil) -> (String, ApelinCore.JSONValue?) {
    var payload: [String: ApelinCore.JSONValue] = ["state": .string(state.rawValue)]
    if let message {
        payload["message"] = .string(message)
    }
    return (TaskEvent.stateKind, .object(payload))
}

func descriptor(holding data: Data) -> OwnedDescriptor {
    let path = NSTemporaryDirectory() + "apelin-agent-test-\(UUID().uuidString)"
    FileManager.default.createFile(atPath: path, contents: data)
    let fd = open(path, O_RDONLY)
    unlink(path)
    return OwnedDescriptor(adopting: fd)
}

func toolText(_ result: AgentToolResult) -> String {
    result.content.compactMap {
        if case let .text(t) = $0 {
            t.text
        } else {
            nil
        }
    }.joined(separator: "\n")
}

actor MockDigestLedger: ApprovalDigestStore {
    var current: [DescriptionKind: String] = [.build: "build-template", .packaging: "packaging-template"]
    var template: [DescriptionKind: String] = [.build: "build-template", .packaging: "packaging-template"]
    var approved: Set<String> = []
    var artifacts: [String: String] = [:]

    func state(of kind: DescriptionKind, for project: ProjectIdentity) -> DescriptionState {
        let digest = current[kind]!
        if digest == template[kind] {
            return DescriptionState(digest: digest, baseline: .matchesTemplate)
        }
        if approved.contains("\(project.id)/\(kind.rawValue)/\(digest)") {
            return DescriptionState(digest: digest, baseline: .approved)
        }
        return DescriptionState(digest: digest, baseline: .changed(diff: "- \(template[kind]!)\n+ \(digest)"))
    }

    func change(_ kind: DescriptionKind, to digest: String) {
        current[kind] = digest
    }

    func addArtifact(_ artifactID: String, packaging digest: String) {
        artifacts[artifactID] = digest
    }

    func packagingState(ofArtifact artifactID: String, for project: ProjectIdentity) -> DescriptionState? {
        guard let digest = artifacts[artifactID] else { return nil }
        if approved.contains("\(project.id)/packaging/\(digest)") {
            return DescriptionState(digest: digest, baseline: .approved)
        }
        return DescriptionState(digest: digest, baseline: .changed(diff: "a package not approved before"))
    }

    func record(_ request: ApprovalRequest, decision: ApelinAgentWorker.ApprovalDecision) {
        guard case .approve = decision, case let .descriptionChanged(kind, digest, _) = request.detail else { return }
        approved.insert("\(request.projectID)/\(kind.rawValue)/\(digest)")
    }
}

final class ToolHarness: @unchecked Sendable {
    let home: TemporaryHome
    let fake: FakeHost
    let digests: MockDigestLedger
    let gate: ApprovalGate
    let runner: ToolRunner
    private let lock = NSLock()
    private var _asked: [ApprovalRequest] = []
    private var autoDecision: ApelinAgentWorker.ApprovalDecision?

    var asked: [ApprovalRequest] {
        lock.withLock { _asked }
    }

    func clearAsked() {
        lock.withLock { _asked.removeAll() }
    }

    init(
        projectName: String = "Hello", project: ProjectIdentity? = nil, temporaryID: String? = nil,
        mode: ApprovalMode = .confirm, presets: ApprovalPresets = .default, asksBeforeScreen: Bool = true,
        fake: FakeHost = .standard(), digests: MockDigestLedger = MockDigestLedger(),
        decision: ApelinAgentWorker.ApprovalDecision? = nil, readOnlyRoots: ReadOnlyRoots = .none,
        record: (@Sendable (AgentSessionEvent) async throws -> Void)? = nil, webFetch: WebFetch = .shared,
        journal: SessionJournal? = nil, onGitWalk: (@Sendable () -> Void)? = nil,
    ) throws {
        home = try TemporaryHome(projectName: projectName)
        self.fake = fake
        self.digests = digests
        autoDecision = decision
        let targetProject = project ?? home.project
        let workspace = home.dataRoot.workspace(for: targetProject.name, temporaryID: temporaryID)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let sinkBox = LockedBox<(@Sendable (ApprovalRequest) -> Void)?>(nil)
        let capturedGate = ApprovalGate {
            if case let .approvalRequested(request) = $0 {
                sinkBox.withValue { $0 }?(request)
            }
        }
        gate = capturedGate
        var root = try ScopedRoot(workspace)
        root.onGitWalk = onGitWalk
        let sessionID = UUID().uuidString
        runner = ToolRunner(
            sessionID: sessionID, project: targetProject, root: root,
            policy: ApprovalPolicy(mode: mode, presets: presets, asksBeforeScreen: asksBeforeScreen),
            host: HostClient(service: ApelinService(transport: fake), sessionID: sessionID, project: targetProject, projectURL: workspace, projectsURL: home.dataRoot.projects),
            digests: digests, gate: capturedGate, memory: MemoryStore(root: home.dataRoot.url),
            skills: home.dataRoot.skills, readOnlyRoots: readOnlyRoots, record: record, webFetch: webFetch, journal: journal,
        )
        let lock = lock
        sinkBox.withValue { box in
            box = { [weak self] request in
                let next: ApelinAgentWorker.ApprovalDecision? = lock.withLock { self?._asked.append(request); return self?.autoDecision }
                if let next {
                    Task { await digests.record(request, decision: next); try? await capturedGate.resolve(request.id, decision: next) }
                }
            }
        }
    }

    func setDecision(_ decision: ApelinAgentWorker.ApprovalDecision?) {
        lock.withLock { autoDecision = decision }
    }

    func run(_ tool: AgentToolName, _ args: KWWKAI.JSONValue = [:], callID: String = "c1", cancellation: CancellationHandle? = nil) async throws -> AgentToolResult {
        try await runner.run(.local(tool), toolCallID: callID, arguments: args, cancellation: cancellation)
    }

    func text(_ tool: AgentToolName, _ args: KWWKAI.JSONValue = [:], callID: String = "c1") async throws -> String {
        try await toolText(run(tool, args, callID: callID))
    }

    func json(_ tool: AgentToolName, _ args: KWWKAI.JSONValue = [:], callID: String = "c1") async throws -> [String: Any] {
        try await (JSONSerialization.jsonObject(with: Data(text(tool, args, callID: callID).utf8)) as? [String: Any]) ?? [:]
    }

    func remove() {
        home.remove()
    }
}

actor EventCollector {
    var events: [AgentSessionEvent] = []
    func add(_ event: AgentSessionEvent) {
        events.append(event)
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = PthreadLock()
    private var storage: T
    init(_ value: T) {
        storage = value
    }

    func withValue<R>(_ body: (inout T) throws -> R) rethrows -> R {
        try lock.withLock { try body(&storage) }
    }
}
