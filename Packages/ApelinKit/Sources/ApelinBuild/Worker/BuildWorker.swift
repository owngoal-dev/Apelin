import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation

/// Serves `extensionList`, `projectCreate`, `projectCheck`, `projectRename`, `projectDelete`, and `buildStart`
/// (emitting `stage`, `log`, `diagnostic`, `artifact`, and final `state` events). Resumed builds clear any prior
/// artifact record and work directory and restart under the same task ID.
public final class BuildWorker: @unchecked Sendable {
    private static let emptyWorkspaceTemplateID = "wiki.qaq.apelin.workspace/empty"
    private static let undeclaredWorkspaceBody = "workspace declares no build: add \"external\": {\"script\": \"<a project file>\"} to its apelin-project.json; the script writes one .deb into APELIN_PACKAGE_DIR"

    let installRoot: String
    let home: String
    let dataFolder: DataFolder
    let store: ProjectStore
    let registry: EnvironmentRegistry
    let extensionDirectory: URL
    private let lock = PthreadLock()
    private var running: [TaskID: BuildCancellation] = [:]

    init(installRoot: String, home: String, registry: EnvironmentRegistry? = nil, extensionDirectory: URL? = nil) {
        self.installRoot = installRoot
        self.home = home
        let folder = DataFolder(home: home)
        dataFolder = folder
        store = ProjectStore(dataFolder: folder)
        self.registry = registry ?? EnvironmentStores(dataFolder: folder)
        self.extensionDirectory = extensionDirectory ?? ExtensionCatalog.directory(installRoot: installRoot)
    }

    public convenience init(assignment: WorkerAssignment) {
        self.init(installRoot: assignment.installRoot, home: assignment.home)
    }

    var catalog: ExtensionCatalog {
        ExtensionCatalog(directory: extensionDirectory)
    }

    public typealias Emit = @Sendable (TaskID, String, JSONValue?) -> Void

    public func handle(_ request: ChannelRequest, emit: @escaping Emit) async -> (WireReply, [OwnedDescriptor]) {
        switch request.request.operation {
        case .extensionList: return await WorkerMain.serve(ExtensionListRequest.self, request) { _ in extensionList() }
        case .projectCreate: return await WorkerMain.serve(ProjectCreateRequest.self, request) { try projectCreate($0) }
        case .projectCheck: return await WorkerMain.serve(ProjectCheckRequest.self, request) { try projectCheck($0) }
        case .projectRename: return await WorkerMain.serve(ProjectRenameRequest.self, request) { try ProjectMetadata.rename($0, in: dataFolder) }
        case .projectDelete: return await WorkerMain.serve(ProjectDeleteRequest.self, request) { try ProjectDeletion.delete($0, in: dataFolder) }
        case .buildStart:
            guard let taskID = request.taskID else {
                return (.failure(request.request.requestID, ApelinError(.badRequest, "buildStart reaches apelin-build only as a task")), [])
            }
            return await WorkerMain.serve(BuildStartRequest.self, request) {
                try buildStart($0, taskID: taskID, resumed: request.resumed, emit: emit)
                return TaskHandle(taskID: taskID, kind: .build)
            }
        default: return WorkerMain.unimplemented(request)
        }
    }

    public func cancel(_ taskID: TaskID) {
        lock.withLock { running[taskID] }?.cancel()
    }

    /// Kill every build's tools on channel close so none writes into a resumed build's folder.
    @objc public dynamic func killAll() {
        lock.withLock { Array(running.values) }.forEach { $0.kill() }
    }

    // MARK: Extensions and projects

    func extensionList() -> ExtensionListResponse {
        let workspace = DevelopmentExtension(id: "wiki.qaq.apelin.workspace", version: "1", kind: .workspace, displayName: "Workspace", templates: [TemplateSummary(id: Self.emptyWorkspaceTemplateID, displayName: "Empty", summary: "An empty workspace. No SDK or toolchain is required.", byteCount: 0)])
        return ExtensionListResponse(extensions: [workspace] + catalog.extensions.map { found in
            guard let manifest = found.manifest else {
                return DevelopmentExtension(id: found.folderName, version: "", kind: Self.guessKind(found.folderName), displayName: found.folderName, problems: found.problems)
            }
            return DevelopmentExtension(
                id: manifest.id, version: manifest.version, kind: Self.kind(manifest.kind), displayName: manifest.displayName,
                templates: manifest.templates.map { template in
                    TemplateSummary(
                        id: "\(manifest.id)/\(template.id)", displayName: template.displayName, summary: template.summary,
                        byteCount: found.isUsable ? Self.templateByteCount(template, root: found.root) : nil,
                        parameters: template.parameters.map { TemplateParameter(name: $0.name, kind: $0.type, summary: $0.help ?? $0.label, defaultValue: $0.default?.value.jsonValue) },
                    )
                },
                problems: found.problems,
            )
        })
    }

    private static func templateByteCount(_ template: ExtensionManifest.Template, root: URL) -> Int64? {
        let directory = root.appendingPathComponent(template.directory, isDirectory: true)
        return try? template.files.reduce(Int64(0)) { try $0 + Int64(ProjectFiles.read($1.path, in: directory).count) }
    }

    static func kind(_ kind: ProjectKind) -> DevelopmentExtensionKind {
        switch kind {
        case .app: .app
        case .tweak: .tweak
        case .cli: .commandLineTool
        case .preferences: .preferenceBundle
        }
    }

    static func guessKind(_ name: String) -> DevelopmentExtensionKind {
        let suffixes: [(String, DevelopmentExtensionKind)] = [(".tweak", .tweak), (".cli", .commandLineTool), (".preferences", .preferenceBundle)]
        return suffixes.first { name.hasSuffix($0.0) }?.1 ?? .app
    }

    func projectCreate(_ request: ProjectCreateRequest) throws -> ProjectCreateResponse {
        if request.templateID == Self.emptyWorkspaceTemplateID {
            return try store.createEmpty(name: request.name, automaticallyName: request.automaticallyName == true)
        }
        let created = try store.create(templateID: request.templateID, name: request.name, values: request.values.mapValues(JSONDocument.init), catalog: catalog, registry: registry, automaticallyName: request.automaticallyName == true)
        return ProjectCreateResponse(projectID: created.projectID, name: created.name, path: created.root.path, baseline: created.baseline)
    }

    func projectCheck(_ request: ProjectCheckRequest) throws -> ProjectCheckResponse {
        if let (_, root) = try? store.root(of: request.projectID), let manifest = Workspace.manifest(at: root) {
            return Self.workspaceCheck(manifest, root: root)
        }
        let check = ProjectCheck(store: store, catalog: catalog, registry: registry, installRoot: installRoot)
        let candidate = try request.environment.flatMap { choice in
            try (try? store.locate(request.projectID).project.environment).map { try check.binding(choice, replacing: $0) }
        }
        let result = check.run(projectID: request.projectID, environment: candidate)
        var diagnostics = result.diagnostics
        if request.purpose == .distribution {
            diagnostics += DistributionCheck(store: store, catalog: catalog).run(projectID: request.projectID, bootstrap: request.bootstrap.map(Bootstrap.init))
        }
        return ProjectCheckResponse(
            passed: result.passed, diagnostics: diagnostics,
            descriptionDigests: result.digests.map { DescriptionDigests(build: $0.build.digest, packaging: $0.packaging.digest) },
            environment: result.project.map { ProjectEnvironmentBinding(toolchain: ProjectComponentBinding(id: $0.environment.toolchain.id, digest: $0.environment.toolchain.digest), sdk: ProjectComponentBinding(id: $0.environment.sdk.id, digest: $0.environment.sdk.digest)) },
        )
    }

    static func workspaceCheck(_ manifest: JSONDocument, root: URL) -> ProjectCheckResponse {
        let problem: String?
        do {
            problem = try ExternalBuildDeclaration.read(manifest, root: root) == nil ? "This " + undeclaredWorkspaceBody + "." : nil
        } catch {
            problem = (error as? ApelinError)?.message ?? "\(error)"
        }
        return ProjectCheckResponse(passed: problem == nil, diagnostics: problem.map { [ProjectDiagnostic(code: "external.build", severity: .error, message: $0, field: "/external")] } ?? [], buildSystem: .external)
    }

    // MARK: Builds

    func buildStart(_ request: BuildStartRequest, taskID: TaskID, resumed: Bool = false, emit: @escaping Emit) throws {
        if resumed {
            // The lost run may have registered its package before the host heard; this run writes its own.
            try? FileManager.default.removeItem(at: ArtifactStore(store: store).url(of: taskID.rawValue))
        }
        let configuration: ConfigurationName = request.configuration == .debug ? .debug : .release
        let target = request.bootstrap.map(Bootstrap.init)
        let store = store
        if let (_, root) = try? store.root(of: request.projectID), let manifest = Workspace.manifest(at: root) {
            guard let declaration = try ExternalBuildDeclaration.read(manifest, root: root) else {
                throw ApelinError(.badRequest, "this " + Self.undeclaredWorkspaceBody)
            }
            let inputs = ExternalBuild.Inputs(buildID: taskID.rawValue, projectID: request.projectID, projectRoot: root, declaration: declaration, configuration: configuration, bootstrap: target ?? .resolve(installRoot: installRoot, home: home), workDirectory: store.workDirectory(projectID: request.projectID, buildID: taskID.rawValue), installRoot: installRoot, home: home)
            run(taskID, emit: emit) { try ExternalBuild.run(inputs: inputs, store: store, reporter: $0, cancellation: $1) }
            return
        }
        var inputs = try BuildInputs.resolve(buildID: taskID.rawValue, projectID: request.projectID, configuration: configuration, store: store, catalog: catalog, registry: registry, installRoot: installRoot, home: home, bootstrap: target)
        inputs.approvedBuildDigest = request.approvedBuildDigest
        if resumed {
            try? FileManager.default.removeItem(at: inputs.workDirectory)
        }
        let resolved = inputs
        run(taskID, emit: emit) { try BuildService.build(inputs: resolved, store: store, reporter: $0, cancellation: $1).record }
    }

    private func run(_ taskID: TaskID, emit: @escaping Emit, build: @escaping @Sendable (TaskReporter, BuildCancellation) throws -> ArtifactRecord) {
        let cancellation = BuildCancellation()
        lock.withLock { running[taskID] = cancellation }
        let reporter = TaskReporter(taskID: taskID, emit: emit)
        let emitTerminal: @Sendable (TaskState, String) -> Void = { emit(taskID, TaskEvent.stateKind, .object(["state": .string($0.rawValue), "message": .string($1)])) }
        let thread = Thread { [self] in
            defer { lock.withLock { running[taskID] = nil } }
            do {
                let record = try build(reporter, cancellation)
                let artifact = record.wireArtifact
                emit(taskID, "artifact", try? JSONValue(encoding: artifact))
                emit(taskID, TaskEvent.stateKind, .object([
                    "state": .string(TaskState.succeeded.rawValue), "artifactID": .string(artifact.artifactID), "digest": .string(artifact.digest),
                    "buildID": .string(record.buildID), "packageID": .string(artifact.packageID), "version": .string(artifact.version), "bootstrap": .string(record.bootstrap),
                ]))
            } catch is BuildCancelled {
                emitTerminal(.cancelled, "the build was cancelled")
            } catch let failure as BuildFailure {
                for diagnostic in failure.diagnostics where !reporter.reported(diagnostic) {
                    emit(taskID, "diagnostic", try? JSONValue(encoding: diagnostic))
                }
                emitTerminal(.failed, failure.description)
            } catch {
                emitTerminal(.failed, String(describing: error))
            }
        }
        thread.name = "apelin-build \(taskID.rawValue)"
        thread.stackSize = 8 << 20
        thread.start()
    }
}

final class TaskReporter: BuildReporter, @unchecked Sendable {
    let taskID: TaskID
    let emit: BuildWorker.Emit
    private let lock = PthreadLock()
    private var seen: [ProjectDiagnostic] = []

    init(taskID: TaskID, emit: @escaping BuildWorker.Emit) {
        self.taskID = taskID
        self.emit = emit
    }

    @objc dynamic func stage(_ name: String, product: String?) {
        emit(taskID, "stage", .object(product.map { ["stage": .string(name), "product": .string($0)] } ?? ["stage": .string(name)]))
    }

    @objc dynamic func log(_ line: String) {
        emit(taskID, "log", .object(["line": .string(line)]))
    }

    func diagnostic(_ diagnostic: ProjectDiagnostic) {
        lock.withLock { seen.append(diagnostic) }
        emit(taskID, "diagnostic", try? JSONValue(encoding: diagnostic))
    }

    func reported(_ diagnostic: ProjectDiagnostic) -> Bool {
        lock.withLock { seen.contains(diagnostic) }
    }
}
