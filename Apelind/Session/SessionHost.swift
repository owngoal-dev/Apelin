import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Session host (`apelind-session`): owns task registry, workers, install bridge, terminals, tool hosts, and notices.
final class SessionHost: @unchecked Sendable {
    let installRoot: String
    let home: String
    let stateDirectory: URL
    let registry: TaskRegistry
    let workers: WorkerSupervisor
    let dataFolder: DataFolder
    let approvals: ApprovalLedger
    let artifacts: ArtifactRegistry
    let installations: InstallationStore
    let install: InstallBridge
    let scopes: FileScopes
    let editor: ProtectedEditor
    let terminals: TerminalHost
    let toolHosts: ToolHostSessions
    let notices: AgentNotices
    private var resumers: [TaskKind: @Sendable (TaskRegistry.Record) async -> Bool] = [:]
    private let proxy: WorkerChannel
    private var lastReport: WorkReport?
    @objc private dynamic var pidFile: URL {
        stateDirectory.appendingPathComponent("session.pid")
    }

    init(installRoot: String, ownPath: String) {
        self.installRoot = installRoot
        home = RoothideRoot.mobileHome(for: ownPath)
        stateDirectory = URL(fileURLWithPath: bootstrapPath("/var/lib/apelin", installRoot: installRoot), isDirectory: true)
        registry = TaskRegistry(directory: stateDirectory.appendingPathComponent("tasks", isDirectory: true))
        workers = WorkerSupervisor(installRoot: installRoot, home: home)
        dataFolder = DataFolder(home: home)
        approvals = ApprovalLedger(directory: stateDirectory.appendingPathComponent("approvals", isDirectory: true))
        artifacts = ArtifactRegistry(file: stateDirectory.appendingPathComponent("artifacts.json"))
        installations = InstallationStore(directory: stateDirectory.appendingPathComponent("installations", isDirectory: true))
        install = InstallBridge(
            paths: .init(installRoot: installRoot, dataFolder: dataFolder.root.path, staging: stateDirectory.appendingPathComponent("staging", isDirectory: true)),
            service: IrisinInstallService(), registry: registry, artifacts: artifacts, installations: installations,
            packages: DpkgStatusDatabase(installRoot: installRoot), fileLists: DpkgFileLists(installRoot: installRoot), approvals: approvals,
        )
        scopes = FileScopes(installRoot: installRoot, dataFolder: dataFolder)
        editor = ProtectedEditor(installRoot: installRoot, backups: BackupStore(home: home))
        terminals = TerminalHost(installRoot: installRoot, home: home, scopes: scopes, registry: registry)
        toolHosts = ToolHostSessions(installRoot: installRoot, home: home, attachments: stateDirectory.appendingPathComponent("attachments", isDirectory: true))
        notices = AgentNotices(stateDirectory: stateDirectory, sessions: dataFolder.sessions)
        proxy = WorkerChannel(adopting: WorkerMain.channelDescriptor)
        resumers[.install] = { [install] in await install.resume($0) }
        let restart = TaskResume(registry: registry) { [unowned self] record, request in
            guard let role = record.owner else { throw ApelinError(.internal, "task \(record.id) has no worker") }
            if record.kind == .build {
                await artifacts.forget(buildID: record.id)
            }
            return try await workers.worker(role, instance: record.ownerKey).call(request, descriptors: [], taskID: record.id, resumed: true).0
        }
        resumers[.build] = { await restart.resume($0) }
        resumers[.environment] = { await restart.resume($0) }
    }

    @objc dynamic func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        var metadata = stat()
        guard fstat(WorkerMain.channelDescriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFSOCK else {
            NSLog("apelind-session: start this through apelind")
            exit(EX_USAGE)
        }
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data("\(getpid())\n".utf8).write(to: pidFile, options: .atomic)

        let ready = DispatchSemaphore(value: 0)
        Task {
            // Serialize worker events and exits so terminal states never overtake prior artifacts.
            let feed = TaskEventFeed<WorkerNews> { [self] news in
                switch news {
                case let .event(worker, taskID, kind, payload):
                    guard let record = await registry.record(taskID), record.owner == worker.role, record.ownerKey == worker.key else { return }
                    if worker.role == .build, kind == "artifact" {
                        await artifacts.record(event: payload, buildID: taskID)
                    }
                    if worker.role == .agent, kind == "title", let key = worker.key, let title = AgentConversationRules.title(payload?["text"]?.stringValue) {
                        await AgentSessionTable.shared.setTitle(title, session: key)
                    }
                    await registry.append(taskID, kind: kind, payload: payload)
                    await notices.relayed(record, kind: kind, payload: payload)
                case let .exit(worker):
                    await registry.ownerExited(role: worker.role, key: worker.key)
                    if worker.role == .agent {
                        await toolHosts.closeAll(ownedBy: .worker(.agent, instance: worker.key))
                    }
                }
            }
            await workers.configure(
                onRequest: { [self] worker, req in
                    await Dispatcher.handle(HostRequest(request: req.request, descriptors: req.descriptors, caller: .worker(worker.role, instance: worker.key)), host: self)
                },
                onEvent: { worker, frame in
                    guard let taskID = frame.header.taskID, let kind = frame.header.name else { return }
                    let payload = frame.body.isEmpty ? nil : try? JSONCoding.decode(JSONValue.self, from: frame.body)
                    feed.send(.event(worker, taskID, kind, payload))
                },
                onExit: { feed.send(.exit($0)) },
                isBusy: { [self] role, key in await registry.hasActiveTask(owner: role, key: key) },
            )
            await install.prepareStartupMaintenance()
            for record in await registry.load() {
                if let resumer = resumers[record.kind], await resumer(record) {
                    continue
                }
                await registry.interrupt(record.id)
            }
            await install.beginStartupMaintenance()
            ready.signal()
        }
        ready.wait()

        proxy.onRequest { [self] req in await Dispatcher.handle(HostRequest(request: req.request, descriptors: req.descriptors, caller: .app), host: self) }
        proxy.onControl {
            [self] in if $0.header.name == WorkerControl.shutdown {
                shutdown()
            }
        }
        proxy.onClose { [self] in shutdown() }
        proxy.start()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "wiki.qaq.apelind.session.report"))
        timer.schedule(deadline: .now(), repeating: .seconds(2))
        timer.setEventHandler { [self] in Task { await reportWork() } }
        timer.activate()
        dispatchMain()
    }

    private func reportWork() async {
        await workers.sweep()
        let report = await WorkReport(activeTasks: registry.activeCount, workers: workers.count, toolHosts: toolHosts.count, tasksByKind: registry.activeByKind)
        guard report != lastReport else { return }
        lastReport = report
        try? proxy.sendControl(WorkerControl.work, body: report)
    }

    @objc private dynamic func shutdown() {
        Task {
            await terminals.stopAll()
            await toolHosts.stopAll()
            await workers.stopAll()
            AgentRunCode.stopAll()
            unlink(pidFile.path)
            exit(0)
        }
    }

    func forward(_ request: HostRequest, to role: WorkerRole, instance: String? = nil) async -> HostReply {
        do { return try await workers.worker(role, instance: instance).call(request.request, descriptors: request.descriptors) }
        catch { return request.fail((error as? ApelinError) ?? ApelinError(.unavailable, String(describing: error))) }
    }

    func startTask(_ request: HostRequest, kind: TaskKind, role: WorkerRole, instance: String? = nil, resumable: Bool = false) async -> HostReply {
        let handle = await registry.create(kind: kind, owner: role, ownerKey: instance)
        if case let .worker(.agent, session?) = request.caller {
            await AgentSessionTable.shared.recordStarted(handle.taskID, session: session)
        }
        if resumable {
            await registry.setResume(handle.taskID, TaskResume.plan(request.request, descriptorCount: request.descriptors.count, caller: request.caller))
        }
        do {
            let worker = try await workers.worker(role, instance: instance)
            let (reply, descriptors) = try await worker.call(request.request, descriptors: request.descriptors, taskID: handle.taskID)
            if case let .failure(error) = reply.result {
                await registry.finish(handle.taskID, .failed, message: error.description)
                return (reply, descriptors)
            }
            return (.success(request.requestID, handle), [])
        } catch {
            let failure = (error as? ApelinError) ?? ApelinError(.unavailable, String(describing: error))
            await registry.finish(handle.taskID, .failed, message: failure.description)
            return request.fail(failure)
        }
    }

    func attach<R: TaskAttachRequest>(_ request: HostRequest, _: R.Type) async -> HostReply {
        await request.serve(R.self) { try await registry.attach($0.taskID, as: R.operation, afterSeq: $0.afterSeq, waitMilliseconds: $0.waitMilliseconds) }
    }

    func cancel<R: TaskCancelRequest>(_ request: HostRequest, _: R.Type) async -> HostReply {
        await request.serve(R.self) { cancel in
            let record = try await registry.requestCancel(cancel.taskID)
            guard !record.state.isTerminal else { return Acknowledged() }
            if let role = record.owner, let worker = await workers.existing(role, instance: record.ownerKey) {
                try worker.channel.sendControl(WorkerControl.cancel, taskID: cancel.taskID)
            } else {
                await registry.finish(cancel.taskID, .cancelled)
            }
            return Acknowledged()
        }
    }
}

enum WorkerNews: Sendable { case event(WorkerProcess, TaskID, String, JSONValue?); case exit(WorkerProcess) }
