import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

// Shared test harness, process runner, fakes and approval-rule verifier for SessionHost tests.

extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }; return try body()
    }
}

var failures = 0
var checks = 0

func check(_ condition: @autoclosure () throws -> Bool, _ what: String, line: UInt = #line) rethrows {
    checks += 1
    if try !condition() {
        failures += 1; print("FAIL \(what) (line \(line))")
    }
}

private func verifyCaught(_ error: Error, _ what: String, code: ApelinError.Code?, allowNonApelin: Bool, line: UInt) {
    if let error = error as? ApelinError {
        if let code, error.code != code {
            failures += 1; print("FAIL \(what): \(error) (line \(line))")
        }
    } else if !allowNonApelin || code != nil {
        failures += 1; print("FAIL \(what): \(error) (line \(line))")
    }
}

func expectError(_ what: String, code: ApelinError.Code? = nil, line: UInt = #line, _ body: () throws -> Void) {
    checks += 1
    do {
        try body(); failures += 1; print("FAIL \(what): no error (line \(line))")
    } catch {
        verifyCaught(error, what, code: code, allowNonApelin: true, line: line)
    }
}

@MainActor
func expectErrorAsync(_ what: String, code: ApelinError.Code? = nil, line: UInt = #line, _ body: () async throws -> Void) async {
    checks += 1
    do {
        try await body(); failures += 1; print("FAIL \(what): no error (line \(line))")
    } catch {
        verifyCaught(error, what, code: code, allowNonApelin: false, line: line)
    }
}

let scratch: URL = {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("apelin-session-host-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}()

let scratchPath = CanonicalPath.resolve(scratch.path)!

func write(_ path: String, _ text: String, mode: mode_t = 0o644) {
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
    chmod(path, mode)
}

func entryExists(_ path: String) -> Bool {
    var st = stat(); return lstat(path, &st) == 0
}

func json(_ text: String) -> JSONValue {
    (try? JSONCoding.decode(JSONValue.self, from: Data(text.utf8))) ?? .null
}

func sha256(_ path: String) -> String {
    let fd = open(path, O_RDONLY); defer { close(fd) }
    return String(try! ProtectedEditPolicy.sha256(descriptor: fd).dropFirst(7))
}

@discardableResult
func runProcess(_ executable: String, _ arguments: [String], in directory: String? = nil, environment: [String: String]? = nil, capture: Bool = false) throws -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    if let directory {
        p.currentDirectoryURL = URL(fileURLWithPath: directory)
    }
    if let environment {
        p.environment = environment
    }
    let pipe = capture ? Pipe() : nil
    p.standardOutput = pipe ?? FileHandle.nullDevice
    p.standardError = pipe ?? FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    try p.run()
    let output = pipe.map { String(decoding: $0.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) } ?? ""
    exited.wait()
    return (p.terminationStatus, output)
}

func run(_ executable: String, _ arguments: [String], in directory: String) {
    precondition((try! runProcess(executable, arguments, in: directory)).status == 0, "\(executable) \(arguments) failed")
}

func arArchive(_ members: [(name: String, contents: Data)]) -> Data {
    var archive = Data("!<arch>\n".utf8)
    func pad(_ s: String, _ n: Int) -> String {
        s.padding(toLength: n, withPad: " ", startingAt: 0)
    }
    for (name, contents) in members {
        archive.append(Data((pad(name + "/", 16) + pad("0", 12) + pad("0", 6) + pad("0", 6) + pad("100644", 8) + pad("\(contents.count)", 10) + "`\n").utf8))
        archive.append(contents)
        if contents.count % 2 == 1 {
            archive.append(0x0A)
        }
    }
    return archive
}

func makeDeb(at path: String, package: String, version: String, fields: String = "") {
    let work = scratchPath + "/deb-\(UUID().uuidString)"
    write(work + "/control/control", "Package: \(package)\nVersion: \(version)\nArchitecture: iphoneos-arm64e\n\(fields)Description: test\n")
    write(work + "/data/usr/share/\(package)/hello", "hello\n")
    run("/usr/bin/tar", ["--format", "ustar", "-czf", work + "/control.tar.gz", "-C", work + "/control", "./control"], in: work)
    run("/usr/bin/tar", ["--format", "ustar", "-czf", work + "/data.tar.gz", "-C", work + "/data", "."], in: work)
    FileManager.default.createFile(atPath: path, contents: arArchive([
        ("debian-binary", Data("2.0\n".utf8)),
        ("control.tar.gz", FileManager.default.contents(atPath: work + "/control.tar.gz")!),
        ("data.tar.gz", FileManager.default.contents(atPath: work + "/data.tar.gz")!),
    ]))
}

func record(_ id: String = UUID().uuidString.lowercased(), package: String, version: String, status: InstallationRecord.Status = .installed, created: Date = Date()) -> InstallationRecord {
    InstallationRecord(
        installationID: id, origin: .build, artifactID: "a", artifactDigest: String(repeating: "0", count: 64),
        projectID: "p", buildID: "b", packageID: package, version: version, packagingDigest: nil,
        transactionID: UUID().uuidString.lowercased(), taskID: nil, status: status, createdAt: created, updatedAt: created, followedSeq: 0,
        receipt: status == .installed ? .init(state: "succeeded", exitStatus: 0, packageID: package, version: version, failure: nil, failureText: nil, finishedAt: created) : nil,
        removalTransactionID: nil, removalTaskID: nil, removalReceipt: nil,
    )
}

func waitForEnd(_ registry: TaskRegistry, _ handle: TaskHandle) async throws -> TaskEventBatch {
    var batch = try await registry.attach(handle.taskID, as: handle.kind.attachOperation, afterSeq: .start, waitMilliseconds: 0)
    for _ in 0 ..< 200 where !batch.finished {
        try await Task.sleep(nanoseconds: 20_000_000)
        batch = try await registry.attach(handle.taskID, as: handle.kind.attachOperation, afterSeq: .start, waitMilliseconds: 0)
    }
    return batch
}

/// Reusable async one-shot barrier shared by Patience, FakeTaskWorker and AgentOpenTurns checks.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { c in
            let resume = lock.withLock {
                if !isOpen {
                    waiting.append(c)
                }; return isOpen
            }
            if resume {
                c.resume()
            }
        }
    }

    func open() {
        let pending = lock.withLock { isOpen = true; defer { waiting = [] }; return waiting }
        pending.forEach { $0.resume() }
    }
}

/// Shared session/registry/ledger/artifact fixture for agent authorization and approval tests.
struct SessionHostTestEnv {
    let registry: TaskRegistry
    let ledger: ApprovalLedger
    let artifacts: ArtifactRegistry
    let project: ResolvedProject
    let table: AgentSessionTable

    static func make(_ name: String, projectID: String? = nil, projectName: String? = nil, projectPath: String = scratchPath, table: AgentSessionTable = .shared) async -> SessionHostTestEnv {
        let base = scratch.appendingPathComponent("env-\(name)")
        let registry = TaskRegistry(directory: base.appendingPathComponent("tasks"))
        await registry.load()
        return SessionHostTestEnv(
            registry: registry, ledger: ApprovalLedger(directory: base.appendingPathComponent("approvals")),
            artifacts: ArtifactRegistry(file: base.appendingPathComponent("artifacts.json")),
            project: ResolvedProject(id: projectID ?? "p-\(name)", name: projectName ?? name, path: projectPath), table: table,
        )
    }

    func session(_ id: String, mode: ApprovalMode = .confirm, project: ResolvedProject? = nil, asks: Bool = true, parent: String? = nil, depth: Int = 0, syncLedger: Bool = false) async -> AgentSessionTable.Entry {
        let entry = await AgentSessionTable.Entry(
            sessionID: id, task: registry.create(kind: .agent, owner: .agent, ownerKey: id),
            project: project ?? self.project, mode: mode, asksBeforeScreen: asks, createdAt: Date(), parentSessionID: parent, depth: depth,
        )
        await table.add(entry)
        if syncLedger {
            await ledger.setMode(mode, session: id)
        }
        return entry
    }

    func ask(_ entry: AgentSessionTable.Entry, _ approvalID: String, tool: String, detail: JSONValue? = nil, workingDirectory: String = ".", sessionScope: Bool? = nil) async {
        var payload: [String: JSONValue] = ["approvalID": .string(approvalID), "tool": .string(tool), "workingDirectory": .string(workingDirectory)]
        if let detail {
            payload["detail"] = detail
        }
        if let sessionScope {
            payload["allowsSessionScope"] = .bool(sessionScope)
        }
        await registry.append(entry.task.taskID, kind: "approvalRequested", payload: .object(payload))
    }

    func askDetail(_ entry: AgentSessionTable.Entry, _ approvalID: String, tool: String, key: String, _ fields: [String: JSONValue], sessionScope: Bool? = nil) async {
        await ask(entry, approvalID, tool: tool, detail: .object([key: .object(fields)]), sessionScope: sessionScope)
    }

    func approve(_ entry: AgentSessionTable.Entry, _ approvalID: String, decision: ApprovalDecision = .approve) async {
        await table.record(entry.sessionID, approvalID: approvalID, decision: decision)
    }

    @discardableResult
    func relay(_ entry: AgentSessionTable.Entry, _ approvalID: String, decision: ApprovalDecision = .approve, scope: ApprovalScope? = nil, ownerVerified: Bool? = nil, workerTakesIt: Bool = true) async -> Bool {
        let req = AgentApproveRequest(sessionID: entry.sessionID, approvalID: approvalID, decision: decision, scope: scope, ownerVerified: ownerVerified)
        return await (try? AgentApprovals.relay(req, registry: registry, ledger: ledger, forward: { workerTakesIt }, accepted: { $0 })) ?? false
    }

    func kept(_ entry: AgentSessionTable.Entry, _ approvalID: String) async -> Bool {
        await table.entry(entry.sessionID)?.approvals[approvalID] == .approve
    }

    func approvedIDs(_ entry: AgentSessionTable.Entry) async -> [String] {
        await table.approvedIDs(entry.sessionID)
    }

    @discardableResult
    func recordArtifact(id: String, path: String, digest: String, packageID: String = "com.example.clock", version: String = "1.0", projectID: String? = nil, packagingDigest: String? = nil, packageFiles: [String]? = nil, buildID: TaskID? = nil) async -> ArtifactRegistry.Artifact? {
        var event: [String: JSONValue] = ["artifactID": .string(id), "path": .string(path), "digest": .string(digest), "packageID": .string(packageID), "version": .string(version), "projectID": .string(projectID ?? project.id)]
        if let packagingDigest {
            event["packagingDigest"] = .string(packagingDigest)
        }
        if let packageFiles {
            event["packageFiles"] = .array(packageFiles.map(JSONValue.string))
        }
        return await artifacts.record(event: .object(event), buildID: buildID ?? TaskID(id))
    }
}

/// Verifies standard approval-engine states for an action rule: nil session, Strict unasked,
/// mismatching cards left unspent, asked-not-approved, approved-once, and Relaxed/Full mode matrix.
@discardableResult
func assertApprovalRule(
    _ name: String, env: SessionHostTestEnv, alwaysAsks: Bool, project: ResolvedProject? = nil,
    ask: (AgentSessionTable.Entry, String) async -> Void,
    mismatches: [(String, (AgentSessionTable.Entry, String) async -> Void)],
    authorize: (AgentSessionTable.Entry?) async -> ApelinError?,
) async -> AgentSessionTable.Entry {
    let noSession = await authorize(nil)
    let strict = await env.session("\(name)-strict", mode: .confirm, project: project)
    let unasked = await authorize(strict)
    check(noSession?.code == .denied && unasked?.code == .denied, "\(name): nil session and unasked strict denied")

    for (i, (label, mismatchAsk)) in mismatches.enumerated() {
        let id = "\(name)-m-\(i)"
        await mismatchAsk(strict, id); await env.approve(strict, id)
        let refused = await authorize(strict)
        check(refused != nil, "\(name): mismatch '\(label)' refused")
    }
    let unspentBefore = await env.approvedIDs(strict)
    await ask(strict, "\(name)-exact")
    let askedOnly = await authorize(strict)
    await env.approve(strict, "\(name)-exact")
    let (approved, again, unspentAfter) = await (authorize(strict), authorize(strict), env.approvedIDs(strict))
    check(unspentBefore.count == mismatches.count && askedOnly != nil && approved == nil && again != nil && unspentAfter == unspentBefore, "\(name): asking!=approving, exact spends once, mismatches unspent")

    for mode in [ApprovalMode.relaxed, .full] {
        let entry = await env.session("\(name)-\(mode.rawValue)", mode: mode, project: project)
        if alwaysAsks {
            let mUnasked = await authorize(entry)
            await ask(entry, "\(name)-\(mode.rawValue)-exact")
            let mAsked = await authorize(entry)
            await env.approve(entry, "\(name)-\(mode.rawValue)-exact")
            let (mApproved, mAgain) = await (authorize(entry), authorize(entry))
            check(mUnasked?.code == .denied && mAsked != nil && mApproved == nil && mAgain != nil, "\(name) (\(mode.rawValue)): requires exact one-shot approval")
        } else {
            let passed = await authorize(entry)
            check(passed == nil, "\(name) (\(mode.rawValue)): passes without asking")
        }
    }
    return strict
}

// MARK: - Install service fakes & shared bridge factory

final class FakeIrisin: InstallService, @unchecked Sendable {
    enum HandshakeMode: Sendable { case ok, error(InstallServiceError.Code), hang }
    enum Lost { case installed, notInstalled }
    struct Transaction {
        var kind: String; var package: String?; var version: String?; var digest: String?
        var events: [InstallTransactionEvent] = []; var polls = 0; var failureText: String?; var lost = false
    }

    let root: String
    let lock = NSLock()
    var handshake: HandshakeMode
    var attempts = 0; var resets = 0; var submissions = 0; var duplicates = 0
    var transactions: [UUID: Transaction] = [:]
    var installedVersions: [String: String] = [:]
    var failNext = false; var failNextText: String?; var failNextPhase: String?; var loseNext: Lost?
    var listWritten: [String: Date] = [:]
    var onInstall: ((Int32) throws -> Void)?; var onRemove: ((String) -> Void)?

    init(root: String, handshake: HandshakeMode = .ok) {
        self.root = root; self.handshake = handshake
    }

    func reset() {
        lock.withLock { resets += 1 }
    }

    func serviceInfo() async throws -> InstallServiceInfo {
        switch lock.withLock({ attempts += 1; return handshake }) {
        case .ok: return InstallServiceInfo(externalVersion: 1, capabilities: InstallServiceRequirement.capabilities, installRoot: root)
        case let .error(code): throw InstallServiceError(code)
        case .hang: try await Task.sleep(nanoseconds: 60_000_000_000); throw InstallServiceError(.interrupted)
        }
    }

    func submitInstall(transaction: UUID, descriptor: Int32, sha256: String) async throws -> InstallTransactionStatus {
        let control = try? DebControlPeek.read(descriptor: descriptor)
        let actual = try ProtectedEditPolicy.sha256(descriptor: descriptor)
        var unpacked = true
        if let onInstall, actual == "sha256:" + sha256, lock.withLock({ transactions[transaction] == nil && !failNext }) {
            do { try onInstall(descriptor) } catch { unpacked = false }
        }
        return lock.withLock {
            submissions += 1
            if transactions[transaction] != nil {
                duplicates += 1; return status(transaction, duplicate: true)
            }
            var events = [InstallTransactionEvent(sequence: 1, kind: "started", text: "started")]
            var failureText: String?
            if let lost = loseNext {
                loseNext = nil
                if lost == .installed, let pkg = control?.packageID {
                    installedVersions[pkg] = control?.version; listWritten[pkg] = Date()
                }
                events.append(InstallTransactionEvent(sequence: 2, kind: "phase", text: "verifying", phase: "verifying"))
                transactions[transaction] = Transaction(kind: "install", package: control?.packageID, version: control?.version, digest: sha256, events: events, lost: true)
                return status(transaction, duplicate: false)
            }
            if actual != "sha256:" + sha256 || failNext || !unpacked {
                let text = failNextText ?? "the digest did not match"
                failureText = text
                if let phase = failNextPhase {
                    events.append(InstallTransactionEvent(sequence: 2, kind: "phase", text: phase, phase: phase))
                }
                events.append(InstallTransactionEvent(sequence: UInt64(events.count + 1), kind: "failure", text: text, problem: "installationStopped"))
                events.append(InstallTransactionEvent(sequence: UInt64(events.count + 1), kind: "exit", text: "exit 1", exitStatus: 1))
                failNext = false; failNextText = nil; failNextPhase = nil
            } else {
                events.append(contentsOf: [
                    InstallTransactionEvent(sequence: 2, kind: "phase", text: "verifying", phase: "verifying"),
                    InstallTransactionEvent(sequence: 3, kind: "package", text: "unpacking", step: "unpacking", packageID: control?.packageID, version: control?.version),
                    InstallTransactionEvent(sequence: 4, kind: "phase", text: "completed", phase: "completed"),
                    InstallTransactionEvent(sequence: 5, kind: "exit", text: "exit 0", exitStatus: 0),
                ])
            }
            transactions[transaction] = Transaction(kind: "install", package: control?.packageID, version: control?.version, digest: sha256, events: events, failureText: failureText)
            return status(transaction, duplicate: false)
        }
    }

    func removePackage(transaction: UUID, packageID: String) async throws -> InstallTransactionStatus {
        if lock.withLock({ transactions[transaction] == nil }) {
            onRemove?(packageID)
        }
        return lock.withLock {
            if transactions[transaction] != nil {
                return status(transaction, duplicate: true)
            }
            transactions[transaction] = Transaction(kind: "remove", package: packageID, events: [
                InstallTransactionEvent(sequence: 1, kind: "started", text: "started"),
                InstallTransactionEvent(sequence: 2, kind: "package", text: "removing", step: "removing", packageID: packageID),
                InstallTransactionEvent(sequence: 3, kind: "exit", text: "exit 0", exitStatus: 0),
            ])
            return status(transaction, duplicate: false)
        }
    }

    func respring(transaction: UUID) async throws -> InstallTransactionStatus {
        lock.withLock {
            transactions[transaction] = Transaction(kind: "respring", events: [InstallTransactionEvent(sequence: 1, kind: "exit", text: "exit 0", exitStatus: 0)])
            return status(transaction, duplicate: false)
        }
    }

    func status(of transaction: UUID) async throws -> InstallTransactionStatus {
        try lock.withLock { guard transactions[transaction] != nil else { throw InstallServiceError(.notFound) }; return status(transaction, duplicate: false) }
    }

    func events(of transaction: UUID, after: UInt64) async throws -> (status: InstallTransactionStatus, events: [InstallTransactionEvent]) {
        try lock.withLock {
            guard var entry = transactions[transaction] else { throw InstallServiceError(.notFound) }
            entry.polls += 1; transactions[transaction] = entry
            let visible = entry.events.prefix(min(entry.events.count, entry.polls * 2))
            return (status(transaction, duplicate: false, visible: visible.count), visible.filter { $0.sequence > after })
        }
    }

    private func status(_ transaction: UUID, duplicate: Bool, visible: Int? = nil) -> InstallTransactionStatus {
        let entry = transactions[transaction]!
        let shown = visible ?? 0
        let finished = shown == entry.events.count
        let exit = entry.events.last?.exitStatus
        let state: InstallTransactionState = finished ? (entry.lost ? .interrupted : exit == 0 ? .succeeded : .failed) : .running
        if finished, state == .succeeded, let pkg = entry.package {
            if entry.kind == "install" {
                installedVersions[pkg] = entry.version; listWritten[pkg] = Date()
            } else if entry.kind == "remove" {
                installedVersions[pkg] = nil
            }
        }
        return InstallTransactionStatus(
            transaction: transaction, kind: entry.kind, state: state, nextSequence: UInt64(shown + 1),
            exitStatus: finished ? (entry.lost ? 0 : exit) : nil, packageID: entry.lost ? nil : entry.package, version: entry.version,
            failure: state == .failed ? "installationStopped" : nil, failureText: state == .failed ? entry.failureText ?? "the digest did not match" : nil, duplicate: duplicate,
        )
    }
}

struct FakeDatabase: InstalledPackageSource {
    let irisin: FakeIrisin; var extra: [String: InstalledPackage] = [:]
    func installedPackages() throws -> [String: InstalledPackage] {
        var result = extra
        irisin.lock.withLock {
            for (pkg, ver) in irisin.installedVersions {
                result[pkg] = InstalledPackage(packageID: pkg, version: ver, status: "install ok installed", essential: false, priority: "optional")
            }
        }
        return result
    }
}

struct StaticDatabase: InstalledPackageSource {
    var packages: [String: InstalledPackage]?
    func installedPackages() throws -> [String: InstalledPackage] {
        guard let packages else { throw ApelinError(.unavailable, "unreadable") }; return packages
    }

    static func irisin(_ version: String, status: String = "install ok installed") -> StaticDatabase {
        StaticDatabase(packages: [InstallServiceRequirement.irisinPackage: InstalledPackage(packageID: InstallServiceRequirement.irisinPackage, version: version, status: status, essential: false, priority: nil)])
    }
}

struct FakeFileLists: PackageFileLists {
    var lists: [String: [String]] = [:]; var irisin: FakeIrisin?
    func written(of packageID: String) -> Date? {
        irisin?.lock.withLock { irisin?.listWritten[packageID] }
    }

    func files(of packageID: String) throws -> [String] {
        lists[packageID] ?? []
    }
}

func makeBridge(
    installRoot: String, dataFolder: String, state: URL, service: InstallService, registry: TaskRegistry,
    artifacts: ArtifactRegistry? = nil, installations: InstallationStore? = nil, packages: InstalledPackageSource,
    fileLists: PackageFileLists = FakeFileLists(), approvals: ApprovalLedger? = nil,
    pollInterval: TimeInterval = 0.01, grace: TimeInterval = InstallBridge.serviceGrace,
    handshakeWait: TimeInterval = InstallBridge.handshakeLimit, diagnosis: InstallServiceDiagnosis? = nil,
) -> InstallBridge {
    InstallBridge(
        paths: .init(installRoot: installRoot, dataFolder: dataFolder, staging: state.appendingPathComponent("staging")),
        service: service, registry: registry,
        artifacts: artifacts ?? ArtifactRegistry(file: state.appendingPathComponent("artifacts.json")),
        installations: installations ?? InstallationStore(directory: state.appendingPathComponent("installations")),
        packages: packages, fileLists: fileLists,
        approvals: approvals ?? ApprovalLedger(directory: state.appendingPathComponent("approvals")),
        pollInterval: pollInterval, grace: grace, handshakeWait: handshakeWait, diagnosis: diagnosis,
    )
}
