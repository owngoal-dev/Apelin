import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

// Install/packaging suites: ManagedPackagePolicy, DebControlPeek (incl. negative ustar),
// InstallBridge, DpkgFileLists, InstallConflicts, InstallServiceDiagnosis, PackageDatabaseLock,
// ToolchainTreePruner, and end-to-end EnvironmentWorker harness.

func managedPackagesAndDebChecks() throws {
    let installed = DpkgStatusDatabase.parse("""
    Package: com.example.tweak
    Status: install ok installed
    Version: 1.0

    Package: bash
    Status: install ok installed
    Priority: required
    Version: 5.2

    Package: com.example.other
    Status: install ok installed
    Version: 2.0

    Package: com.example.gone
    Status: deinstall ok config-files
    Version: 1.0

    Package: com.example.essential
    Essential: yes
    Status: install ok installed
    Version: 1
    """)
    check(installed.count == 5 && installed["bash"]?.priority == "required" && installed["com.example.gone"]?.isInstalled == false, "dpkg status parses")

    for reserved in ["wiki.qaq.apelin", "wiki.qaq.apelin.dev.tweak", "wiki.qaq.irisin", "dpkg", "apt", "firmware", "gsc.ipad", "cy+cpu.arm64", "com.example.essential"] {
        expectError("install reserved \(reserved)", code: .denied) { try ManagedPackagePolicy.checkInstall(packageID: reserved, installed: installed, records: []) }
    }
    expectError("bad package ID", code: .badRequest) { try ManagedPackagePolicy.checkInstall(packageID: "Bad ID", installed: installed, records: []) }
    expectError("overwrite foreign package", code: .conflict) { try ManagedPackagePolicy.checkInstall(packageID: "com.example.other", installed: installed, records: []) }
    expectError("toolchain package from project", code: .denied) { try ManagedPackagePolicy.checkInstall(packageID: "wiki.qaq.apelin.toolchain.abc123", origin: .build, installed: [:], records: []) }
    let ours = record(package: "com.example.tweak", version: "1.0")
    try ManagedPackagePolicy.checkInstall(packageID: "com.example.new", installed: installed, records: [])
    try ManagedPackagePolicy.checkInstall(packageID: "com.example.gone", installed: installed, records: [])
    try ManagedPackagePolicy.checkInstall(packageID: "com.example.tweak", installed: installed, records: [ours])
    expectError("upgrade after outside replacement", code: .conflict) { try ManagedPackagePolicy.checkInstall(packageID: "com.example.tweak", installed: installed, records: [record(package: "com.example.tweak", version: "0.9")]) }

    try ManagedPackagePolicy.checkRemoval(ours, installed: installed, records: [ours])
    for (label, target, extra, code) in [
        ("no record", nil as InstallationRecord?, [InstallationRecord](), ApelinError.Code.notFound),
        ("outside replacement", record(package: "com.example.tweak", version: "0.9"), [], .conflict),
        ("no longer installed", record(package: "com.example.gone", version: "1.0"), [], .conflict),
        ("failed install", record(package: "com.example.tweak", version: "1.0", status: .failed), [], .denied),
        ("core package", record(package: "bash", version: "5.2"), [], .denied),
        ("superseded record", record(package: "com.example.tweak", version: "1.0", created: Date(timeIntervalSinceNow: -60)), [ours], .conflict),
    ] {
        expectError("remove \(label)", code: code) { try ManagedPackagePolicy.checkRemoval(target, installed: installed, records: (target.map { [$0] } ?? []) + extra) }
    }

    // DebControlPeek (gzip, non-ar, smoke fixture, relations, negative ustar sizes).
    let deb = scratchPath + "/peek.deb"; makeDeb(at: deb, package: "com.example.peek", version: "1.2-3")
    let fd = open(deb, O_RDONLY); let control = try DebControlPeek.read(descriptor: fd); close(fd)
    check(control == .init(packageID: "com.example.peek", version: "1.2-3", architecture: "iphoneos-arm64e"), "deb control reads from gzip member")

    write(scratchPath + "/not.deb", "hello")
    let notFD = open(scratchPath + "/not.deb", O_RDONLY); defer { close(notFD) }
    var refusedNonDeb = false
    do { _ = try DebControlPeek.read(descriptor: notFD) } catch DebControlPeek.Failure.notADebian { refusedNonDeb = true }
    check(refusedNonDeb, "non-ar rejected as notADebian")

    if let repo = ProcessInfo.processInfo.environment["APELIN_REPOSITORY"] {
        let fixture = open(repo + "/Documents/Console/fixtures/apelin-smoke_1.0_all.deb", O_RDONLY); defer { close(fixture) }
        check((try? DebControlPeek.read(descriptor: fixture)) == .init(packageID: "com.example.apelin-smoke", version: "1.0", architecture: "all"), "dpkg-deb smoke fixture reads")
    }

    let related = try DebControlPeek.parse("Package: com.example.related\nVersion: 2\nConflicts: com.example.old, com.example.Versioned (<< 2.0)\nBreaks: com.example.a | com.example.b:any (>= 1)\nReplaces: com.example.old,\n com.example.folded\nDescription: related\n Conflicts: com.example.not-a-field\n")
    check(related.packageID == "com.example.related" && related.version == "2" && related.conflicts == [.init(package: "com.example.old"), .init(package: "com.example.versioned", constraint: "<< 2.0")] && related.breaks == [.init(package: "com.example.a"), .init(package: "com.example.b", constraint: ">= 1")] && related.replaces.map(\.package) == ["com.example.old", "com.example.folded"], "relations parsed with folding and Description ignored")

    func tarHeader(name: String, size: String) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 1024); b.replaceSubrange(0 ..< name.utf8.count, with: name.utf8); b.replaceSubrange(124 ..< 124 + size.utf8.count, with: size.utf8); b[156] = UInt8(ascii: "0"); return b
    }
    func bounded(_ body: @escaping @Sendable () -> String?) -> (Bool, String?) {
        final class Box: @unchecked Sendable { let lock = NSLock(); var value: String? }
        let box = Box(); let done = DispatchSemaphore(value: 0)
        Thread { let v = body(); box.lock.withLock { box.value = v }; done.signal() }.start()
        return done.wait(timeout: .now() + 5) == .success ? (true, box.lock.withLock { box.value }) : (false, nil)
    }
    let backwards = tarHeader(name: "./x", size: "-2000"); let inverted = tarHeader(name: "./control", size: "-1")
    let negDeb = scratchPath + "/negative-size.deb"
    FileManager.default.createFile(atPath: negDeb, contents: arArchive([("debian-binary", Data("2.0\n".utf8)), ("control.tar", Data(backwards))]))
    let negFD = open(negDeb, O_RDONLY); defer { close(negFD) }
    let negOutcome = bounded {
        do { _ = try DebControlPeek.read(descriptor: negFD); return "read" }
        catch DebControlPeek.Failure.unreadable { return "unreadable" }
        catch { return "\(error)" }
    }
    check(bounded { DebControlPeek.controlFile(inTar: backwards) } == (true, nil) && bounded { DebControlPeek.controlFile(inTar: inverted) } == (true, nil) && negOutcome == (true, "unreadable"), "negative ustar sizes neither loop nor trap")
}

func installBridgeAndConflictsChecks() async throws {
    // MARK: InstallBridge against FakeIrisin

    do {
        let base = scratchPath + "/install"; let data = base + "/home/Documents/wiki.qaq.apelin"; let state = URL(fileURLWithPath: base + "/state")
        try FileManager.default.createDirectory(atPath: data + "/Projects/Hello/.build", withIntermediateDirectories: true)
        let deb = data + "/Projects/Hello/.build/hello.deb"; makeDeb(at: deb, package: "com.example.hello", version: "1.0")
        let digest = sha256(deb)

        let irisin = FakeIrisin(root: base); let registry = TaskRegistry(directory: state.appendingPathComponent("tasks")); await registry.load()
        let artifacts = ArtifactRegistry(file: state.appendingPathComponent("artifacts.json"))
        let installations = InstallationStore(directory: state.appendingPathComponent("installations"))
        let approvals = ApprovalLedger(directory: state.appendingPathComponent("approvals"))
        let extra = ["com.example.foreign": InstalledPackage(packageID: "com.example.foreign", version: "1", status: "install ok installed", essential: false, priority: nil)]
        func bridge() -> InstallBridge {
            makeBridge(installRoot: base, dataFolder: data, state: state, service: irisin, registry: registry, artifacts: artifacts, installations: installations, packages: FakeDatabase(irisin: irisin, extra: extra), fileLists: FakeFileLists(irisin: irisin), approvals: approvals)
        }
        let install = bridge()
        func runInstall(_ id: String, _ d: String, caller: Caller) async throws -> TaskEventBatch {
            try await waitForEnd(registry, install.install(InstallPackageRequest(artifactID: id, digest: d), caller: caller))
        }
        func installResult(_ id: String, _ d: String, caller: Caller) async throws -> InstallResult? {
            try await runInstall(id, d, caller: caller).events.first { $0.kind == "result" }?.payload?.decode(InstallResult.self)
        }

        let packaging = "sha256:" + String(repeating: "d", count: 64)
        let buildTask = await registry.create(kind: .build, owner: .build, ownerKey: "b")
        let recorded = await artifacts.record(event: .object(["artifactID": .string("art-1"), "digest": .string(digest), "packageID": .string("com.example.hello"), "version": .string("1.0"), "path": .string(deb), "projectID": .string("p-1"), "packagingDigest": .string(packaging)]), buildID: buildTask.taskID)
        let missingArt = await artifacts.record(event: .object(["artifactID": .string("x")]), buildID: buildTask.taskID)
        check(recorded?.buildID == buildTask.taskID.rawValue && missingArt == nil, "artifact record validates path and digest")

        let foreign = data + "/foreign.deb"; makeDeb(at: foreign, package: "com.example.foreign", version: "2")
        let core = data + "/core.deb"; makeDeb(at: core, package: "wiki.qaq.irisin", version: "9")
        symlink(scratchPath + "/peek.deb", data + "/linked.deb")
        let artDir = data + "/Environment/Artifacts"; try FileManager.default.createDirectory(atPath: artDir, withIntermediateDirectories: true)
        makeDeb(at: artDir + "/toolchain-abc123.deb", package: "wiki.qaq.apelin.toolchain.abc123", version: "16.0+abc123")
        makeDeb(at: artDir + "/toolchain-evil.deb", package: "bash", version: "9")
        let tcDigest = sha256(artDir + "/toolchain-abc123.deb")
        let agent = Caller.worker(.agent, instance: "s"); let envCaller = Caller.worker(.environment, instance: nil)

        for (label, id, reqDigest, caller, code) in [
            ("wrong digest", "art-1", String(repeating: "e", count: 64), Caller.app, ApelinError.Code?.some(.conflict)),
            ("unknown artifact", "nope", digest, .app, .notFound),
            ("agent file install", "file:Projects/Hello/.build/hello.deb", digest, agent, .denied),
            ("agent unapproved packaging", "art-1", "sha256:" + digest, agent, .denied),
            ("build worker install", "art-1", digest, .worker(.build, instance: "b"), .denied),
            ("overwrite foreign", "file:foreign.deb", sha256(foreign), .app, .conflict),
            ("install core irisin", "file:core.deb", sha256(core), .app, .denied),
            ("symlink out of data folder", "file:linked.deb", sha256(scratchPath + "/peek.deb"), .app, nil),
            ("env installing build artifact", "art-1", digest, envCaller, .denied),
            ("agent installing toolchain", "toolchain-abc123", tcDigest, agent, .denied),
            ("toolchain mismatched package", "toolchain-evil", sha256(artDir + "/toolchain-evil.deb"), envCaller, .conflict),
        ] {
            await expectErrorAsync(label, code: code) { _ = try await install.install(InstallPackageRequest(artifactID: id, digest: reqDigest), caller: caller) }
        }

        // Approved agent install.
        try await approvals.recordApproval(packaging, kind: .packaging, project: "p-1")
        let batch = try await runInstall("art-1", "sha256:" + digest, caller: agent)
        let result = try batch.events.first { $0.kind == "result" }?.payload?.decode(InstallResult.self)
        let stored = await installations.record(result?.installationID ?? "")
        check(batch.state == .succeeded && batch.events.filter { $0.kind == "irisin" }.compactMap { $0.payload?["seq"]?.doubleValue } == [1, 2, 3, 4, 5] && result?.packageID == "com.example.hello" && result?.projectID == "p-1" && result?.artifactDigest == digest && stored?.status == .installed && stored?.receipt?.state == "succeeded" && stored?.transactionID == result?.transactionID && stored.map { UUID(uuidString: $0.transactionID) != nil && $0.transactionID == $0.transactionID.lowercased() } == true && ((try? FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("staging").path))?.isEmpty ?? true), "approved agent install relays 1..5, records receipt & cleans staging")

        // Agent removal approval flow & toolchain install/remove.
        let installationID = result!.installationID
        await expectErrorAsync("unapproved agent removal", code: .denied) { _ = try await install.remove(RemovePackageRequest(installationID: installationID), caller: agent) }
        await expectErrorAsync("env removing project pkg", code: .denied) { _ = try await install.remove(RemovePackageRequest(installationID: installationID), caller: envCaller) }
        let remSess = await AgentSessionTable.Entry(sessionID: "s", task: registry.create(kind: .agent, owner: .agent, ownerKey: "s"), project: ResolvedProject(id: "p-1", name: "Hello", path: data + "/Projects/Hello"), mode: .confirm, createdAt: Date())
        await AgentSessionTable.shared.add(remSess)
        await registry.append(remSess.task.taskID, kind: "approvalRequested", payload: .object(["approvalID": .string("rem-h"), "tool": .string("apelin_package_remove"), "arguments": .string(#"{"installation_id":"\#(installationID)"}"#), "detail": .object(["packageRemoval": .object(["installationID": .string(installationID)])])]))
        _ = try await AgentApprovals.relay(AgentApproveRequest(sessionID: "s", approvalID: "rem-h", decision: .approve), registry: registry, ledger: approvals, forward: { true }, accepted: { $0 })
        let removed = try await waitForEnd(registry, install.remove(RemovePackageRequest(installationID: installationID), caller: agent))
        let (remLeft, afterRem) = await (approvals.takeRemoval(installationID: installationID, session: "s"), installations.record(installationID))
        check(removed.state == .succeeded && removed.events.contains { $0.kind == "removed" } && !remLeft && afterRem?.status == .removed, "approved agent removal spends approval & marks removed")
        await expectErrorAsync("removing twice", code: .denied) { _ = try await install.remove(RemovePackageRequest(installationID: installationID), caller: .app) }

        let tcBatch = try await runInstall("toolchain-abc123", tcDigest, caller: envCaller)
        let tcResult = try tcBatch.events.first { $0.kind == "result" }?.payload?.decode(InstallResult.self)
        let tcRemoved = try await waitForEnd(registry, install.remove(RemovePackageRequest(installationID: tcResult!.installationID), caller: envCaller))
        check(tcBatch.state == .succeeded && tcResult?.packageID == "wiki.qaq.apelin.toolchain.abc123" && tcRemoved.state == .succeeded, "environment worker installs and removes toolchain")

        // Resume after crash: submitted follows without resubmit; staged resubmits same txn ID (dup).
        let resumeDeb = data + "/resume.deb"; makeDeb(at: resumeDeb, package: "com.example.resume", version: "1")
        let resumeID = try await installResult("file:resume.deb", sha256(resumeDeb), caller: .app)!.installationID
        try await installations.update(resumeID) { $0.status = .submitted; $0.followedSeq = 0 }
        let c1 = await registry.create(kind: .install, owner: nil); await registry.setResume(c1.taskID, .object(["installationID": .string(resumeID)]))
        let subsBefore = irisin.lock.withLock { irisin.submissions }
        let picked = await bridge().resume(registry.record(c1.taskID)!)
        let res1 = try await waitForEnd(registry, c1)
        check(picked && res1.state == .succeeded && irisin.lock.withLock { irisin.submissions } == subsBefore, "submitted install resumes by following")

        try await installations.update(resumeID) { $0.status = .staged; $0.followedSeq = 0 }
        try? FileManager.default.createDirectory(at: state.appendingPathComponent("staging"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: resumeDeb, toPath: state.appendingPathComponent("staging/\(resumeID).deb").path)
        let c2 = await registry.create(kind: .install, owner: nil); await registry.setResume(c2.taskID, .object(["installationID": .string(resumeID)]))
        let dupsBefore = irisin.lock.withLock { irisin.duplicates }
        _ = await bridge().resume(registry.record(c2.taskID)!)
        let res2 = try await waitForEnd(registry, c2)
        check(res2.state == .succeeded && irisin.lock.withLock { irisin.duplicates } == dupsBefore + 1, "staged install resubmits under same txn ID (dup)")

        // Installation list, filters, removability, failed & lost (#45) handling.
        let lister = Caller.worker(.agent, instance: "lister"); await approvals.setMode(.relaxed, session: "lister")
        let older = try await installResult("art-1", digest, caller: .app); let newer = try await installResult("art-1", digest, caller: .app)
        let hello = try await install.list(InstallationListRequest(packageID: "com.example.hello"), caller: lister)
        check(hello.installations.map(\.installationID) == [newer?.installationID ?? "-"] && hello.installations.first.map { $0.removable && $0.reason == nil && $0.projectID == "p-1" && $0.buildID == buildTask.taskID.rawValue && $0.version == "1.0" } == true, "duplicate installs list newest removable row")
        do { _ = try await install.remove(RemovePackageRequest(installationID: older?.installationID ?? "-"), caller: .app); check(false, "superseded refused") }
        catch let e as ApelinError { check(e.code == .conflict && e.message.contains(newer?.installationID ?? "-"), "superseded removal names newer ID") }

        let allListed = try await install.list(InstallationListRequest(), caller: lister)
        let fileForApp = try await install.list(InstallationListRequest(packageID: "com.example.resume"), caller: .app)
        let byProj = try await install.list(InstallationListRequest(projectID: "p-1"), caller: lister)
        let otherProj = try await install.list(InstallationListRequest(projectID: "p-2"), caller: lister)
        check(allListed.installations.map(\.packageID) == ["com.example.hello", "com.example.resume"] && allListed.installations.first { $0.packageID == "com.example.resume" }.map { !$0.removable && ($0.reason ?? "").contains("from a file") } == true && fileForApp.installations.first?.removable == true && byProj.installations.map(\.packageID) == ["com.example.hello"] && otherProj.installations.isEmpty, "list order, project filter and file removability")
        await expectErrorAsync("agent removing file install", code: .denied) { _ = try await install.remove(RemovePackageRequest(installationID: resumeID), caller: lister) }

        irisin.lock.withLock { irisin.installedVersions["com.example.hello"] = "2.0" }
        let replaced = try await install.list(InstallationListRequest(packageID: "com.example.hello"), caller: lister)
        irisin.lock.withLock { irisin.installedVersions["com.example.hello"] = "1.0" }
        try await installations.update(newer?.installationID ?? "-") { $0.status = .removing }
        let removing = try await install.list(InstallationListRequest(packageID: "com.example.hello"), caller: lister)
        try await installations.update(newer?.installationID ?? "-") { $0.status = .installed }
        check(replaced.installations.first.map { !$0.removable && ($0.reason ?? "").contains("now version 2.0") } == true && removing.installations.map(\.installationID) == [newer?.installationID ?? "-"] && removing.installations.first?.removable == false, "externally replaced and removing packages marked unremovable")

        let failing = data + "/failing.deb"; makeDeb(at: failing, package: "com.example.failing", version: "1")
        irisin.lock.withLock { irisin.failNext = true }
        let failState = try await runInstall("file:failing.deb", sha256(failing), caller: .app).state
        irisin.lock.withLock { irisin.installedVersions["com.example.failing"] = "1" }
        let failListed = try await install.list(InstallationListRequest(packageID: "com.example.failing"), caller: .app)
        irisin.lock.withLock { irisin.installedVersions["com.example.failing"] = nil }
        check(failState == .failed && failListed.installations.isEmpty, "failed install is never listed")

        // Issue #45: lost install confirmed by fresh dpkg list vs stale list vs absent.
        let lostDeb = data + "/lost.deb"; makeDeb(at: lostDeb, package: "com.example.lost", version: "2")
        irisin.lock.withLock { irisin.loseNext = .installed }
        let landed = try await runInstall("file:lost.deb", sha256(lostDeb), caller: .app)
        let landedList = try await install.list(InstallationListRequest(packageID: "com.example.lost"), caller: .app)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        irisin.lock.withLock { irisin.listWritten["com.example.lost"] = Date(timeIntervalSinceNow: -60); irisin.loseNext = .notInstalled }
        let stale = try await runInstall("file:lost.deb", sha256(lostDeb), caller: .app)
        let goneDeb = data + "/gone.deb"; makeDeb(at: goneDeb, package: "com.example.gone", version: "1")
        irisin.lock.withLock { irisin.loseNext = .notInstalled }
        let goneState = try await runInstall("file:gone.deb", sha256(goneDeb), caller: .app).state
        check(landed.state == .succeeded && landed.events.contains { $0.kind == "stage" && $0.payload?["stage"]?.stringValue == "confirmed" } && landedList.installations.first.map { $0.version == "2" && $0.removable } == true && stale.state == .failed && stale.events.last?.payload?["message"]?.stringValue == "Irisin ended the installation as interrupted, exit status 0 without saying why, and com.example.lost 2 is not installed. Try again." && goneState == .failed, "lost installs confirmed only by fresh dpkg list")

        let tc = try await installResult("toolchain-abc123", tcDigest, caller: envCaller)
        let tcAgent = try await install.list(InstallationListRequest(packageID: "wiki.qaq.apelin.toolchain.abc123"), caller: lister)
        let tcApp = try await install.list(InstallationListRequest(packageID: "wiki.qaq.apelin.toolchain.abc123"), caller: .app)
        check(tcAgent.installations.first.map { !$0.removable && ($0.reason ?? "").contains("Settings") } == true && tcApp.installations.first?.removable == true, "agent cannot remove toolchain; app can")
        await expectErrorAsync("agent removing toolchain", code: .denied) { _ = try await install.remove(RemovePackageRequest(installationID: tc?.installationID ?? "-"), caller: lister) }
        let remNewer = try await waitForEnd(registry, install.remove(RemovePackageRequest(installationID: newer?.installationID ?? "-"), caller: lister))
        let goneList = try await install.list(InstallationListRequest(packageID: "com.example.hello"), caller: lister)
        check(remNewer.state == .succeeded && goneList.installations.isEmpty, "removed package disappears from list")
    }

    // MARK: DpkgFileLists & InstallConflicts

    do {
        let root = scratchPath + "/dpkg-root"; let info = root + "/var/lib/dpkg/info"
        write(info + "/com.example.listed.list", "/.\n/Library\n/Library/Listed.dylib\n"); write(info + "/com.example.empty.list", "")
        symlink(info + "/com.example.listed.list", info + "/com.example.linked.list")
        let lists = DpkgFileLists(installRoot: root)
        try check(lists.files(of: "Com.Example.Listed") == ["/Library", "/Library/Listed.dylib"] && lists.files(of: "com.example.unlisted").isEmpty && lists.files(of: "com.example.empty").isEmpty, "DpkgFileLists reads case-insensitively and handles missing/empty")
        expectError("symlinked dpkg list", code: .unavailable) { _ = try lists.files(of: "com.example.linked") }

        let base = scratchPath + "/conflicts"; let data = base + "/home/Documents/wiki.qaq.apelin"; let state = URL(fileURLWithPath: base + "/state")
        try FileManager.default.createDirectory(atPath: data + "/Builds", withIntermediateDirectories: true)
        let irisin = FakeIrisin(root: base); let registry = TaskRegistry(directory: state.appendingPathComponent("tasks")); await registry.load()
        let artifacts = ArtifactRegistry(file: state.appendingPathComponent("artifacts.json"))
        let installations = InstallationStore(directory: state.appendingPathComponent("installations"))
        let dylib = "/Library/MobileSubstrate/DynamicLibraries/DockFlip.dylib"; let foreignDylib = "/Library/MobileSubstrate/DynamicLibraries/Foreign.dylib"
        let renamed = record(package: "local.apelin.dockflip", version: "0.1"); try await installations.save(renamed)
        let installed = Dictionary(uniqueKeysWithValues: [("local.apelin.dockflip", "0.1"), ("com.example.foreign", "2.0"), ("local.apelin.old", "1.0"), ("local.apelin.versioned", "1.0"), ("local.apelin.taken", "1.0"), ("mobilesubstrate", "0.9")].map { ($0.0, InstalledPackage(packageID: $0.0, version: $0.1, status: "install ok installed", essential: false, priority: nil)) })
        let bridge = makeBridge(
            installRoot: base, dataFolder: data, state: state, service: irisin, registry: registry, artifacts: artifacts, installations: installations,
            packages: FakeDatabase(irisin: irisin, extra: installed),
            fileLists: FakeFileLists(lists: ["local.apelin.dockflip": ["/Library", dylib, "/Library/MobileSubstrate/DynamicLibraries/DockFlip.plist"], "com.example.foreign": [foreignDylib], "local.apelin.taken": ["/usr/lib/libtaken.dylib"], "mobilesubstrate": ["/usr/lib/libsubstrate.dylib"]]),
        )

        func refused(_ pkg: String, files: [String]?, fields: String = "", text: String) async throws -> ([InstallConflict], String) {
            let deb = data + "/Builds/\(pkg).deb"; makeDeb(at: deb, package: pkg, version: "1.0", fields: fields)
            let dig = sha256(deb); let build = await registry.create(kind: .build, owner: .build, ownerKey: "b")
            var evt: [String: JSONValue] = ["artifactID": .string(pkg), "digest": .string(dig), "packageID": .string(pkg), "version": .string("1.0"), "path": .string(deb), "projectID": .string("p-2")]
            if let files {
                evt["packageFiles"] = .array(files.map(JSONValue.string))
            }
            await artifacts.record(event: .object(evt), buildID: build.taskID)
            irisin.lock.withLock { irisin.failNext = true; irisin.failNextText = text }
            let batch = try await waitForEnd(registry, bridge.install(InstallPackageRequest(artifactID: pkg, digest: dig), caller: .app))
            check(batch.state == .failed, "\(pkg): refused install fails")
            var cs: [InstallConflict] = []
            for e in batch.events where e.kind == "conflict" {
                try cs.append(e.payload!.decode(InstallConflict.self))
            }
            return (cs, batch.events.last?.payload?["message"]?.stringValue ?? "")
        }

        let owned = "\(dylib) is owned by local.apelin.dockflip; Replaces is required"
        let (rC, rM) = try await refused("local.apelin.flipdock", files: [dylib], text: owned)
        let conflicting = "Conflicting final packages: local.apelin.newer, local.apelin.old"
        let (dC, dM) = try await refused("local.apelin.newer", files: ["/usr/lib/libtaken.dylib"], fields: "Conflicts: local.apelin.old, local.apelin.versioned (<< 0.5)\nBreaks: local.apelin.absent | local.apelin.old\nReplaces: local.apelin.taken\n", text: conflicting)
        let (fC, fM) = try await refused("local.apelin.copy", files: [foreignDylib], text: "\(foreignDylib) is owned by com.example.foreign; Replaces is required")
        let (_, cM) = try await refused("local.apelin.shim", files: ["/usr/lib/libsubstrate.dylib"], text: "owned")
        let (uC, uM) = try await refused("local.apelin.dockflip", files: [dylib], text: "the preinst failed")
        let (oC, oM) = try await refused("local.apelin.plain", files: nil, text: owned)
        check(rC == [InstallConflict(relation: .file, file: dylib, packageID: "local.apelin.dockflip", version: "0.1", installationID: renamed.installationID, projectID: "p")] && rM == "\(dylib) already belongs to local.apelin.dockflip 0.1, which Apelin installed (installation \(renamed.installationID)). Remove that installation first, then install again. Irisin reported: \(owned)", "renamed Apelin-installed conflict named")
        check(dC.map(\.relation) == [.conflicts, .breaks] && dC.allSatisfy { $0.packageID == "local.apelin.old" && $0.installationID == nil } && dM == "This package's Conflicts names local.apelin.old 1.0, which is installed. The installer does not remove it: remove it with your preferred package manager first, then install again. Irisin reported: \(conflicting)", "Conflicts/Breaks reported and Replaces ignored")
        check(fC == [InstallConflict(relation: .file, file: foreignDylib, packageID: "com.example.foreign", version: "2.0")] && fM.hasPrefix("\(foreignDylib) already belongs to com.example.foreign 2.0, which Apelin did not install. Remove it with your preferred package manager first, then install again. Add com.example.foreign to this package's Replaces only if") && cM.hasPrefix("/usr/lib/libsubstrate.dylib already belongs to mobilesubstrate 0.9, a protected system package. Leave that file out of this package") && uC.isEmpty && uM == "the preinst failed" && oC.isEmpty && oM == owned, "foreign/protected/self-upgrade/unlisted conflict messages")
    }
}

func installServiceDiagnosisChecks() async throws {
    for (v, expected): (String, Bool?) in [("4.7.3", true), ("5.1.8", true), ("4.10.0", true), ("4.7.3-1", true), ("4.7.3.1", true), ("1:0.1", true), ("4.7.2", false), ("4.7", false), ("4", false), ("0:4.7.2", false), ("4.7.3~beta1", nil), ("", nil), ("4..7", nil), ("x:4.7.3", nil)] {
        check(InstallServiceRequirement.meetsMinimum(v) == expected, "Irisin version \(v.debugDescription)")
    }

    let base = scratchPath + "/install-service"; let root = base + "/root"; let libexec = root + "/usr/libexec"
    let daemons = root + "/Library/LaunchDaemons"; let own = libexec + "/apelind"
    write(own, "#!/bin/sh\n", mode: 0o755); write(libexec + "/irisind", "", mode: 0o755); write(daemons + "/wiki.qaq.irisind.plist", "<plist/>\n")
    for f in [root, root + "/usr", libexec, root + "/Library", daemons] {
        chmod(f, 0o755)
    }
    let me = getuid(); let allEnt = Set(InstallServiceRequirement.clientEntitlements)
    func diagnosis(entitled: Set<String> = allEnt) -> InstallServiceDiagnosis {
        var d = InstallServiceDiagnosis(installRoot: root, ownExecutable: { canonicalPath(own) }, hasEntitlement: { entitled.contains($0) }); d.trustedOwners = [me]; return d
    }
    let current = StaticDatabase.irisin("5.1.8")

    for (label, code, db, ents, expected): (String, InstallServiceError.Code, StaticDatabase, Set<String>, InstallServiceProblem) in [
        ("not installed", .unavailable, StaticDatabase(packages: [:]), allEnt, .notInstalled),
        ("config-files", .interrupted, .irisin("5.1.8", status: "deinstall ok config-files"), allEnt, .notInstalled),
        ("half-configured", .interrupted, .irisin("5.1.8", status: "install ok half-configured"), allEnt, .unfinished(state: "half-configured")),
        ("too old", .interrupted, .irisin("4.7.2"), allEnt, .tooOld(version: "4.7.2")),
        ("triggers-pending", .unavailable, .irisin("5.1.8", status: "install ok triggers-pending"), allEnt, .notLoaded),
        ("tilde version", .unavailable, .irisin("4.7.3~beta1"), allEnt, .notLoaded),
        ("unavailable", .unavailable, current, allEnt, .notLoaded), ("noAnswer", .noAnswer, current, allEnt, .noAnswer),
        ("refused", .interrupted, current, allEnt, .refused), ("unreadable db", .interrupted, StaticDatabase(packages: nil), allEnt, .unknown),
        ("missing entitlement", .interrupted, current, allEnt.subtracting(["wiki.qaq.irisin.client"]), .missingEntitlement("wiki.qaq.irisin.client")),
        ("unavailable skips entitlements", .unavailable, current, [], .notLoaded),
    ] {
        check(diagnosis(entitled: ents).problem(after: code, packages: db) == expected, "diagnosis \(label)")
    }

    let plist = daemons + "/wiki.qaq.irisind.plist"
    rename(plist, plist + ".gone"); check(diagnosis().problem(after: .unavailable, packages: current) == .missing(path: plist), "missing plist"); rename(plist + ".gone", plist)
    unlink(libexec + "/irisind"); symlink(libexec + "/nowhere", libexec + "/irisind")
    check(diagnosis().problem(after: .interrupted, packages: current) == .missing(path: libexec + "/irisind"), "dangling irisind")
    unlink(libexec + "/irisind"); write(libexec + "/irisind", "", mode: 0o755)

    let cRoot = canonicalPath(root) ?? root; let cLibexec = cRoot + "/usr/libexec"
    check(diagnosis().admissionRefusal() == nil, "clean tree admitted")
    for (target, mode, expected) in [
        (libexec, mode_t(0o775), InstallServiceProblem.untrustedFolder(path: cLibexec, owner: me, mode: 0o775)),
        (root, mode_t(0o777), .untrustedFolder(path: cRoot, owner: me, mode: 0o777)),
        (own, mode_t(0o775), .untrustedExecutable(path: cLibexec + "/apelind", owner: me, mode: 0o775)),
        (own, mode_t(0o644), .untrustedExecutable(path: cLibexec + "/apelind", owner: me, mode: 0o644)),
    ] {
        chmod(target, mode); check(diagnosis().admissionRefusal() == expected, "admission refuses \(String(mode, radix: 8))"); chmod(target, 0o755)
    }
    if me != 0 {
        var rootOnly = diagnosis(); rootOnly.trustedOwners = [0]
        check(rootOnly.admissionRefusal() == .untrustedExecutable(path: cLibexec + "/apelind", owner: me, mode: 0o755), "non-root executable refused")
    }
    let outside = base + "/elsewhere/apelind"; write(outside, "", mode: 0o755)
    check(InstallServiceDiagnosis(installRoot: root, ownExecutable: { canonicalPath(outside) }, hasEntitlement: { _ in true }, trustedOwners: [me]).admissionRefusal() == nil, "executable outside root skips folder rule")

    let allProblems: [InstallServiceProblem] = [.notInstalled, .unfinished(state: "half-configured"), .tooOld(version: "4.7.2"), .missing(path: "/var/jb/usr/libexec/irisind"), .notLoaded, .noAnswer, .untrustedFolder(path: "/var/jb/usr/libexec", owner: 501, mode: 0o775), .untrustedExecutable(path: "/var/jb/usr/libexec/apelind", owner: 501, mode: 0o755), .missingEntitlement("platform-application"), .refused, .unknown]
    check(allProblems.allSatisfy { p in let m = p.message; return m.hasSuffix("try again.") && !m.contains("·") && ((p == .unknown) == m.contains("Make sure Irisin")) } && allProblems[6].message.contains("/var/jb/usr/libexec") && allProblems[6].message.contains("775"), "all problem messages formatted cleanly")

    // Through InstallBridge using unified FakeIrisin handshake modes.
    let state = URL(fileURLWithPath: base + "/state"); let registry = TaskRegistry(directory: state.appendingPathComponent("tasks")); await registry.load()
    let data = base + "/home/Documents/wiki.qaq.apelin"; try FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: true)
    func bridge(_ s: InstallService, packages: InstalledPackageSource = current, wait: TimeInterval = 5) -> InstallBridge {
        makeBridge(installRoot: root, dataFolder: data, state: state, service: s, registry: registry, packages: packages, grace: 0.2, handshakeWait: wait, diagnosis: diagnosis())
    }
    func refusal(_ b: InstallBridge) async -> ApelinError? {
        do { try await b.respring(); return nil } catch let e as ApelinError { return e } catch { return ApelinError(.internal, "\(error)") }
    }

    chmod(libexec, 0o775)
    let closing = FakeIrisin(root: root, handshake: .error(.interrupted)); let refused = await refusal(bridge(closing))
    chmod(libexec, 0o755)
    let old = await refusal(bridge(FakeIrisin(root: root, handshake: .error(.unavailable)), packages: StaticDatabase.irisin("4.7.2")))
    let silent = FakeIrisin(root: root, handshake: .hang); let t0 = Date()
    let unanswered = await refusal(bridge(silent, wait: 0.3))
    check(refused?.code == .unavailable && refused?.message == InstallServiceProblem.untrustedFolder(path: cLibexec, owner: me, mode: 0o775).message && closing.lock.withLock { closing.attempts } > 1 && old?.message == InstallServiceProblem.tooOld(version: "4.7.2").message && unanswered?.message == InstallServiceProblem.noAnswer.message && Date().timeIntervalSince(t0) < 5 && silent.lock.withLock { silent.resets } == 1, "bridge retries, diagnoses folder/version and resets hanging handshake")

    // PackageDatabaseLock
    let dbDir = root + "/Library/dpkg"; try FileManager.default.createDirectory(atPath: dbDir, withIntermediateDirectories: true)
    for f in ["lock-frontend", "lock", "status"] {
        write(dbDir + "/" + f, "")
    }
    try FileManager.default.createDirectory(atPath: root + "/var/lib", withIntermediateDirectories: true)
    symlink("../../Library/dpkg", root + "/var/lib/dpkg")
    check(PackageDatabaseLock.holders(installRoot: root).isEmpty && PackageDatabaseLock.sentence([]) == nil, "unlocked db reports no holder")

    let ready = base + "/locked"
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    holder.arguments = ["-e", "use Fcntl; open(my $f, '+<', $ARGV[0]) or die; my $l = pack('qqlss',0,0,0,F_WRLCK,0); fcntl($f, F_SETLK, $l) or die; open(my $r, '>', $ARGV[1]); close($r); sleep 60;", dbDir + "/lock-frontend", ready]
    let exited = DispatchSemaphore(value: 0)
    holder.terminationHandler = { _ in exited.signal() }
    try holder.run()
    var stopped = false
    func stopHolder() {
        guard !stopped else { return }
        stopped = true
        holder.terminate()
        _ = exited.wait(timeout: .now() + 5)
    }
    defer { stopHolder() }
    for _ in 0 ..< 250 where access(ready, F_OK) != 0 {
        usleep(20000)
    }
    let holders = PackageDatabaseLock.holders(installRoot: root); let busy = PackageDatabaseLock.sentence(holders) ?? ""
    check(holders.count == 1 && holders.first?.pid == holder.processIdentifier && holders.first?.name?.hasPrefix("perl") == true && busy.contains("(process \(holder.processIdentifier))") && PackageDatabaseLock.sentence([.init(pid: 7, name: "dpkg-fill"), .init(pid: 8, name: nil)]) == "The package database is in use by dpkg-fill (process 7) and process 8. Wait for them to finish, then try again.", "lock holder detected and formatted")

    let deb = data + "/locked.deb"; makeDeb(at: deb, package: "com.example.locked", version: "1.0")
    let irisin = FakeIrisin(root: root); let installing = bridge(irisin, packages: FakeDatabase(irisin: irisin))
    let fail1 = "Installation stopped: Failure(errno: 35)"; irisin.lock.withLock { irisin.failNext = true; irisin.failNextText = fail1 }
    let b1 = try await waitForEnd(registry, installing.install(InstallPackageRequest(artifactID: "file:locked.deb", digest: sha256(deb)), caller: .app))
    let fail2 = "Installation stopped at com.example.locked (configuring): exit status 1"; irisin.lock.withLock { irisin.failNext = true; irisin.failNextText = fail2; irisin.failNextPhase = "verifying" }
    let b2 = try await waitForEnd(registry, installing.install(InstallPackageRequest(artifactID: "file:locked.deb", digest: sha256(deb)), caller: .app))
    stopHolder()
    check(b1.state == .failed && b1.events.last?.payload?["message"]?.stringValue == "\(busy) Irisin reported: \(fail1)" && b2.events.last?.payload?["message"]?.stringValue == fail2 && PackageDatabaseLock.holders(installRoot: root).isEmpty, "preparing failure prepends holder; post-preparing omits; release clears")
}

func toolchainPruneChecks() async throws {
    let base = scratchPath + "/toolchain-prune"; let root = base + "/jbroot"
    let toolchains = ToolchainTreePruner.folder(installRoot: root); let outside = base + "/outside"; write(outside + "/kept", "kept\n")
    let folders = ["usr", "usr/bin", "usr/lib", "usr/lib/clang/27/include"]
    func makeSkeleton(_ parent: String, _ id: String, sub: [String] = folders) {
        for f in [""] + sub {
            let p = f.isEmpty ? "\(parent)/\(id)" : "\(parent)/\(id)/\(f)"
            try! FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true); symlink(outside, p + "/.jbroot")
        }
    }
    func hasLinks(_ id: String) -> Bool {
        ([""] + folders).allSatisfy { entryExists(toolchains + "/" + id + ($0.isEmpty ? "" : "/" + $0) + "/.jbroot") }
    }
    func isKept(_ o: ToolchainTreePruner.Outcome) -> Bool {
        if case .kept = o {
            return true
        }; return false
    }

    makeSkeleton(toolchains, "skeleton"); makeSkeleton(toolchains, "sibling")
    check(ToolchainTreePruner.prune(installRoot: root, id: "skeleton") == .pruned && !entryExists(toolchains + "/skeleton") && entryExists(toolchains) && entryExists(outside + "/kept") && hasLinks("sibling") && ToolchainTreePruner.prune(installRoot: root, id: "skeleton") == .absent, "prunes skeleton without touching sibling or target; absent returns .absent")

    makeSkeleton(toolchains, "with-file"); write(toolchains + "/with-file/usr/lib/clang/27/include/stddef.h", "//\n")
    makeSkeleton(toolchains, "with-link"); symlink("clang", toolchains + "/with-link/usr/bin/cc")
    makeSkeleton(toolchains, "file-link", sub: ["usr"]); unlink(toolchains + "/file-link/usr/.jbroot"); write(toolchains + "/file-link/usr/.jbroot", "file\n")
    makeSkeleton(base, "elsewhere", sub: ["usr"]); symlink(base + "/elsewhere", toolchains + "/linked")
    check(isKept(ToolchainTreePruner.prune(installRoot: root, id: "with-file")) && hasLinks("with-file") && isKept(ToolchainTreePruner.prune(installRoot: root, id: "with-link")) && hasLinks("with-link") && entryExists(toolchains + "/with-link/usr/bin/cc") && isKept(ToolchainTreePruner.prune(installRoot: root, id: "file-link")) && isKept(ToolchainTreePruner.prune(installRoot: root, id: "linked")) && entryExists(base + "/elsewhere/usr/.jbroot"), "non-empty/other-symlink/file-.jbroot/symlinked trees kept")

    let prefix = ManagedPackagePolicy.toolchainPrefix
    check(["..", ".", "", ".hidden", "a/b", "a\u{0}b", "UPPER"].allSatisfy { isKept(ToolchainTreePruner.prune(installRoot: root, id: $0)) } && entryExists(root + "/usr/lib/apelin") && entryExists(toolchains + "/sibling") && ToolchainTreePruner.toolchainID(packageID: prefix + "a1b2") == "a1b2" && ["com.example.hello", prefix, prefix + ".", prefix + "..", "wiki.qaq.apelin"].allSatisfy { ToolchainTreePruner.toolchainID(packageID: $0) == nil }, "invalid IDs and package names refused")

    let otherRoot = base + "/other-root"; try FileManager.default.createDirectory(atPath: otherRoot + "/usr/lib/apelin", withIntermediateDirectories: true)
    makeSkeleton(base + "/foreign", "skeleton", sub: ["usr"]); symlink(base + "/foreign", otherRoot + "/usr/lib/apelin/toolchains")
    check(isKept(ToolchainTreePruner.prune(installRoot: otherRoot, id: "skeleton")) && entryExists(base + "/foreign/skeleton/usr/.jbroot") && ToolchainTreePruner.toolchainIDs(installRoot: otherRoot).isEmpty, "symlinked toolchains dir outside root refused")

    let sweep = base + "/sweep"; let sweepTC = ToolchainTreePruner.folder(installRoot: sweep)
    write(sweep + "/var/lib/dpkg/status", "Package: \(prefix)installed\nStatus: install ok installed\nVersion: 1\n\nPackage: \(prefix)purged\nStatus: purge ok not-installed\n\nPackage: \(prefix)unpacking\nStatus: install ok half-installed\nVersion: 1\n\n")
    let names = ["installed", "purged", "unpacking", "gone", "submitted", "with-file"]
    for name in names {
        makeSkeleton(sweepTC, name, sub: ["usr", "usr/bin"])
    }
    makeSkeleton(sweepTC, ".hidden", sub: ["usr"]); write(sweepTC + "/with-file/usr/bin/clang", "")
    let state = URL(fileURLWithPath: base + "/sweep-state"); let installations = InstallationStore(directory: state.appendingPathComponent("installations"))
    try await installations.save(record(package: prefix + "submitted", version: "1", status: .submitted))
    let registry = TaskRegistry(directory: state.appendingPathComponent("tasks")); await registry.load()
    func sweepBridge(_ p: InstalledPackageSource) -> InstallBridge {
        makeBridge(installRoot: sweep, dataFolder: base, state: state, service: FakeIrisin(root: sweep), registry: registry, installations: installations, packages: p)
    }
    await sweepBridge(DpkgStatusDatabase(installRoot: base + "/no-dpkg")).pruneLeftoverToolchains()
    check(names.allSatisfy { entryExists(sweepTC + "/" + $0) }, "missing dpkg status prunes nothing")
    await sweepBridge(DpkgStatusDatabase(installRoot: sweep)).pruneLeftoverToolchains()
    check(names.filter { entryExists(sweepTC + "/" + $0) } == ["installed", "unpacking", "submitted", "with-file"] && entryExists(sweepTC + "/.hidden/.jbroot") && entryExists(outside + "/kept"), "sweep removes only purged/gone skeletons")
}

// MARK: - Toolchain setup end to end

private final class EnvironmentHarness: @unchecked Sendable {
    let channel: WorkerChannel; let pid: pid_t; let registry: TaskRegistry; let bridge: InstallBridge
    let caller = Caller.worker(.environment, instance: nil)
    private let eventContinuation: AsyncStream<(TaskID, String, JSONValue?)>.Continuation

    init(executable: String, assignment: WorkerAssignment, registry: TaskRegistry, bridge: InstallBridge) throws {
        self.registry = registry; self.bridge = bridge
        let (eventStream, eventContinuation) = AsyncStream<(TaskID, String, JSONValue?)>.makeStream()
        self.eventContinuation = eventContinuation
        let caller = caller
        Task {
            for await (taskID, kind, payload) in eventStream {
                guard let rec = await registry.record(taskID), case let .worker(role, key) = caller, rec.owner == role, rec.ownerKey == key else { continue }
                await registry.append(taskID, kind: kind, payload: payload)
            }
        }
        let (local, remote) = try WorkerChannel.makePair(); defer { close(remote) }
        var actions: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, remote, 3)
        var spawned: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), strdup("worker"), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { (argv + envp).forEach { free($0) } }
        let st = posix_spawn(&spawned, executable, &actions, nil, argv, envp)
        guard st == 0 else { throw ApelinError(.unavailable, "spawn harness: \(String(cString: strerror(st)))") }
        pid = spawned; channel = WorkerChannel(adopting: local)

        let ready = DispatchSemaphore(value: 0)
        channel.onControl {
            if $0.header.name == WorkerControl.ready {
                ready.signal()
            }
        }
        channel.onRequest { [self] req in await serve(req) }
        channel.onEvent { [eventContinuation] frame in
            guard let taskID = frame.header.taskID, let kind = frame.header.name else { return }
            let payload = frame.body.isEmpty ? nil : try? JSONCoding.decode(JSONValue.self, from: frame.body)
            eventContinuation.yield((taskID, kind, payload))
        }
        channel.start()
        try channel.sendControl(WorkerControl.assign, body: assignment)
        guard ready.wait(timeout: .now() + 10) == .success else { throw ApelinError(.unavailable, "harness did not answer assignment") }
    }

    private func serve(_ req: ChannelRequest) async -> (WireReply, [OwnedDescriptor]) {
        let id = req.request.requestID
        guard CallerPolicy.allows(caller, req.request.operation) else { return (.failure(id, ApelinError(.denied, "denied")), []) }
        do {
            switch req.request.operation {
            case .installPackage: return try await (.success(id, bridge.install(req.request.decode(InstallPackageRequest.self), caller: caller)), [])
            case .removePackage: return try await (.success(id, bridge.remove(req.request.decode(RemovePackageRequest.self), caller: caller)), [])
            case .buildAttach:
                let a = try req.request.decode(BuildAttachRequest.self)
                return try await (.success(id, registry.attach(a.taskID, as: .buildAttach, afterSeq: a.afterSeq, waitMilliseconds: a.waitMilliseconds)), [])
            default: return (.failure(id, .unimplemented(req.request.operation)), [])
            }
        } catch let e as ApelinError { return (.failure(id, e), []) }
        catch { return (.failure(id, ApelinError(.internal, "\(error)")), []) }
    }

    func start(_ req: some OperationRequest) async throws -> TaskHandle {
        let handle = await registry.create(kind: .environment, owner: .environment)
        let (reply, _) = try await channel.call(WireRequest(req), taskID: handle.taskID)
        if case let .failure(e) = reply.result {
            await registry.finish(handle.taskID, .failed, message: e.description); throw e
        }
        return handle
    }

    func ask<R: OperationRequest>(_ req: R) async throws -> R.Response {
        try await JSONCoding.decode(R.Response.self, from: channel.call(WireRequest(req)).0.result.get())
    }

    func end(_ handle: TaskHandle, seconds: Double = 60) async throws -> TaskEventBatch {
        let deadline = Date().addingTimeInterval(seconds)
        var batch = try await registry.attach(handle.taskID, as: .environmentAttach, afterSeq: .start, waitMilliseconds: 0)
        while !batch.finished, Date() < deadline {
            batch = try await registry.attach(handle.taskID, as: .environmentAttach, afterSeq: .start, waitMilliseconds: 500)
        }
        return batch
    }

    func stop() {
        eventContinuation.finish(); channel.close(); var status: Int32 = 0; waitpid(pid, &status, 0)
    }
}

func toolchainEndToEnd(harness: String) async throws {
    let fm = FileManager.default
    let base = scratchPath + "/toolchain-e2e"; let installRoot = base + "/jbroot"; let home = installRoot + "/var/mobile"
    let data = DataFolder(home: home); let state = URL(fileURLWithPath: base + "/state")
    try fm.createDirectory(at: data.root, withIntermediateDirectories: true); try fm.createDirectory(at: state, withIntermediateDirectories: true)

    let irisin = FakeIrisin(root: installRoot)
    irisin.onInstall = { fd in
        let copy = base + "/submitted-\(UUID().uuidString).deb"; defer { unlink(copy) }
        let out = open(copy, O_WRONLY | O_CREAT | O_EXCL, 0o600); defer { close(out) }
        var buf = [UInt8](repeating: 0, count: 1 << 16); var off: off_t = 0
        while true {
            let n = pread(fd, &buf, buf.count, off); guard n > 0 else { break }; _ = buf.withUnsafeBytes { Darwin.write(out, $0.baseAddress, n) }; off += off_t(n)
        }
        guard try runProcess(harness, ["unpack", copy, installRoot]).status == 0 else { throw ApelinError(.internal, "unpack failed") }
    }
    irisin.onRemove = { packageID in
        let tree = installRoot + "/usr/lib/apelin/toolchains/" + packageID.dropFirst(ManagedPackagePolicy.toolchainPrefix.count)
        var folders = [tree]
        for case let entry as String in fm.enumerator(atPath: tree)?.allObjects ?? [] {
            var st = stat(); guard lstat(tree + "/" + entry, &st) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFDIR {
                folders.append(tree + "/" + entry)
            } else {
                unlink(tree + "/" + entry)
            }
        }
        for folder in folders {
            symlink(installRoot, folder + "/.jbroot")
        }
    }

    let registry = TaskRegistry(directory: state.appendingPathComponent("tasks")); await registry.load()
    let installations = InstallationStore(directory: state.appendingPathComponent("installations"))
    let bridge = makeBridge(installRoot: installRoot, dataFolder: data.root.path, state: state, service: irisin, registry: registry, installations: installations, packages: FakeDatabase(irisin: irisin), fileLists: DpkgFileLists(installRoot: installRoot))
    let worker = try EnvironmentHarness(executable: harness, assignment: WorkerAssignment(role: .environment, installRoot: installRoot, home: home), registry: registry, bridge: bridge)
    defer { worker.stop() }

    let sdk = data.root.appendingPathComponent("inbox/iPhoneOS.sdk"); let fwk = sdk.appendingPathComponent("System/Library/Frameworks/Foundation.framework")
    try fm.createDirectory(at: fwk.appendingPathComponent("Headers"), withIntermediateDirectories: true)
    write(sdk.appendingPathComponent("SDKSettings.json").path, #"{"CanonicalName":"iphoneos99.0","Version":"99.0","DisplayName":"iOS 99.0"}"#)
    write(fwk.appendingPathComponent("Foundation.tbd").path, "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64e-ios ]\ninstall-name: '/System/Library/Frameworks/Foundation.framework/Foundation'\n...\n")
    write(fwk.appendingPathComponent("Headers/Foundation.h").path, "// Foundation\n")
    let imported = try await worker.end(worker.start(SDKImportRequest(source: .inbox(path: "iPhoneOS.sdk"))))
    check(imported.state == .succeeded, "e2e: SDK imports")

    let tcID = "a1b2c3d4e5f60718293a4b5c"; let pkgID = ManagedPackagePolicy.toolchainPrefix + tcID
    let installed = installRoot + "/usr/lib/apelin/toolchains/" + tcID; let envDir = data.environment
    let req = ToolchainSetupRequest(source: .appleCatalog(productID: nil), components: [.c])

    write(envDir.appendingPathComponent("harness-fail-self-test").path, "")
    let failed = try await worker.end(worker.start(req))
    let rolledBack = await installations.all(); let afterFail = try await worker.ask(ToolchainStatusRequest())
    let job = ((try? fm.contentsOfDirectory(atPath: envDir.path + "/Toolchains/jobs")) ?? []).first.flatMap { try? JSONCoding.decode(JSONValue.self, from: Data(contentsOf: envDir.appendingPathComponent("Toolchains/jobs/\($0)/job.json"))) }
    check(failed.state == .failed && (failed.events.last?.payload?["message"]?.stringValue ?? "").contains("C self-test") && rolledBack.count == 1 && rolledBack.first?.origin == .environment && rolledBack.first?.status == .removed && !fm.fileExists(atPath: installed) && afterFail.toolchains.isEmpty && job?["failure"]?.stringValue != nil && job?["installationID"] == nil, "e2e: failed self-test rolls back and keeps retry job")

    unlink(envDir.appendingPathComponent("harness-fail-self-test").path)
    let ok = try await worker.end(worker.start(req))
    let stages = ok.events.filter { $0.kind == "stage" }.compactMap { $0.payload?["stage"]?.stringValue }
    let rec = try ok.events.last { $0.kind == "result" }?.payload?["toolchain"]?.decode(ToolchainRecord.self)
    let ours = await installations.all().filter { $0.status == .installed }
    let manifest = (try? Data(contentsOf: URL(fileURLWithPath: installed + "/manifest.json"))).flatMap { try? JSONCoding.decode(JSONValue.self, from: $0) }
    var digest = SHA256()
    if case let .object(files)? = manifest?["files"] {
        for (p, v) in files.sorted(by: { $0.key < $1.key }) {
            digest.update(data: Data("\(p) \(v.stringValue ?? "")\n".utf8))
        }
    }
    func mode(_ p: String) -> mode_t {
        var st = stat(); return stat(p, &st) == 0 ? st.st_mode & 0o7777 : 0
    }
    check(ok.state == .succeeded && stages.suffix(4) == ["packaging", "installing", "validating", "ready"] && ok.events.contains { $0.kind == "resumed" } && ok.events.contains { $0.kind == "install.irisin" } && ours.count == 1 && ours.first?.packageID == pkgID && ours.first?.artifactID == "toolchain-" + tcID && ours.first?.origin == .environment && rec?.installationID == ours.first?.installationID && rec?.path == CanonicalPath.resolve(installed) && rec?.packageID == pkgID && rec?.components == [ToolchainComponent(kind: .c, selfCheckPassed: true)] && rec?.selfTests?.count == 3 && rec?.selfTests?.allSatisfy(\.passed) == true && rec?.contentDigest == digest.finalize().map { String(format: "%02x", $0) }.joined(), "e2e: resumed setup succeeds, validates, and registers")
    check(mode(installed + "/usr/bin/clang") == 0o755 && mode(installed + "/usr/lib/clang/27/include/stddef.h") == 0o644 && mode(installed + "/usr/bin") == 0o755 && (try? fm.destinationOfSymbolicLink(atPath: installed + "/usr/bin/cc")) == "clang" && ((try? fm.contentsOfDirectory(atPath: envDir.path + "/Artifacts")) ?? []).isEmpty && ((try? fm.contentsOfDirectory(atPath: envDir.path + "/Toolchains/jobs")) ?? []).isEmpty, "e2e: modes, symlinks and artifact/job cleanup verified")

    let again = try await worker.end(worker.start(req))
    let installsAfter = await installations.all().count
    let removal = try await worker.end(worker.start(ToolchainRemoveRequest(id: tcID)))
    let removedRec = await installations.record(rec?.installationID ?? "")
    let afterRemoval = try await worker.ask(ToolchainStatusRequest())
    check(again.state == .succeeded && installsAfter == rolledBack.count + 1 && removal.state == .succeeded && removedRec?.status == .removed && !fm.fileExists(atPath: installed) && fm.fileExists(atPath: installRoot + "/usr/lib/apelin/toolchains") && removal.events.contains { $0.kind == "install.log" && $0.payload?["line"]?.stringValue?.hasPrefix("Removed the empty folders") == true } && afterRemoval.toolchains.isEmpty && afterRemoval.defaultID == nil, "e2e: second setup idempotent; toolchainRemove prunes and clears registry")
}
