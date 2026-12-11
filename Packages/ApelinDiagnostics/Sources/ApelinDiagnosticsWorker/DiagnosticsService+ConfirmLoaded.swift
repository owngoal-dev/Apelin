import ApelinCore
import ApelinProtocol
import Foundation

extension DiagnosticsService {
    struct LoadCheck: Sendable {
        var confirmation: LoadConfirmationRequest
        var trigger: LoadTrigger?
    }

    static let maximumBuildIDBytes = 200
    static let maximumTargetIDBytes = 256

    func startConfirmLoaded(_ request: ApelinProtocol.ConfirmLoadedRequest, taskID: TaskID) async throws {
        let check = try await prepareConfirmLoaded(request)
        let emit = emit
        let loadChecks = loadChecks
        let stop = loadChecks.begin(taskID)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let response = runConfirmLoaded(check, stop: stop) { stage in
                var payload: [String: JSONValue] = ["stage": .string(stage.rawValue)]
                switch stage {
                case .listening:
                    payload["marker"] = .string(check.confirmation.marker)
                    payload["process"] = .string(check.confirmation.targetExecutable)
                    payload["windowSeconds"] = .number(check.confirmation.logWindow)
                case .trigger:
                    payload["trigger"] = .string(check.trigger?.rawValue ?? "")
                }
                emit(taskID, "stage", .object(payload))
            }
            loadChecks.end(taskID)
            let final: [String: JSONValue]
            if stop.isStopped {
                final = ["state": .string(TaskState.cancelled.rawValue)]
            } else {
                do {
                    final = try [
                        "state": .string(TaskState.succeeded.rawValue),
                        ApelinProtocol.ConfirmLoadedResponse.stateMember: JSONValue(encoding: response),
                    ]
                } catch {
                    final = ["state": .string(TaskState.failed.rawValue), "message": .string("the answer does not encode: \(error)")]
                }
            }
            emit(taskID, TaskEvent.stateKind, .object(final))
        }
    }

    func confirmLoaded(_ request: ApelinProtocol.ConfirmLoadedRequest) async throws -> ApelinProtocol.ConfirmLoadedResponse {
        let check = try await prepareConfirmLoaded(request)
        return await blocking { runConfirmLoaded(check, stop: nil, stage: nil) }
    }

    func prepareConfirmLoaded(_ request: ApelinProtocol.ConfirmLoadedRequest) async throws -> LoadCheck {
        let buildID = request.buildID
        guard !buildID.isEmpty, buildID.utf8.count <= Self.maximumBuildIDBytes, !buildID.contains("\0") else {
            throw ApelinError(.badRequest, "buildID must be 1–\(Self.maximumBuildIDBytes) bytes")
        }
        if request.imageCheck != nil {
            throw ApelinError(.badRequest, "imageCheck is disabled on every iOS version: reading another process's image list panicked the kernel on a test device.")
        }
        let window = request.logWindowSeconds ?? ApelinProtocol.ConfirmLoadedRequest.defaultLogWindowSeconds(trigger: request.trigger)
        let range = ApelinProtocol.ConfirmLoadedRequest.logWindowRange
        guard window.isFinite, range.contains(window) else {
            throw ApelinError(.badRequest, String(format: "logWindowSeconds must be %g–%g", range.lowerBound, range.upperBound))
        }
        let target = try await resolveTarget(request.targetID)
        var plan = LoadPlan(marker: BuildLoadCheck.marker(buildID: buildID), subsystem: nil, dylibPath: "", filterPlist: nil)
        if let projectID = request.projectID {
            let manifest = try ProjectFolders.manifest(projectID: projectID, home: home)
            if manifest["package"] == nil, let check = ProjectFolders.loadCheck(buildID: buildID, home: home) {
                plan = LoadPlan.from(loadCheck: check)
            } else {
                plan = try LoadPlan.from(manifest: manifest, buildID: buildID, installRoot: installRoot)
            }
        }
        return LoadCheck(
            confirmation: LoadConfirmationRequest(
                marker: plan.marker,
                markerSubsystem: plan.subsystem,
                targetExecutable: target.executable,
                targetBundleIdentifier: target.bundleIdentifier,
                dylibPath: plan.dylibPath,
                filterPlist: plan.filterPlist,
                coreFoundationVersion: kCFCoreFoundationVersionNumber,
                logWindow: window,
            ),
            trigger: request.trigger,
        )
    }

    func runConfirmLoaded(_ check: LoadCheck, stop: LoadCheckStop?, stage: (@Sendable (ConfirmLoaded.Stage) -> Void)?) -> ApelinProtocol.ConfirmLoadedResponse {
        var trigger: (@Sendable () throws -> Void)?
        if check.trigger == .respring {
            let host = host
            let diagnostics = diagnostics
            trigger = { try DiagnosticsService.respring(host: host, diagnostics: diagnostics) }
        }
        let result = ConfirmLoaded(logs: diagnostics, processes: diagnostics, lookInterval: processLookInterval)
            .run(check.confirmation, trigger: trigger, stage: stage, stop: stop)
        var evidence = [
            LoadEvidence(kind: "log", passed: result.marker.status == .confirmed, detail: "\(result.marker.status.rawValue): \(result.marker.detail)"),
            LoadEvidence(kind: "image", passed: false, detail: "\(result.image.status.rawValue): \(result.image.detail)"),
            LoadEvidence(kind: "filter", passed: result.filter.status == .confirmed, detail: "\(result.filter.status.rawValue): \(result.filter.detail)"),
        ]
        var process: LoadTargetProcess?
        if let seen = result.process {
            evidence.append(LoadEvidence(kind: "process", passed: seen.status == .confirmed, detail: "\(seen.status.rawValue): \(seen.detail)"))
            if seen.status != .unavailable {
                process = LoadTargetProcess(runningAtStart: seen.runningAtStart, startedDuring: seen.startedDuring, watchedSeconds: seen.watchedSeconds)
            }
        }
        if let failure = result.triggerFailure {
            evidence.append(LoadEvidence(kind: "trigger", passed: false, detail: failure))
        }
        return ApelinProtocol.ConfirmLoadedResponse(loaded: result.isLoaded, evidence: evidence, process: process)
    }

    static func respring(host: ApelinService, diagnostics: Diagnostics) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = OutcomeBox()
        Task {
            do { try await host.respring() } catch { outcome.error = error }
            semaphore.signal()
        }
        semaphore.wait()
        guard let error = outcome.error else { return }
        if let error = error as? ApelinError, error.code != .unimplemented, error.code != .unavailable {
            throw error
        }
        _ = try diagnostics.respring()
    }

    func resolveTarget(_ targetID: String) async throws -> (executable: String, bundleIdentifier: String?) {
        guard !targetID.isEmpty, targetID.utf8.count <= Self.maximumTargetIDBytes, !targetID.contains("/"), !targetID.contains("\0") else {
            throw ApelinError(.badRequest, "targetID must be an executable name or a bundle ID of 1–\(Self.maximumTargetIDBytes) bytes, with no slash or NUL.")
        }
        if targetID == "SpringBoard" || targetID == "com.apple.springboard" {
            return ("SpringBoard", "com.apple.springboard")
        }
        guard targetID.contains(".") else { return (targetID, nil) }
        let apps = await (try? blocking { try diagnostics.runningApps() }) ?? []
        if let app = apps.first(where: { $0.bundleIdentifier == targetID }) {
            let executable = app.executable.isEmpty ? app.name : (app.executable as NSString).lastPathComponent
            return (executable, targetID)
        }
        guard let executable = try? await blocking({ try diagnostics.installedAppExecutable(bundleIdentifier: targetID) }) else {
            throw ApelinError(.notFound, "No app with the bundle ID \(targetID) is running or installed. For a process that is not an app, give its executable name.")
        }
        return (executable, targetID)
    }
}

private final class OutcomeBox: @unchecked Sendable {
    @objc dynamic var error: Error?
}

final class LoadCheckRegistry: @unchecked Sendable {
    private let lock = PthreadLock()
    private var running: [TaskID: LoadCheckStop] = [:]

    func begin(_ taskID: TaskID) -> LoadCheckStop {
        let stop = LoadCheckStop()
        lock.withLock { running[taskID] = stop }
        return stop
    }

    func end(_ taskID: TaskID) {
        lock.withLock { _ = running.removeValue(forKey: taskID) }
    }

    func cancel(_ taskID: TaskID) {
        lock.withLock { running[taskID] }?.stop()
    }
}
