import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// Stages, verifies, and submits package installs/removals to `irisind`, persisting state before every transition for crash resume.
actor InstallBridge {
    struct Paths: Sendable { var installRoot: String; var dataFolder: String; var staging: URL }

    static let maximumPackageBytes: Int64 = 4 << 30
    static let serviceGrace: TimeInterval = 10
    static let handshakeLimit: TimeInterval = 20
    static let reconcileLimit: TimeInterval = 15

    private let paths: Paths
    private let service: InstallService
    private let registry: TaskRegistry
    private let artifacts: ArtifactRegistry
    private let installations: InstallationStore
    private let packages: InstalledPackageSource
    private let fileLists: PackageFileLists
    private let approvals: ApprovalLedger
    private let pollInterval: TimeInterval
    private let grace: TimeInterval
    private let handshakeWait: TimeInterval
    private let reconcileWait: TimeInterval
    private let diagnosis: InstallServiceDiagnosis
    private enum StartupMaintenanceState {
        case idle
        case prepared
        case running
        case finished
    }

    private struct PendingResume {
        let installationID: String
        let taskID: TaskID
        let removal: Bool
    }

    private var checkedService = false
    private var pastDatabaseLocks: Set<UUID> = []
    private var startupMaintenanceState: StartupMaintenanceState = .idle
    private var startupMaintenanceWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingResumes: [PendingResume] = []

    init(
        paths: Paths, service: InstallService, registry: TaskRegistry, artifacts: ArtifactRegistry,
        installations: InstallationStore, packages: InstalledPackageSource, fileLists: PackageFileLists,
        approvals: ApprovalLedger, pollInterval: TimeInterval = 0.25, grace: TimeInterval = InstallBridge.serviceGrace,
        handshakeWait: TimeInterval = InstallBridge.handshakeLimit, reconcileWait: TimeInterval = InstallBridge.reconcileLimit,
        diagnosis: InstallServiceDiagnosis? = nil,
    ) {
        self.paths = paths; self.service = service; self.registry = registry; self.artifacts = artifacts
        self.installations = installations; self.packages = packages; self.fileLists = fileLists
        self.approvals = approvals; self.pollInterval = pollInterval; self.grace = grace
        self.handshakeWait = handshakeWait; self.reconcileWait = reconcileWait
        self.diagnosis = diagnosis ?? .live(installRoot: paths.installRoot)
    }

    func prepareStartupMaintenance() {
        guard startupMaintenanceState == .idle else { return }
        startupMaintenanceState = .prepared
    }

    func beginStartupMaintenance() {
        guard startupMaintenanceState == .idle || startupMaintenanceState == .prepared else { return }
        startupMaintenanceState = .running
        Task {
            await self.pruneLeftoverToolchains()
            await self.reconcile()
            self.finishStartupMaintenance()
        }
    }

    private func finishStartupMaintenance() {
        startupMaintenanceState = .finished
        let resumed = pendingResumes
        pendingResumes.removeAll()
        for pending in resumed {
            if pending.removal {
                Task {
                    guard await self.registry.record(pending.taskID)?.state.isTerminal != true else { return }
                    await self.runRemoval(pending.installationID, taskID: pending.taskID)
                }
            } else {
                Task {
                    guard await self.registry.record(pending.taskID)?.state.isTerminal != true else { return }
                    await self.runInstall(pending.installationID, taskID: pending.taskID)
                }
            }
        }
        let waiters = startupMaintenanceWaiters
        startupMaintenanceWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForStartupMaintenance() async {
        guard startupMaintenanceState == .prepared || startupMaintenanceState == .running else { return }
        await withCheckedContinuation { continuation in
            startupMaintenanceWaiters.append(continuation)
        }
    }

    // MARK: Install

    func install(_ request: InstallPackageRequest, caller: Caller) async throws -> TaskHandle {
        await waitForStartupMaintenance()
        guard let digest = InstallDigest.normalized(request.digest) else {
            throw ApelinError(.badRequest, "digest must be the package's SHA-256: 64 hex digits")
        }
        let (origin, source, artifact, expectedPackage) = try await resolveSource(request, digest: digest, caller: caller)
        if case let .worker(.agent, session) = caller {
            try await checkAgentInstall(artifact: artifact, session: session)
        }
        try await requireService()

        let installationID = UUID().uuidString.lowercased()
        let staged = paths.staging.appendingPathComponent(installationID + ".deb")
        let (packageID, version): (String, String)
        do {
            let stagedDigest = try stage(from: source, to: staged)
            guard stagedDigest == digest else {
                throw ApelinError(.conflict, "the package's SHA-256 is \(stagedDigest), not \(digest); it changed after it was approved")
            }
            switch try (readControl(staged), expectedPackage) {
            case let (control?, expected):
                if let expected, expected != control.packageID {
                    throw ApelinError(.conflict, "the package was expected to be \(expected); its control file says \(control.packageID)")
                }
                (packageID, version) = (control.packageID, control.version)
            case let (nil, expected?): (packageID, version) = (expected, artifact?.version ?? "")
            default:
                throw ApelinError(.badRequest, "the package's control file could not be read (gzip, xz or uncompressed control members only)")
            }
            try await ManagedPackagePolicy.checkInstall(packageID: packageID, origin: origin, installed: packages.installedPackages(), records: installations.all())
        } catch { unlink(staged.path); throw error }

        let handle = await registry.create(kind: .install, owner: nil)
        let now = Date()
        let record = InstallationRecord(
            installationID: installationID, origin: origin, artifactID: request.artifactID, artifactDigest: digest,
            projectID: artifact?.projectID, buildID: artifact?.buildID, packageID: packageID, version: version,
            packagingDigest: artifact?.packagingDigest, transactionID: UUID().uuidString.lowercased(),
            taskID: handle.taskID.rawValue, status: .staged, createdAt: now, updatedAt: now, followedSeq: 0,
        )
        do { try await installations.save(record) }
        catch { unlink(staged.path); await registry.finish(handle.taskID, .failed, message: Self.message(error)); throw error }
        await registry.setResume(handle.taskID, .object(["installationID": .string(installationID)]))
        await registry.append(handle.taskID, kind: "stage", payload: .object([
            "stage": .string("staged"), "installationID": .string(installationID), "packageID": .string(packageID),
            "version": .string(version), "digest": .string(digest), "transactionID": .string(record.transactionID),
        ]))
        Task { await self.runInstall(installationID, taskID: handle.taskID) }
        return handle
    }

    private func resolveSource(_ request: InstallPackageRequest, digest: String, caller: Caller) async throws -> (InstallationRecord.Origin, String, ArtifactRegistry.Artifact?, String?) {
        if let toolchain = Self.toolchainID(request.artifactID) {
            guard caller == .app || caller.isEnvironment else {
                throw ApelinError(.denied, "a toolchain package is installed by the environment worker or the app")
            }
            return (.environment, paths.dataFolder + "/Environment/Artifacts/" + request.artifactID + ".deb", nil, ManagedPackagePolicy.toolchainPrefix + toolchain)
        }
        if request.artifactID.hasPrefix("file:") {
            guard caller == .app else { throw ApelinError(.denied, "only the app installs a file; the agent installs build artifacts") }
            let relative = String(request.artifactID.dropFirst(5))
            guard CanonicalPath.isPlainRelative(relative) else { throw ApelinError(.badRequest, "file: takes a path inside ~/Documents/wiki.qaq.apelin") }
            return (.file, paths.dataFolder + "/" + relative, nil, nil)
        }
        guard let found = await artifacts.artifact(request.artifactID) else { throw ApelinError(.notFound, "no build produced artifact \(request.artifactID)") }
        guard found.digest == digest else { throw ApelinError(.conflict, "artifact \(request.artifactID) is \(found.digest), not \(digest)") }
        guard caller == .app || caller.isAgent else { throw ApelinError(.denied, "build artifacts are installed by the app or the agent") }
        return (.build, found.path, found, found.packageID)
    }

    private func checkAgentInstall(artifact: ArtifactRegistry.Artifact?, session: String?) async throws {
        guard let artifact else { throw ApelinError(.denied, "the agent installs build artifacts only") }
        guard await approvals.mode(session: session).asks else { return }
        guard let project = artifact.projectID, let packaging = artifact.packagingDigest else {
            throw ApelinError(.denied, "approval required: the build recorded no packaging digest for \(artifact.artifactID), so the host cannot tell it matches the template")
        }
        guard try await approvals.allows(packaging, kind: .packaging, project: project) else {
            throw ApelinError(.denied, "approval required: the packaging description \(packaging) of project \(project) changed since the template and was never approved")
        }
    }

    private func runInstall(_ installationID: String, taskID: TaskID) async {
        guard var record = await installations.record(installationID) else {
            await registry.finish(taskID, .failed, message: "This installation could not be found. Try again.")
            return
        }
        guard let transaction = UUID(uuidString: record.transactionID) else {
            await registry.finish(taskID, .failed, message: "This installation's details are damaged. Install the package again.")
            return
        }
        let staged = paths.staging.appendingPathComponent(installationID + ".deb")
        let expected = record.packageID
        defer {
            if record.status != .staged {
                unlink(staged.path)
            }
        }

        do {
            if record.status == .staged {
                let fd = open(staged.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw ApelinError(.internal, "The package to install could not be found. Install it again.") }
                defer { close(fd) }
                let status = try await withServiceGrace {
                    try await self.service.submitInstall(transaction: transaction, descriptor: fd, sha256: record.artifactDigest)
                }
                record = try await installations.update(installationID) { $0.status = .submitted }
                await registry.append(taskID, kind: "stage", payload: .object([
                    "stage": .string("submitted"), "transactionID": .string(record.transactionID), "duplicate": .bool(status.duplicate),
                ]))
            }
            let (final, receipt, lockedOut) = try await followTransaction(transaction, after: record.followedSeq, taskID: taskID, installationID: installationID)
            if final.state == .succeeded {
                record = try await installations.update(installationID) {
                    $0.status = .installed; $0.receipt = receipt; $0.packageID = final.packageID ?? $0.packageID
                    if let v = final.version, !v.isEmpty {
                        $0.version = v
                    }
                }
                await finishInstalled(record, expecting: expected, taskID: taskID)
            } else if landed(record) {
                record = try await installations.update(installationID) { $0.status = .installed; $0.receipt = receipt; $0.receipt?.confirmed = true }
                await confirmLanded(record, after: Self.unfinished(final), expecting: expected, taskID: taskID)
            } else {
                record = try await installations.update(installationID) { $0.status = .failed; $0.receipt = receipt }
                let inTheWay = await conflicts(blocking: record, staged: staged)
                for conflict in inTheWay.found {
                    await registry.append(taskID, kind: "conflict", payload: try? JSONValue(encoding: conflict))
                }
                let message = formatFailure(
                    lockedOut: lockedOut, reported: final.failureText, busyReported: final.failureText ?? "\(Self.unfinished(final)).",
                    fallback: "\(Self.unfinished(final)), and \(record.packageID) \(record.version) is not installed. Try again.",
                    explanation: inTheWay.explanation,
                )
                await registry.finish(taskID, .failed, message: message)
            }
        } catch {
            let neverSubmitted = record.status == .staged
            if neverSubmitted {
                record.status = .failed
                _ = try? await installations.update(installationID) { $0.status = .failed }
            }
            if record.status == .submitted, landed(record),
               let installed = try? await installations.update(installationID, {
                   $0.status = .installed
                   $0.receipt = .init(state: "unknown", failureText: Self.message(error), finishedAt: Date(), confirmed: true)
               })
            {
                record = installed
                await confirmLanded(record, after: Self.message(error), expecting: expected, taskID: taskID)
                return
            }
            await registry.finish(taskID, .failed, message: neverSubmitted ? submissionFailure(error) : Self.message(error))
        }
    }

    private func conflicts(blocking record: InstallationRecord, staged: URL) async -> (found: [InstallConflict], explanation: String?) {
        let files = await artifacts.artifact(record.artifactID)?.packageFiles ?? []
        guard let installed = try? packages.installedPackages() else { return ([], nil) }
        let found = await InstallConflicts.find(
            packageID: record.packageID, packageFiles: files, control: try? readControl(staged),
            installed: installed, lists: fileLists, records: installations.all(),
        )
        return (found, InstallConflicts.explanation(found, installed: installed))
    }

    private func landed(_ record: InstallationRecord) -> Bool {
        guard let current = try? packages.installedPackages()[record.packageID], current.isInstalled,
              current.version == record.version, let written = fileLists.written(of: record.packageID)
        else { return false }
        return written.timeIntervalSince(record.createdAt) > -1 // Filesystem timestamps may have 1s granularity.
    }

    private func confirmLanded(_ record: InstallationRecord, after problem: String, expecting expected: String, taskID: TaskID) async {
        NSLog("apelind-session: %@ %@ is installed although: %@", record.packageID, record.version, problem)
        await registry.append(taskID, kind: "stage", payload: .object([
            "stage": .string("confirmed"),
            "note": .string("\(problem). The package database shows \(record.packageID) \(record.version) installed, so the installation is recorded."),
        ]))
        await finishInstalled(record, expecting: expected, taskID: taskID)
    }

    private static func unfinished(_ s: InstallTransactionStatus) -> String {
        "Irisin ended the installation as \(s.state.rawValue)\(s.exitStatus.map { ", exit status \($0)" } ?? "") without saying why"
    }

    private func finishInstalled(_ record: InstallationRecord, expecting expected: String, taskID: TaskID) async {
        guard record.packageID == expected else {
            await registry.finish(taskID, .failed, message: "Installed \(record.packageID) instead of \(expected). Details are saved in installation \(record.installationID).")
            return
        }
        let resultValue = try? JSONValue(encoding: InstallResult(
            installationID: record.installationID, transactionID: record.transactionID, packageID: record.packageID,
            version: record.version, artifactDigest: record.artifactDigest, projectID: record.projectID, buildID: record.buildID,
        ))
        await registry.append(taskID, kind: "result", payload: resultValue)
        await registry.append(taskID, kind: TaskEvent.stateKind, payload: .object(["state": .string(TaskState.succeeded.rawValue), "result": resultValue ?? .null]))
    }

    // MARK: Remove

    func remove(_ request: RemovePackageRequest, caller: Caller) async throws -> TaskHandle {
        await waitForStartupMaintenance()
        guard InstallationStore.validID(request.installationID) else {
            throw ApelinError(.badRequest, "an installation ID is the lowercase UUID returned by the install")
        }
        let found = await installations.record(request.installationID)
        try await ManagedPackagePolicy.checkRemoval(found, installed: packages.installedPackages(), records: installations.all())
        guard var record = found else { throw ApelinError(.notFound, "no installation \(request.installationID)") }
        try Self.checkRemover(caller, of: record)
        if case let .worker(.agent, session) = caller, await approvals.mode(session: session).asks {
            guard let session, await approvals.takeRemoval(installationID: record.installationID, session: session) else {
                throw ApelinError(.denied, "approval required: removing \(record.packageID) needs the user's approval for this removal")
            }
        }
        try await requireService()
        let handle = await registry.create(kind: .install, owner: nil)
        do {
            record = try await installations.update(record.installationID) {
                $0.status = .removing; $0.removalTransactionID = UUID().uuidString.lowercased()
                $0.removalTaskID = handle.taskID.rawValue; $0.followedSeq = 0
            }
        } catch { await registry.finish(handle.taskID, .failed, message: Self.message(error)); throw error }
        await registry.setResume(handle.taskID, .object(["installationID": .string(record.installationID), "removal": .bool(true)]))
        await registry.append(handle.taskID, kind: "stage", payload: .object([
            "stage": .string("removing"), "installationID": .string(record.installationID),
            "packageID": .string(record.packageID), "transactionID": .string(record.removalTransactionID ?? ""),
        ]))
        Task { await self.runRemoval(record.installationID, taskID: handle.taskID) }
        return handle
    }

    private func runRemoval(_ installationID: String, taskID: TaskID) async {
        guard let record = await installations.record(installationID),
              let transaction = record.removalTransactionID.flatMap(UUID.init(uuidString:))
        else { await registry.finish(taskID, .failed, message: "This installation could not be found. Try again."); return }
        var submitted = false
        do {
            _ = try await withServiceGrace { try await self.service.removePackage(transaction: transaction, packageID: record.packageID) }
            submitted = true
            let (final, receipt, lockedOut) = try await followTransaction(transaction, after: record.followedSeq, taskID: taskID, installationID: installationID)
            if final.state == .succeeded {
                try await installations.update(installationID) { $0.status = .removed; $0.removalReceipt = receipt }
                if let line = pruneToolchainTree(of: record.packageID) {
                    await registry.append(taskID, kind: "log", payload: .object(["line": .string(line)]))
                }
                let removed: JSONValue = .object([
                    "installationID": .string(installationID), "packageID": .string(record.packageID),
                    "transactionID": .string(transaction.uuidString.lowercased()),
                ])
                await registry.append(taskID, kind: "removed", payload: removed)
                await registry.append(taskID, kind: TaskEvent.stateKind, payload: .object(["state": .string(TaskState.succeeded.rawValue), "removed": removed]))
            } else {
                try await installations.update(installationID) { $0.status = .installed; $0.removalReceipt = receipt }
                let msg = formatFailure(lockedOut: lockedOut, reported: final.failureText, busyReported: final.failureText, fallback: "Irisin could not remove the package. Try again.")
                await registry.finish(taskID, .failed, message: msg)
            }
        } catch {
            await registry.finish(taskID, .failed, message: submitted ? Self.message(error) : submissionFailure(error))
        }
    }

    private static func checkRemover(_ caller: Caller, of record: InstallationRecord) throws {
        switch (caller, record.origin) {
        case (.app, _), (.worker(.agent, _), .build), (.worker(.environment, _), .environment): return
        case (.worker(.agent, _), .environment):
            throw ApelinError(.denied, "Apelin's toolchain packages are removed in Settings, not by the agent.")
        case (.worker(.agent, _), .file):
            throw ApelinError(.denied, "This package was installed from a file, not by a project's build, so the agent cannot remove it. Remove it with your preferred package manager.")
        case (.worker(.environment, _), _):
            throw ApelinError(.denied, "the environment worker removes the toolchain packages it installed, nothing else")
        case (.worker, _):
            throw ApelinError(.denied, "removePackage is not available to this caller")
        }
    }

    // MARK: List, Cleanup, Respring, Resume

    func list(_ request: InstallationListRequest, caller: Caller) async throws -> InstallationListResponse {
        await waitForStartupMaintenance()
        let installed = try packages.installedPackages()
        let records = await installations.all()
        let newest = records.filter { $0.status == .installed || $0.status == .removing }
            .reduce(into: [String: InstallationRecord]()) { $0[$1.packageID] = $1 }
        let listed = newest.values.filter {
            installed[$0.packageID]?.isInstalled == true
                && (request.packageID == nil || $0.packageID == request.packageID)
                && (request.projectID == nil || $0.projectID == request.projectID)
        }
        return InstallationListResponse(installations: listed.sorted { $0.createdAt > $1.createdAt }.map { record in
            var refusal: String?
            do { try ManagedPackagePolicy.checkRemoval(record, installed: installed, records: records); try Self.checkRemover(caller, of: record) }
            catch { refusal = Self.message(error) }
            return InstallationSummary(
                installationID: record.installationID, packageID: record.packageID, version: record.version,
                projectID: record.projectID, buildID: record.buildID,
                installedAt: record.receipt?.finishedAt ?? record.createdAt, removable: refusal == nil, reason: refusal,
            )
        })
    }

    private func pruneToolchainTree(of packageID: String) -> String? {
        guard let id = ToolchainTreePruner.toolchainID(packageID: packageID) else { return nil }
        let folder = "usr/lib/apelin/toolchains/" + id
        switch ToolchainTreePruner.prune(installRoot: paths.installRoot, id: id) {
        case .pruned: return "Removed the empty folders the toolchain left in \(folder)."
        case .absent: return nil
        case let .kept(reason): return "Left \(folder) in place: \(reason)."
        }
    }

    func pruneLeftoverToolchains() async {
        guard let database = try? packages.installedPackages() else { return }
        let handled = await Set(installations.all().filter { [.staged, .submitted, .removing].contains($0.status) }.map(\.packageID))
        for id in ToolchainTreePruner.toolchainIDs(installRoot: paths.installRoot) {
            let packageID = ManagedPackagePolicy.toolchainPrefix + id
            if let entry = database[packageID], !entry.status.hasSuffix(" not-installed") {
                continue
            }
            if !handled.contains(packageID), ToolchainTreePruner.prune(installRoot: paths.installRoot, id: id) == .pruned {
                NSLog("apelind-session: removed the empty folders toolchain %@ left", id)
            }
        }
    }

    func respring() async throws {
        await waitForStartupMaintenance()
        try await requireService()
        _ = try await withServiceGrace { try await self.service.respring(transaction: UUID()) }
    }

    func resume(_ record: TaskRegistry.Record) async -> Bool {
        guard let id = record.resume?["installationID"]?.stringValue, let inst = await installations.record(id) else { return false }
        let isRemoval = record.resume?["removal"]?.boolValue == true
        if isRemoval {
            guard inst.status == .removing else { return false }
        } else {
            guard inst.status == .staged || inst.status == .submitted else { return false }
        }
        await registry.append(record.id, kind: "stage", payload: .object(["stage": .string("resumed")]))
        if startupMaintenanceState == .prepared || startupMaintenanceState == .running {
            pendingResumes.append(PendingResume(installationID: id, taskID: record.id, removal: isRemoval))
            return true
        }
        if isRemoval {
            Task { await self.runRemoval(id, taskID: record.id) }
        } else {
            Task { await self.runInstall(id, taskID: record.id) }
        }
        return true
    }

    func reconcile() async {
        let service = service
        let timeout = reconcileWait
        for record in await installations.all() where record.status == .submitted || record.status == .removing {
            let removing = record.status == .removing
            guard let transaction = (removing ? record.removalTransactionID : record.transactionID).flatMap(UUID.init(uuidString:)),
                  let task = (removing ? record.removalTaskID : record.taskID).map(TaskID.init(rawValue:)),
                  await registry.record(task)?.state.isTerminal ?? true
            else { continue }
            let attempt = await Patience.answer(within: timeout) { () async -> Result<InstallTransactionStatus, Error> in
                do { return try await .success(service.status(of: transaction)) } catch { return .failure(error) }
            }
            guard let attempt else {
                service.reset()
                NSLog("apelind-session: timed out reconciling installation %@ with irisind", record.installationID)
                break
            }
            guard case let .success(status) = attempt, status.state.isFinished else { continue }
            let receipt = Self.receipt(status)
            _ = try? await installations.update(record.installationID) {
                if removing {
                    $0.status = status.state == .succeeded ? .removed : .installed; $0.removalReceipt = receipt
                } else {
                    $0.status = status.state == .succeeded ? .installed : .failed; $0.receipt = receipt
                }
            }
        }
    }

    // MARK: Helpers

    private func followTransaction(_ transaction: UUID, after seq: UInt64, taskID: TaskID, installationID: String) async throws -> (InstallTransactionStatus, InstallationRecord.Receipt, Bool) {
        var cursor = seq
        var missingSince: Date?
        while true {
            do {
                let batch = try await service.events(of: transaction, after: cursor)
                missingSince = nil
                for event in batch.events where event.sequence > cursor {
                    await registry.append(taskID, kind: "irisin", payload: Self.payload(event))
                    cursor = event.sequence
                    if let phase = event.phase, phase != "preparing" {
                        pastDatabaseLocks.insert(transaction)
                    }
                }
                if !batch.events.isEmpty {
                    _ = try? await installations.update(installationID) { $0.followedSeq = cursor }
                }
                if batch.status.state.isFinished, cursor + 1 >= batch.status.nextSequence {
                    return (batch.status, Self.receipt(batch.status), pastDatabaseLocks.remove(transaction) == nil && seq == 0)
                }
                if !batch.events.isEmpty, cursor + 1 < batch.status.nextSequence {
                    continue
                }
            } catch let error as InstallServiceError where error.isTransient {
                let since = missingSince ?? Date()
                missingSince = since
                if Date().timeIntervalSince(since) > 60 {
                    throw error
                }
            }
            if await registry.record(taskID)?.state.isTerminal == true {
                throw ApelinError(.cancelled, "the task ended")
            }
            // sleep-cancellation: poll loop checks registry terminal state above, not Swift task cancellation
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    private func formatFailure(lockedOut: Bool, reported: String?, busyReported: String?, fallback: String, explanation: String? = nil) -> String {
        if lockedOut, let holders = Optional(diagnosis.lockHolders()), let busy = PackageDatabaseLock.sentence(holders) {
            NSLog("apelind-session: the package database is held by %@", String(describing: holders))
            return busyReported.map { "\(busy) Irisin reported: \($0)" } ?? busy
        }
        if let explanation {
            return reported.map { "\(explanation) Irisin reported: \($0)" } ?? explanation
        }
        return reported ?? fallback
    }

    private func withServiceGrace<T>(_ body: () async throws -> T) async throws -> T {
        let start = Date()
        let retryNanos = UInt64(min(1, grace / 4) * 1_000_000_000)
        while true {
            do { return try await body() }
            catch let error as InstallServiceError where error.isTransient && Date().timeIntervalSince(start) < grace {
                // sleep-cancellation: bounded transient-error retry backoff within grace duration
                try? await Task.sleep(nanoseconds: retryNanos)
            }
        }
    }

    private func requireService() async throws {
        guard !checkedService else { return }
        let start = Date()
        let service = service
        let info: InstallServiceInfo
        do {
            info = try await withServiceGrace {
                let left = max(self.handshakeWait - Date().timeIntervalSince(start), 0.05)
                let attempt = await Patience.answer(within: left) { () async -> Result<InstallServiceInfo, Error> in
                    do { return try await .success(service.serviceInfo()) } catch { return .failure(error) }
                }
                guard let attempt else { service.reset(); throw InstallServiceError(.noAnswer) }
                return try attempt.get()
            }
        } catch let error as InstallServiceError {
            switch error.code {
            case .unavailable, .interrupted, .noAnswer:
                let problem = diagnosis.problem(after: error.code, packages: packages)
                NSLog("apelind-session: irisind did not answer the handshake (%@); found %@", error.description, String(describing: problem))
                throw ApelinError(.unavailable, problem.message)
            default: throw ApelinError(.unavailable, Self.message(error))
            }
        }
        let missing = InstallServiceRequirement.capabilities.subtracting(info.capabilities)
        guard missing.isEmpty else {
            NSLog("apelind-session: irisind lacks %@", missing.sorted().joined(separator: ", "))
            throw ApelinError(.unavailable, "This version of Irisin cannot install packages for Apelin. Update Irisin, then try again.")
        }
        guard (CanonicalPath.resolve(info.installRoot) ?? info.installRoot) == (CanonicalPath.resolve(paths.installRoot) ?? paths.installRoot) else {
            throw ApelinError(.unavailable, "Irisin installs to \(info.installRoot), but Apelin is installed in \(paths.installRoot). Make sure Apelin and Irisin are installed in the same location, then try again.")
        }
        checkedService = true
    }

    private func submissionFailure(_ error: Error) -> String {
        guard let f = error as? InstallServiceError, f.isTransient else { return Self.message(error) }
        return diagnosis.problem(after: f.code, packages: packages).message
    }

    private func stage(from source: String, to staged: URL) throws -> String {
        guard !CanonicalPath.containsNUL(source) else { throw ApelinError(.badRequest, "the path contains a NUL byte") }
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw ApelinError(.notFound, "\(source): \(String(cString: strerror(errno)))") }
        defer { close(input) }
        guard let opened = FileScopes.descriptorPath(input), let folder = CanonicalPath.resolve(paths.dataFolder),
              CanonicalPath.isCanonical(opened, inside: folder)
        else { throw ApelinError(.denied, "an artifact lives inside ~/Documents/wiki.qaq.apelin") }
        var metadata = stat()
        guard fstat(input, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw ApelinError(.badRequest, "\(source) is not a regular file")
        }
        guard metadata.st_size > 0, Int64(metadata.st_size) <= Self.maximumPackageBytes else {
            throw ApelinError(.badRequest, "a package must be 1 byte to \(Self.maximumPackageBytes >> 30) GiB")
        }
        try FileManager.default.createDirectory(at: paths.staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let output = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ApelinError(.internal, "staging: \(String(cString: strerror(errno)))") }
        defer { close(output) }
        let (_, hex) = try copyAndHash(
            from: input, to: output, maxBytes: Self.maximumPackageBytes, bufferSize: 1 << 20,
            readError: "reading \(source)", writeError: "staging", limitError: "a package is at most \(Self.maximumPackageBytes >> 30) GiB",
        )
        guard fsync(output) == 0 else { throw ApelinError(.internal, "staging: \(String(cString: strerror(errno)))") }
        return hex
    }

    private func readControl(_ staged: URL) throws -> DebControlPeek.Control? {
        let fd = open(staged.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ApelinError(.internal, "The package to install could not be found. Install it again.") }
        defer { close(fd) }
        do { return try DebControlPeek.read(descriptor: fd) }
        catch DebControlPeek.Failure.notADebian { throw ApelinError(.badRequest, "the artifact is not a Debian package") }
        catch { return nil }
    }

    static func toolchainID(_ artifactID: String) -> String? {
        guard artifactID.hasPrefix("toolchain-") else { return nil }
        let id = String(artifactID.dropFirst(10))
        guard !id.isEmpty, id.count <= 128, !id.hasPrefix("."),
              id.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 122).contains($0) || (65 ... 90).contains($0) || $0 == 45 || $0 == 46 })
        else { return nil }
        return id.lowercased()
    }

    private static func receipt(_ s: InstallTransactionStatus) -> InstallationRecord.Receipt {
        .init(state: s.state.rawValue, exitStatus: s.exitStatus, packageID: s.packageID, version: s.version, failure: s.failure, failureText: s.failureText, finishedAt: Date())
    }

    private static func payload(_ e: InstallTransactionEvent) -> JSONValue {
        let pairs: [(String, JSONValue?)] = [
            ("seq", .number(Double(e.sequence))), ("kind", .string(e.kind)), ("text", .string(e.text)),
            ("phase", e.phase.map(JSONValue.string)), ("step", e.step.map(JSONValue.string)),
            ("package", e.packageID.map(JSONValue.string)), ("version", e.version.map(JSONValue.string)),
            ("done", e.completed.map { .number(Double($0)) }), ("total", e.total.map { .number(Double($0)) }),
            ("exit", e.exitStatus.map { .number(Double($0)) }), ("problem", e.problem.map(JSONValue.string)),
        ]
        return .object(pairs.reduce(into: [:]) {
            if let v = $1.1 {
                $0[$1.0] = v
            }
        })
    }

    private static func message(_ error: Error) -> String {
        if let e = error as? ApelinError {
            return e.message.isEmpty ? e.code.rawValue : e.message
        }
        if let e = error as? InstallServiceError {
            return e.message.isEmpty ? e.description : e.message
        }
        return String(describing: error)
    }
}
