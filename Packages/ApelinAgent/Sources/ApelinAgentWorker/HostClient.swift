import ApelinCore
import ApelinProtocol
import Darwin
import Foundation
import KWWKAI

/// Talks to `apelind-session` over `ApelinService` (worker channel in production, `FakeHost` in tests).
struct HostClient: Sendable {
    let service: ApelinService
    let sessionID: String
    let project: ProjectIdentity
    let projectURL, projectsURL: URL
    let modelChoice: SessionModelChoice

    static let maximumScreenshotBytes = 4 * 1024 * 1024, logExcerptBytes = 8 * 1024, maximumDiffBytes = 64 * 1024
    static let maximumInstallations = 50, maximumConversationBytes = 32 * 1024, conversationPollMilliseconds = 5000
    /// Prompt cache TTL is ~5 min; longer waits force full cache rewrites.
    static let maximumConversationWaitSeconds = 180, maximumConfirmWaitSeconds = 180, maximumLogListenSeconds = 10, maximumListedProjects = 200

    init(service: ApelinService, sessionID: String, project: ProjectIdentity, projectURL: URL, projectsURL: URL? = nil, modelChoice: SessionModelChoice = SessionModelChoice()) {
        self.service = service; self.sessionID = sessionID; self.project = project
        self.projectURL = projectURL; self.projectsURL = projectsURL ?? projectURL.deletingLastPathComponent(); self.modelChoice = modelChoice
    }

    var dataFolder: URL {
        projectsURL.deletingLastPathComponent()
    }

    // MARK: shell_run

    func runCode(_ invocation: RunCodeInvocation, workingDirectory: String, timeoutSeconds: Int, asRoot: Bool = false, approval: ApprovalEvidence) async throws -> RunCodeResponse {
        let response: AgentRunCodeResponse
        do {
            response = try await service.agentRunCode(AgentRunCodeRequest(
                sessionID: sessionID, spec: Self.spec(invocation), workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds, approval: Self.approval(approval), asRoot: asRoot ? true : nil,
            ))
        } catch let error as ApelinError where error.code == .denied && error.reason == .notAPreset {
            throw HostRefusedPresetError(message: error.message)
        }
        let stderr = response.timedOut ? response.stderr + "\n[killed after \(timeoutSeconds) s]" : response.stderr
        return RunCodeResponse(exitCode: response.exitCode, stdout: response.stdout, stderr: stderr, truncated: response.truncated, durationMilliseconds: response.durationMilliseconds, timedOut: response.timedOut)
    }

    static func spec(_ invocation: RunCodeInvocation) -> RunCodeSpec {
        switch invocation {
        case let .argv(argv): .argv(argv)
        case let .shell(text): .script(interpreter: "sh", source: text)
        case let .script(interpreter, source): .script(interpreter: interpreter, source: source)
        }
    }

    static func approval(_ evidence: ApprovalEvidence) -> RunCodeApproval {
        switch evidence {
        case let .preset(name): .preset(name)
        case let .user(requestID, _): requestID == ApprovalEvidence.sessionRequestID ? .session : .user(approvalID: requestID)
        case .relaxed, .notRequired, .templateMatch, .digestApproved: .relaxed
        }
    }

    // MARK: Build, distribution, install, remove, respring

    static let unreadProjectCodes: Set = ["project.unreadable", "project.json", schemaErrorCode]
    static let schemaErrorCode = "project.invalid"
    static let schemaPointer = "apelin-project.json does not match its schema; each error's field is the member to fix. Read the apelin-project-description skill and its file apelin-project.schema.json (apelin_skill_read) before editing it."

    func build(configuration: BuildConfiguration, bootstrap: String? = nil) async throws -> BuildResponse {
        let target = try Self.bootstrap(bootstrap)
        let check = await configuration == .release && target != nil
            ? (try? service.projectCheck(projectID: project.id, purpose: .distribution, bootstrap: target))
            : nil
        var diagnostics = (check?.diagnostics ?? []).filter { $0.code.hasPrefix("distribution.") && $0.severity != .error }
        let handle: TaskHandle
        do { handle = try await service.buildStart(projectID: project.id, configuration: configuration, bootstrap: target) }
        catch let refusal as ApelinError { throw await unreadProjectRefusal() ?? refusal }
        var buildID = handle.taskID.rawValue, artifacts: [ToolBuildArtifact] = [], log = BoundedTail(limit: Self.logExcerptBytes)
        let end = try await read(handle) { event in
            switch event.kind {
            case "diagnostic":
                if let d = try? event.payload?.decode(ProjectDiagnostic.self) {
                    diagnostics.append(d)
                }
            case "artifact":
                if let a = try? event.payload?.decode(BuildArtifact.self) {
                    let name = a.path.map { ($0 as NSString).lastPathComponent } ?? "\(a.packageID)_\(a.version)\(a.bootstrap.map { "_\($0)" } ?? "").deb"
                    artifacts.append(ToolBuildArtifact(id: a.artifactID, kind: .package, name: name, digest: a.digest))
                    if let named = a.buildID, !named.isEmpty {
                        buildID = named
                    }
                }
            case "log":
                if let line = event.payload?["line"]?.stringValue {
                    log.append(line)
                }
            default: break
            }
            if event.kind != "artifact", buildID == handle.taskID.rawValue, let named = event.payload?["buildID"]?.stringValue, !named.isEmpty {
                buildID = named
            }
        }
        if let message = end.message {
            log.append(message)
        }
        return BuildResponse(buildID: buildID, succeeded: end.state == .succeeded, diagnostics: Self.diagnostics(diagnostics), artifacts: artifacts, logExcerpt: log.text)
    }

    private func unreadProjectRefusal() async -> ApelinError? {
        guard let check = try? await service.projectCheck(projectID: project.id) else { return nil }
        let unread = check.diagnostics.filter { Self.unreadProjectCodes.contains($0.code) }
        guard !unread.isEmpty else { return nil }
        var message = "apelin-project.json does not read, so the build did not start: " + unread.map(Self.fieldAndMessage).joined(separator: "; ")
        if unread.contains(where: { $0.code == Self.schemaErrorCode }) {
            message += ". " + Self.schemaPointer
        }
        return ApelinError(.badRequest, message)
    }

    func checkDistribution(bootstrap: String? = nil) async throws -> DistributionCheckResponse {
        let check = try await service.projectCheck(projectID: project.id, purpose: .distribution, bootstrap: Self.bootstrap(bootstrap))
        let issues = check.diagnostics.filter { $0.severity == .error || ($0.code.hasPrefix("distribution.") && $0.severity != .error) }
        let note = check.buildSystem == .external ? "This workspace's package is checked when its build script writes it: a release build lists what it finds among its diagnostics." : nil
        return DistributionCheckResponse(ready: issues.isEmpty, issues: Self.diagnostics(issues), note: note)
    }

    static func bootstrap(_ raw: String?) throws -> BuildBootstrap? {
        let bootstrap = raw.flatMap(BuildBootstrap.init(rawValue:))
        guard raw == nil || bootstrap != nil else { throw ApelinError(.badRequest, "unknown build bootstrap") }
        return bootstrap
    }

    static func diagnostics(_ found: [ProjectDiagnostic]) -> [BuildDiagnostic] {
        var result = found.map { BuildDiagnostic(severity: $0.severity, file: $0.file, line: $0.line, column: $0.column, field: $0.field, message: $0.message) }
        if found.contains(where: { $0.code == schemaErrorCode }) {
            result.append(BuildDiagnostic(severity: .note, file: "apelin-project.json", message: schemaPointer))
        }
        return result
    }

    static func fieldAndMessage(_ diagnostic: ProjectDiagnostic) -> String {
        diagnostic.field.map { "\($0): \(diagnostic.message)" } ?? diagnostic.message
    }

    func install(artifactID: String, artifactDigest: String) async throws -> InstallResponse {
        let handle = try await service.installPackage(artifactID: artifactID, digest: artifactDigest)
        var result: InstallResult?, conflicts: [InstallConflict] = []
        let end = try await read(handle) { event in
            if event.kind == "result", let decoded = try? event.payload?.decode(InstallResult.self) {
                result = decoded
            }
            if event.kind == "conflict", let conflict = try? event.payload?.decode(InstallConflict.self) {
                conflicts.append(conflict)
            }
        }
        return InstallResponse(
            transactionID: result?.transactionID ?? handle.taskID.rawValue, installationID: result?.installationID,
            packageID: result?.packageID ?? "", version: result?.version ?? "",
            succeeded: end.state == .succeeded, message: end.message ?? "", conflicts: conflicts.isEmpty ? nil : conflicts,
        )
    }

    func removePackage(installationID: String) async throws -> RemovePackageResponse {
        let handle = try await service.removePackage(installationID: installationID)
        let end = try await read(handle) { _ in }
        return RemovePackageResponse(transactionID: handle.taskID.rawValue, succeeded: end.state == .succeeded, message: end.message ?? "")
    }

    func installations(packageID: String? = nil, projectID: String? = nil) async throws -> InstallationListToolResponse {
        let listed = try await service.installationList(packageID: packageID, projectID: projectID).installations
        let folders = Dictionary(((try? projects().projects) ?? []).map { ($0.projectID, $0.folder) }, uniquingKeysWith: { first, _ in first })
        return InstallationListToolResponse(
            installations: listed.prefix(Self.maximumInstallations).map { row in
                ListedInstallation(
                    installationID: row.installationID, packageID: row.packageID, version: row.version,
                    projectID: row.projectID, project: row.projectID.flatMap { folders[$0] }, buildID: row.buildID,
                    installedAt: row.installedAt, removable: row.removable, reason: row.reason,
                )
            },
            truncated: listed.count > Self.maximumInstallations,
        )
    }

    func respring() async throws -> RespringResponse {
        try await service.respring()
        return RespringResponse(succeeded: true, reconnectHint: "SpringBoard restarts; this session keeps running in the session host")
    }

    // MARK: Projects & templates

    func projectTemplates() async throws -> ProjectTemplateListResponse {
        let extensions = try await service.extensionList().extensions.filter(\.problems.isEmpty)
        return ProjectTemplateListResponse(templates: extensions.flatMap { found in
            found.templates.map { t in
                ProjectTemplate(
                    id: t.id, name: t.displayName, kind: found.kind.rawValue, summary: t.summary,
                    parameters: t.parameters.map { ProjectTemplate.Parameter(name: $0.name, kind: $0.kind, summary: $0.summary, defaultValue: $0.defaultValue.flatMap(Self.templateValue)) },
                )
            }
        })
    }

    func createProject(templateID: String, name: String, values: [String: TemplateValue] = [:]) async throws -> ProjectCreateToolResponse {
        let wireValues: [String: ApelinCore.JSONValue] = values.mapValues {
            switch $0 {
            case let .string(s): .string(s)
            case let .boolean(b): .bool(b)
            case let .integer(n): .number(Double(n))
            case let .list(items): .array(items.map(ApelinCore.JSONValue.string))
            }
        }
        let created = try await service.projectCreate(ProjectCreateRequest(templateID: templateID, name: name, values: wireValues))
        return ProjectCreateToolResponse(projectID: created.projectID, name: created.name, identifierHint: createdRoot(created.name).flatMap(PlaceholderIdentifiers.createHint))
    }

    private func createdRoot(_ name: String) -> ScopedRoot? {
        guard let projects = try? ScopedRoot(projectsURL), let path = try? projects.resolveExisting(name), projects.relative(path) == name else { return nil }
        return try? ScopedRoot(URL(fileURLWithPath: path, isDirectory: true))
    }

    func renameProject(projectID: String, folder: String, displayName: String, automatic: Bool) async throws -> ProjectRenameToolResponse {
        let r = try await service.projectRename(ProjectRenameRequest(projectID: projectID, displayName: displayName, onlyIfAutomatic: automatic))
        return ProjectRenameToolResponse(projectID: r.projectID, folder: folder, displayName: r.displayName, changed: r.changed)
    }

    func deleteProject(projectID: String, folder: String) async throws -> ProjectDeleteToolResponse {
        let d = try await service.projectDelete(ProjectDeleteRequest(projectID: projectID, projectName: folder))
        return ProjectDeleteToolResponse(projectID: d.projectID, folder: d.projectName)
    }

    static func templateValue(_ value: ApelinCore.JSONValue) -> TemplateValue? {
        switch value {
        case let .string(s): .string(s)
        case let .bool(b): .boolean(b)
        case let .number(n) where n.rounded() == n && abs(n) < 1e15: .integer(Int(n))
        case let .array(items) where items.allSatisfy { $0.stringValue != nil }: .list(items.compactMap(\.stringValue))
        default: nil
        }
    }

    func resolveProject(_ reference: String) throws -> ProjectIdentity {
        let reference = reference.trimmingCharacters(in: .whitespaces)
        guard !reference.isEmpty, !reference.contains("\0") else { throw ToolFailure(message: "name the project by its projectID or folder name") }
        let root = projectsURL.resolvingSymlinksInPath()
        if let named = Self.project(named: reference, in: root) {
            return named.identity
        }
        for name in Self.folders(in: root) {
            if let found = Self.project(named: name, in: root), found.identity.id == reference {
                return found.identity
            }
        }
        throw ToolFailure(message: "no project is named or has the id \(reference); apelin_project_list names them, or ask the user")
    }

    func projects() throws -> ProjectListToolResponse {
        let root = projectsURL.resolvingSymlinksInPath()
        var listed: [ListedProject] = []
        for name in Self.folders(in: root) {
            guard let found = Self.project(named: name, in: root) else { continue }
            guard listed.count < Self.maximumListedProjects else { return ProjectListToolResponse(projects: listed, truncated: true) }
            let manifest = found.manifest, external = manifest["kind"]?.stringValue == "workspace" || manifest["buildSystem"]?.stringValue == "external"
            listed.append(ListedProject(
                folder: name, projectID: found.identity.id,
                displayName: manifest["displayName"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? name,
                buildSystem: external ? "external" : "apelin", isThisProject: found.identity.id == project.id,
            ))
        }
        return ProjectListToolResponse(projects: listed, truncated: false)
    }

    private static func folders(in root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    private static func project(named name: String, in root: URL) -> (identity: ProjectIdentity, manifest: ApelinCore.JSONValue)? {
        guard let folder = try? ProjectName(name) else { return nil }
        let url = root.appendingPathComponent(name, isDirectory: true)
        guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
              let json = boundedJSON(url.appendingPathComponent("apelin-project.json")),
              let id = json["projectID"]?.stringValue, !id.isEmpty else { return nil }
        return (ProjectIdentity(id: id, name: folder), json)
    }

    // MARK: Confirm loaded, logs, crashes, screen, SDK

    func confirmLoaded(buildID: String, target: String, respring: Bool = false, waitSeconds: Int? = nil) async throws -> ConfirmLoadedResponse {
        let handle = try await service.confirmLoadedStart(ConfirmLoadedRequest(buildID: buildID, targetID: target, projectID: project.id, trigger: respring ? .respring : nil, logWindowSeconds: waitSeconds.map(Double.init)))
        var final: TaskEvent?
        _ = try await read(handle) {
            if $0.kind == TaskEvent.stateKind {
                final = $0
            }
        }
        guard let final else { throw ApelinError(.internal, "the load check ended without a state") }
        let response = try ApelinProtocol.ConfirmLoadedResponse.from(finalState: final)
        let marker = response.evidence.first { $0.kind == "log" }, filter = response.evidence.first { $0.kind == "filter" }
        return ConfirmLoadedResponse(
            loaded: response.loaded, markerLogged: marker?.passed ?? false,
            filterMatches: filter.flatMap { $0.passed ? true : ($0.detail.hasPrefix("absent") ? false : nil) },
            targetProcess: Self.targetProcess(target, loaded: response.loaded, process: response.process),
            logEvidence: marker.map { [$0.detail] } ?? [],
            notes: response.evidence.filter { $0.kind != "image" }.map { "\($0.kind): \($0.detail)" }.joined(separator: "\n"),
        )
    }

    static func targetProcess(_ target: String, loaded: Bool, process: LoadTargetProcess?) -> String? {
        guard let process else { return nil }
        func pids(_ pids: [Int32]) -> String {
            (pids.count == 1 ? "pid " : "pids ") + pids.map(String.init).joined(separator: ", ")
        }
        let seconds = Int(process.watchedSeconds.rounded())
        switch (process.runningAtStart.isEmpty, process.startedDuring.isEmpty) {
        case (true, true):
            return "\(target) never ran while the call listened (\(seconds) s): it was not running when the call began and was not seen starting, so nothing could load into it. If it starts on demand, call again with wait_seconds and have it started (ask the user when only they can) while the call listens."
        case (false, true):
            return loaded
                ? "\(target) was already running when the call began (\(pids(process.runningAtStart))) and logged the marker."
                : "\(target) was already running when the call began (\(pids(process.runningAtStart))) and did not start again while it listened: a tweak logs its marker once, when the process starts, so restart it while the call listens (respring: true for SpringBoard)."
        case (_, false):
            let started = "\(target) started while the call listened (\(pids(process.startedDuring)))"
            return loaded ? "\(started) and logged the marker." : "\(started) and logged no marker: the tweak did not load into it, or no longer logs its marker."
        }
    }

    func registeredSDK(sdkID: String?) async throws -> RegisteredSDK {
        let list = try await service.sdkList(), wanted = sdkID ?? Self.binding(projectURL: projectURL)?.sdkID
        let record = wanted.flatMap { id in list.sdks.first { $0.id == id || $0.canonicalName == id } } ?? list.sdks.first
        guard let record else { throw ApelinError(.notFound, "no SDK is registered; add one in Apelin's SDK manager") }
        if let asked = sdkID, record.id != asked, record.canonicalName != asked {
            throw ApelinError(.notFound, "no registered SDK matches \(asked)")
        }
        return RegisteredSDK(sdkID: record.id, rootPath: record.path, platform: "iphoneos", version: record.version)
    }

    func readLogs(process: String?, subsystem: String?, listenSeconds: Int, limit: Int) async throws -> ReadLogsResponse {
        let limit = min(5000, max(1, limit))
        let filter = LogFilter(subsystem: subsystem, process: process, limit: limit, windowSeconds: Double(min(Self.maximumLogListenSeconds, max(1, listenSeconds))))
        let first = try await service.logStream(LogStreamRequest(filter: filter, waitMilliseconds: 0))
        var entries: [ToolLogEntry] = [], truncated = false
        func take(_ event: TaskEvent) {
            if event.kind == "log" {
                guard entries.count < limit else { truncated = true; return }
                if let entry = Self.logEntry(event) {
                    entries.append(entry)
                }
            } else if event.kind == "truncated" {
                truncated = true
            }
        }
        first.events.forEach(take)
        if !first.finished {
            for try await event in service.events(of: TaskHandle(taskID: first.taskID, kind: .logStream), afterSeq: first.lastSeq) {
                take(event)
            }
        }
        return ReadLogsResponse(entries: entries, truncated: truncated)
    }

    static func logEntry(_ event: TaskEvent) -> ToolLogEntry? {
        guard let payload = event.payload, let message = payload["message"]?.stringValue else { return nil }
        let date = payload["time"]?.stringValue.flatMap { ISO8601DateFormatter().date(from: $0) } ?? event.time
        let subsystem = payload["subsystem"]?.stringValue
        return ToolLogEntry(date: date, process: payload["process"]?.stringValue ?? "", subsystem: subsystem?.isEmpty == true ? nil : subsystem, level: payload["level"]?.stringValue ?? "default", message: message)
    }

    func listCrashes(process: String?, limit: Int) async throws -> ListCrashesResponse {
        let list = try await service.crashList(process: process)
        return ListCrashesResponse(reports: list.reports.prefix(max(1, limit)).map { CrashReportSummary(id: $0.id, process: $0.process, date: $0.date, exceptionType: $0.exceptionType) })
    }

    func readCrash(reportID: String, maxBytes: Int) async throws -> ReadCrashResponse {
        let (response, descriptor) = try await service.crashOpen(id: reportID)
        let data = try Self.readDescriptor(descriptor, upTo: min(max(1, maxBytes), 4 * 1024 * 1024), missing: "the host returned no file for the crash report")
        return ReadCrashResponse(reportID: reportID, text: String(decoding: data, as: UTF8.self), truncated: Int64(data.count) < response.size)
    }

    func symbolicateCrash(reportID: String) async throws -> SymbolicateCrashResponse {
        let r = try await service.crashSymbolicate(id: reportID, projectID: project.id)
        return SymbolicateCrashResponse(reportID: r.id, matchedImageUUID: r.matchedImageUUIDs.first, crashedThread: r.crashedThread, suspects: r.suspects)
    }

    func captureScreen(targetID: String?) async throws -> CaptureScreenResponse {
        let (response, descriptor) = try await service.captureScreen(targetID: targetID)
        let data = try Self.readDescriptor(descriptor, upTo: Self.maximumScreenshotBytes, missing: "the host returned no file for the screenshot")
        return CaptureScreenResponse(attachmentID: UUID().uuidString.lowercased(), mimeType: data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg", width: response.width, height: response.height, imageData: data)
    }

    private static func readDescriptor(_ descriptor: OwnedDescriptor?, upTo limit: Int, missing: String) throws -> Data {
        guard let descriptor else { throw ApelinError(.internal, missing) }
        defer { descriptor.close() }
        return try read(descriptor.rawValue, upTo: limit)
    }

    func readUITree(targetID: String?) async throws -> ReadUITreeResponse {
        try await ReadUITreeResponse(root: Self.tree(service.readUITree(targetID: targetID).tree))
    }

    static func tree(_ json: ApelinCore.JSONValue) -> UIElementNode {
        var children: [UIElementNode] = []
        if case let .array(elements)? = json["elements"] {
            for (index, element) in elements.enumerated() {
                let id = element["identifier"]?.stringValue ?? "", label = element["label"]?.stringValue ?? "", frame = element["frame"]
                children.append(UIElementNode(
                    id: !id.isEmpty ? id : (!label.isEmpty ? "text:\(label)" : "index:\(index)"),
                    role: element["role"]?.stringValue ?? "", label: label.isEmpty ? nil : label,
                    value: element["value"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                    frame: ["x", "y", "width", "height"].map { frame?[$0]?.doubleValue ?? 0 },
                ))
            }
        }
        let pid = json["pid"]?.doubleValue.map(Int.init) ?? 0
        return UIElementNode(id: "screen", role: "application", label: pid > 0 ? "pid \(pid)" : nil, children: children)
    }

    func uiAction(targetID: String?, action: UIAction) async throws -> UIActionResponse {
        let response = try await service.uiAction(Self.action(action), targetID: targetID)
        let first = action == .pressButton(DevicePasscode.unlockButton) ? Self.afterUnlock(response) : Self.afterWake(response)
        let message = [first, Self.readBackMessage(response)].filter { !$0.isEmpty }.joined(separator: " ")
        return UIActionResponse(performed: true, message: message, typedTextMatches: response.typedTextMatches, fieldValues: response.fieldValues)
    }

    static func afterWake(_ response: ApelinProtocol.UIActionResponse) -> String {
        if response.screenOff == true {
            return "The screen is still off. Press wake once more; if it stays off, ask the user to wake the device."
        }
        if response.locked == true {
            return "The screen is on, but the device is still locked: a device with a passcode stays on its lock screen after a wake. Press unlock to get past it with the passcode the user saved in Apelin's Settings; if that is refused, ask the user to unlock the device, and never ask for or type the passcode."
        }
        return response.locked == false ? "The screen is on and the device is unlocked." : ""
    }

    static func afterUnlock(_ response: ApelinProtocol.UIActionResponse) -> String {
        if response.screenOff == true {
            return "The screen is still off. Press unlock once more; if it stays off, ask the user to wake the device."
        }
        if response.locked == true {
            return "The device's keybag is unlocked, but its lock screen is still up. Ask the user to swipe up or unlock the device, and never ask for or type the passcode."
        }
        return switch response.unlockedBy {
        case .nothing?: "The device was already unlocked with its screen on; nothing was pressed."
        case .wake?: "The device was already unlocked; its screen was off, so it was woken."
        case .lockScreen?: "No passcode was needed: the device was woken, taken past its lock screen and to the Home Screen."
        case .passcode?: "The device was unlocked with the passcode saved in Apelin's Settings, taken past its lock screen and to the Home Screen."
        case nil: "The device is unlocked and its screen is on."
        }
    }

    static func readBackMessage(_ response: ApelinProtocol.UIActionResponse) -> String {
        guard response.typedTextMatches == false else { return "" }
        if response.fieldValues?.isEmpty ?? true {
            return "No field changed: the text did not go in. Tap the field to focus it, then type again."
        }
        return "The fields that changed do not hold the typed text; fieldValues is what they hold now. Correct it before going on."
    }

    static func action(_ action: UIAction) throws -> ApelinProtocol.UIAction {
        switch action {
        case let .tap(x, y): .tap(x: x, y: y)
        case let .tapElement(id) where id.hasPrefix("text:"): .tapElement(text: String(id.dropFirst(5)), identifier: nil)
        case let .tapElement(id) where id.hasPrefix("index:"): throw ApelinError(.badRequest, "that element has no identifier or text to tap it by; tap its frame instead")
        case let .tapElement(id): .tapElement(text: nil, identifier: id)
        case let .typeText(text): .type(text: text)
        case let .swipe(fx, fy, tx, ty, ms): .swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, durationMilliseconds: ms)
        case let .pressButton(button): .press(button: button)
        }
    }

    // MARK: Agent tool extensions

    func openToolExtension(id: String) async throws -> String {
        try await service.toolHostOpen(id: id).sessionID
    }

    func callToolExtension(sessionID: String, tool: String, arguments: KWWKAI.JSONValue, timeoutSeconds: Double?) async throws -> ToolExtensionCallResponse {
        let encoded: ApelinCore.JSONValue
        do { encoded = try JSONCoding.decode(ApelinCore.JSONValue.self, from: JSONEncoder().encode(arguments)) }
        catch { throw ApelinError(.badRequest, "the arguments are not JSON the extension takes") }
        let (response, files) = try await service.toolHostCall(ToolHostCallRequest(sessionID: sessionID, tool: tool, arguments: encoded, timeoutSeconds: timeoutSeconds), files: [])
        let failure = response.error.map { ToolExtensionFailure(code: $0["code"]?.stringValue ?? "unknown", message: $0["message"]?.stringValue ?? "the extension gave no message") }
        return ToolExtensionCallResponse(text: response.text, files: files.map { ToolExtensionFile(name: $0.attachment.name, mimeType: $0.attachment.mimeType, descriptor: $0.descriptor) }, failure: failure)
    }

    func closeToolExtension(sessionID: String) async throws {
        try await service.toolHostClose(sessionID: sessionID)
    }

    // MARK: Task streaming & file helpers

    struct TaskEnd { var state: TaskState; var message: String? }

    /// Reads a task to its end, cancelling build and load-check tasks on stop so their streams do not keep apelind up.
    func read(_ handle: TaskHandle, _ body: (TaskEvent) throws -> Void) async throws -> TaskEnd {
        let service = service
        let end = try await withTaskCancellationHandler {
            var end = TaskEnd(state: .running, message: nil)
            for try await event in service.events(of: handle) {
                if event.kind == TaskEvent.stateKind, let name = event.payload?["state"]?.stringValue, let state = TaskState(rawValue: name) {
                    end = TaskEnd(state: state, message: event.payload?["message"]?.stringValue)
                }
                try body(event)
            }
            return end
        } onCancel: {
            switch handle.kind {
            case .build: Task.detached { try? await service.buildCancel(taskID: handle.taskID) }
            case .confirmLoaded: Task.detached { try? await service.confirmLoadedCancel(taskID: handle.taskID) }
            default: break
            }
        }
        try Task.checkCancellation()
        return end
    }

    func readTaskResult(_ handle: TaskHandle) async throws -> (end: TaskEnd, result: ApelinCore.JSONValue?, reason: String?) {
        var result: ApelinCore.JSONValue?, reason: String?
        let end = try await read(handle) { event in
            if event.kind == "result" {
                result = event.payload
            } else if event.kind == TaskEvent.stateKind {
                result = event.payload?["result"] ?? result; reason = event.payload?["reason"]?.stringValue
            }
        }
        return (end, result, reason)
    }

    /// Reads a regular file (never following symlinks) up to `limit` bytes.
    static func readRegularFile(_ url: URL, limit: Int = 1 << 20) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size <= off_t(limit) else { return nil }
        return try? read(fd, upTo: limit)
    }

    static func boundedJSON(_ url: URL, limit: Int = 1 << 20) -> ApelinCore.JSONValue? {
        readRegularFile(url, limit: limit).flatMap { try? JSONCoding.decode(ApelinCore.JSONValue.self, from: $0) }
    }

    static func artifactRecord(_ id: String, in dataFolder: URL) -> ApelinCore.JSONValue? {
        guard !id.isEmpty, id.count <= 128, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return boundedJSON(dataFolder.appendingPathComponent("Builds/artifacts/\(id).json"))
    }

    static func read(_ descriptor: Int32, upTo limit: Int) throws -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < limit {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, min($0.count, limit - data.count)) }
            if count < 0, errno == EINTR {
                continue
            }
            if count < 0 {
                throw ApelinError(.internal, "read: \(String(cString: strerror(errno)))")
            }
            if count == 0 {
                break
            }
            data.append(contentsOf: buffer[0 ..< count])
        }
        return data
    }
}

struct BoundedTail {
    let limit: Int
    private(set) var lines: [String] = []
    private var bytes = 0
    init(limit: Int) {
        self.limit = limit
    }

    var text: String {
        lines.joined(separator: "\n")
    }

    mutating func append(_ line: String) {
        lines.append(line); bytes += line.utf8.count + 1
        while bytes > limit, lines.count > 1 {
            bytes -= lines.removeFirst().utf8.count + 1
        }
    }
}

actor SessionModelChoice {
    struct Choice: Sendable, Equatable {
        var provider: AgentProvider?; var model: String?; var reasoningEffort: AgentReasoningEffort?
        var serviceTier: AgentServiceTier?; var modelLimits: AgentModelLimits?
    }

    private(set) var current = Choice()

    init(provider: AgentProvider? = nil, model: String? = nil, reasoningEffort: AgentReasoningEffort? = nil, serviceTier: AgentServiceTier? = nil, modelLimits: AgentModelLimits? = nil) {
        current = Choice(provider: provider, model: model, reasoningEffort: reasoningEffort, serviceTier: serviceTier, modelLimits: modelLimits)
    }

    func set(provider: AgentProvider?, model: String?, reasoningEffort: AgentReasoningEffort?, serviceTier: AgentServiceTier?, modelLimits: AgentModelLimits? = nil) {
        current = Choice(provider: provider, model: model, reasoningEffort: reasoningEffort, serviceTier: serviceTier, modelLimits: modelLimits)
    }
}
