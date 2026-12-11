import ApelinCore
import ApelinDebArchive
@testable import ApelinEnvironment
import ApelinProject
@testable import ApelinProtocol
import ApelinToolchain
import Foundation
import XCTest

// MARK: - Fakes

struct FakeBackend: ToolchainBackend {
    var failPrepare = false, failSelfTest = false
    var onSelfTest: (@Sendable () -> Void)?
    var products: [ToolchainProduct]?
    var onSDK: (@Sendable (URL) -> Void)?
    var swiftResults = ["Swift", "Swift dylib", "Swift async"].map { ToolchainSelfTestResult(language: $0, architecture: "arm64e", passed: true) }
    var retargetScheme: Int?

    static let id = "0123456789abcdef01234567"
    static let newest = ToolchainProduct(productID: "001-00002", version: "27.0", url: "https://example.invalid/27.pkg", size: 1)
    static let tool = Data("#!/bin/sh\necho apelin-ok\n".utf8)

    func catalog() async throws -> [ToolchainProduct] {
        products ?? [ToolchainProduct(productID: "001-00001", version: "26.4", url: "https://example.invalid/26.pkg", size: 1), Self.newest]
    }

    func prepare(product: ToolchainProduct, components: [ToolchainComponentKind], staging: URL, output: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> PreparedToolchain {
        ["downloading", "extracting", "adapting"].forEach { progress(ToolchainBackendProgress(stage: $0, detail: product.productID)) }
        FileManager.default.createFile(atPath: staging.appendingPathComponent("download").path, contents: Data("pkg".utf8))
        guard !failPrepare else { throw ApelinError(.unavailable, "network down") }
        try FileManager.default.createDirectory(at: output.appendingPathComponent("usr/bin"), withIntermediateDirectories: true)
        try Self.tool.write(to: output.appendingPathComponent("usr/bin/clang"))
        progress(ToolchainBackendProgress(stage: "packaging"))
        return PreparedToolchain(id: Self.id, product: product, components: components, tree: output, files: ["usr/bin/clang": "digest"], installRelativePath: "usr/lib/apelin/toolchains/\(Self.id)", manifest: Data("{}".utf8), retargetScheme: retargetScheme)
    }

    func installAndValidate(_ prepared: PreparedToolchain, installRoot: URL, sdk: URL, journal _: URL, scratch _: URL, install: @escaping ToolchainInstallStep, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult] {
        XCTAssertEqual(sdk.path, CanonicalPath.resolve(sdk.path), "SDK handed over as physical path")
        onSDK?(sdk)
        let installed = installRoot.appendingPathComponent(prepared.installRelativePath + "/usr/bin/clang")
        progress(ToolchainBackendProgress(stage: "installing"))
        if FileManager.default.contents(atPath: installed.path) != Self.tool {
            try await install(prepared)
        }
        guard FileManager.default.contents(atPath: installed.path) == Self.tool else { throw ApelinError(.internal, "digest mismatch") }
        progress(ToolchainBackendProgress(stage: "validating")); onSelfTest?()
        return [ToolchainSelfTestResult(language: "C", architecture: "arm64", passed: !failSelfTest), ToolchainSelfTestResult(language: "ObjC", architecture: "arm64e", passed: true)] + (prepared.components.contains(.swift) ? swiftResults : [])
    }

    func selfTest(installed: URL, sdk _: URL, scratch: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult] {
        guard FileManager.default.contents(atPath: installed.appendingPathComponent("usr/bin/clang").path) == Self.tool else { throw ApelinError(.internal, "not the installed tree") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.path))
        progress(ToolchainBackendProgress(stage: "validating"))
        return [ToolchainSelfTestResult(language: "C", architecture: "arm64", passed: !failSelfTest, seconds: 0.5), ToolchainSelfTestResult(language: "ObjC", architecture: "arm64e", passed: true, seconds: 0.5)]
    }
}

final class FakeInstaller: PackageInstaller, @unchecked Sendable {
    private struct State { var installed: [LocalArtifact] = [], removed: [String] = [], tasks: [String: LocalArtifact] = [:], started = false }
    let installRoot: String?
    private let state = Locked(State())
    var delay: UInt64 = 0, removalFailure: ApelinError?

    init(installRoot: String? = nil) {
        self.installRoot = installRoot
    }

    var installed: [LocalArtifact] {
        state.withLock(\.installed)
    }

    var removed: [String] {
        state.withLock(\.removed)
    }

    var started: Bool {
        state.withLock(\.started)
    }

    var submitted: Int {
        state.withLock(\.tasks.count)
    }

    private func folder(_ id: String) -> String? {
        installRoot.map { $0 + "/usr/lib/apelin/toolchains/" + id }
    }

    func startInstall(_ artifact: LocalArtifact) async throws -> TaskHandle {
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path), "deb present while bridge reads it")
        return state.withLock { let id = "install-\($0.tasks.count + 1)"; $0.tasks[id] = artifact; return TaskHandle(taskID: TaskID(id), kind: .install) }
    }

    func finishInstall(_ handle: TaskHandle, reporter _: TaskReporter) async throws -> InstallResult {
        guard let artifact = state.withLock({ $0.tasks[handle.taskID.rawValue] }) else { throw ApelinError(.notFound, "no task \(handle.taskID.rawValue)") }
        state.withLock { $0.started = true }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        let count = state.withLock { $0.installed.append(artifact); return $0.installed.count }
        if let folder = folder(String(artifact.artifactID.dropFirst("toolchain-".count))) {
            try FileManager.default.createDirectory(atPath: folder + "/usr/bin", withIntermediateDirectories: true); try FakeBackend.tool.write(to: URL(fileURLWithPath: folder + "/usr/bin/clang"))
        }
        return InstallResult(installationID: "inst-\(count)", transactionID: "tx-\(count)", packageID: artifact.packageID, version: artifact.version)
    }

    func remove(installationID: String, reporter _: TaskReporter) async throws {
        if let removalFailure {
            throw removalFailure
        }
        state.withLock { $0.removed.append(installationID) }
        _ = folder(FakeBackend.id).map { try? FileManager.default.removeItem(atPath: $0) }
    }
}

// MARK: - ToolchainService

final class ToolchainServiceTests: XCTestCase {
    private static let older = ToolchainProduct(productID: "001-00016", version: "16.4", url: "https://example.invalid/16.pkg", size: 1, newestSDK: "18.5")
    private static let refused = ToolchainProduct(productID: "001-00012", version: "12.4", url: "https://example.invalid/12.pkg", size: 1, unsupportedReason: "Command Line Tools 12.4 cannot be set up: a reason.", reviewed: false)
    private static let cannotRun = ToolchainProduct(productID: "001-00027", version: "27.0", url: "https://example.invalid/27b.pkg", size: 1, unsupportedReason: "This toolchain requires CPU features this device lacks: FEAT_LRCPC.", reviewed: true)

    private func ready(roothide: Bool = false, registerSDK: Bool = true) async throws -> TemporaryHome {
        let home = try TemporaryHome(self, roothide: roothide)
        try home.layout.make(home.layout.environment); try JSONFile.write(SDKSourceList(), to: home.layout.sdkSources)
        if registerSDK {
            try await home.registerSDK()
        }
        return home
    }

    private func jobFolder(_ home: TemporaryHome) -> URL {
        home.layout.toolchainJobs.appendingPathComponent(ToolchainService.jobKey(product: FakeBackend.newest, components: [.c]))
    }

    private func installedPath(_ home: TemporaryHome) -> String {
        home.layout.installRoot + "/usr/lib/apelin/toolchains/" + FakeBackend.id
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    private func fakeArtifact(_ home: TemporaryHome, id: String = FakeBackend.id, version: String = "27.0+01234567") -> LocalArtifact {
        LocalArtifact(artifactID: "toolchain-" + id, path: home.home.path, digest: "", packageID: ToolchainPackager.packageID(for: id), version: version)
    }

    @discardableResult
    private func writePendingJob(_ home: TemporaryHome, stage: String = "installing", taskID: String = "killed", toolchainID: String = FakeBackend.id, installationID: String? = nil, installTaskID: String? = nil) throws -> URL {
        let folder = jobFolder(home); try home.layout.make(folder)
        try JSONFile.write(ToolchainJob(key: folder.lastPathComponent, productID: FakeBackend.newest.productID, components: [.c], stage: stage, taskID: taskID, toolchainID: toolchainID, installationID: installationID, installTaskID: installTaskID, updated: Date()), to: folder.appendingPathComponent("job.json"))
        return folder
    }

    private func seededInstall(id: String = FakeBackend.id, version: String = "27.0+01234567", stage: String = "installing", taskID: String = "killed") async throws -> (home: TemporaryHome, installer: FakeInstaller, installID: String, folder: URL) {
        let home = try await ready(), installer = FakeInstaller(installRoot: home.layout.installRoot)
        let earlier = try await installer.install(fakeArtifact(home, id: id, version: version), reporter: .silent)
        return try (home, installer, earlier.installationID, writePendingJob(home, stage: stage, taskID: taskID, toolchainID: id, installationID: earlier.installationID))
    }

    @discardableResult
    private func runSetup(_ home: TemporaryHome, backend: FakeBackend = FakeBackend(), request: ToolchainSetupRequest = ToolchainSetupRequest(), taskID: String = "t", installer: FakeInstaller? = nil, reporter: TaskReporter = .silent) async throws -> ToolchainRecord {
        let service = ToolchainService(layout: home.layout, backend: backend)
        return try await service.setup(service.prepare(request), taskID: TaskID(taskID), installer: installer ?? FakeInstaller(installRoot: home.layout.installRoot), reporter: reporter)
    }

    func testSetDefaultPersistsAndNeedsSDKOrSourceForSetup() async throws {
        let home = try await ready(registerSDK: false), service = ToolchainService(layout: home.layout, backend: FakeBackend())
        XCTAssertEqual(service.status(activeTasks: []), ToolchainStatusResponse())
        assertApelinError(.badRequest) { try service.prepare(ToolchainSetupRequest()) }

        let records = [ToolchainRecord(id: "first", version: "16.4", components: [.init(kind: .c)]), ToolchainRecord(id: "second", version: "27.0", components: [.init(kind: .c), .init(kind: .swift)])]
        try ToolchainRegistry(toolchains: records, defaultID: "first").save(home.layout)
        try service.setDefault(id: "second")
        let saved = ToolchainRegistry.load(home.layout)
        XCTAssertEqual(saved.defaultID, "second"); XCTAssertEqual(saved.toolchains, records)
        try service.setDefault(id: "second")
        assertApelinError(.notFound) { try service.setDefault(id: "missing") }
        XCTAssertEqual(ToolchainRegistry.load(home.layout), saved)
    }

    func testSetupPackagesInstallsRegistersAndRemovesThroughBridge() async throws {
        let home = try await ready(), service = ToolchainService(layout: home.layout, backend: FakeBackend()), installer = FakeInstaller(installRoot: home.layout.installRoot), log = EventLog()
        let record = try await runSetup(home, taskID: "t1", installer: installer, reporter: log.reporter)

        XCTAssertEqual(record.version, "27.0"); XCTAssertEqual(record.installationID, "inst-1"); XCTAssertEqual(record.packageID, "wiki.qaq.apelin.toolchain.\(FakeBackend.id)"); XCTAssertEqual(record.path, installedPath(home))
        XCTAssertEqual(record.components, [.init(kind: .c, selfCheckPassed: true)]); XCTAssertEqual(record.contentDigest, ToolchainService.contentDigest(["usr/bin/clang": "digest"]))
        XCTAssertEqual(log.events.filter { $0.0 == "stage" }.compactMap { $0.1?["stage"]?.stringValue }, ["downloading", "extracting", "adapting", "packaging", "installing", "validating", "ready"])

        let artifact = try XCTUnwrap(installer.installed.first)
        XCTAssertEqual(installer.installed.count, 1); XCTAssertEqual(artifact.artifactID, "toolchain-\(FakeBackend.id)"); XCTAssertEqual(artifact.digest.count, 64); XCTAssertEqual(artifact.version, "27.0+01234567"); XCTAssertFalse(exists(artifact.path))

        let status = service.status(activeTasks: [])
        XCTAssertEqual(status.defaultID, record.id); XCTAssertEqual(status.toolchains.map(\.id), [record.id]); XCTAssertFalse(exists(jobFolder(home).path))
        XCTAssertEqual(try Dictionary(uniqueKeysWithValues: EnvironmentStores(dataFolder: home.layout.data).toolchains().map { ($0.id, $0.digest) }), try [record.id: "sha256:" + XCTUnwrap(record.contentDigest)])

        // Re-running setup reuses the registered install; removal checks project bindings first.
        try await runSetup(home, taskID: "t2", installer: installer); XCTAssertEqual(installer.installed.count, 1)
        let project = home.layout.data.projects.appendingPathComponent("Uses")
        try writeFile(#"{"projectID": "p", "environment": {"toolchain": {"id": "\#(record.id)", "digest": "d"}, "sdk": {"id": "s", "digest": "d"}}}"#, to: project.appendingPathComponent("apelin-project.json"))
        assertApelinError(.conflict) { try service.prepareRemoval(ToolchainRemoveRequest(id: record.id)) }
        try FileManager.default.removeItem(at: project)
        try await service.remove(service.prepareRemoval(ToolchainRemoveRequest(id: record.id)), installer: installer, reporter: .silent)
        XCTAssertEqual(installer.removed, ["inst-1"]); XCTAssertEqual(service.status(activeTasks: []), ToolchainStatusResponse())
    }

    func testCatalogFilteringSelectionAndRoothideBootstrapRefusal() async throws {
        let home = try await ready()
        let listed = try await ToolchainService(layout: home.layout, backend: FakeBackend(products: [Self.refused, Self.cannotRun, FakeBackend.newest, Self.older])).catalog().products
        XCTAssertEqual(Set(listed.map(\.productID)), [Self.cannotRun.productID, FakeBackend.newest.productID, Self.older.productID])
        XCTAssertEqual(listed.first { $0.productID == Self.cannotRun.productID }?.unsupportedReason, Self.cannotRun.unsupportedReason)
        XCTAssertNil(listed.first { $0.productID == FakeBackend.newest.productID }?.unsupportedReason)

        let refusedErr = await assertApelinErrorAsync(.badRequest) { try await self.runSetup(home, backend: FakeBackend(products: [Self.refused, FakeBackend.newest]), request: ToolchainSetupRequest(source: .appleCatalog(productID: Self.refused.productID))) }
        XCTAssertEqual(refusedErr?.message, Self.refused.unsupportedReason)
        XCTAssertFalse(exists(home.layout.toolchainJobs.appendingPathComponent(ToolchainService.jobKey(product: Self.refused, components: [.c])).path))

        let newestRefused = ToolchainProduct(productID: "001-00099", version: "99.0", url: "https://example.invalid/99.pkg", size: 1, unsupportedReason: "not tested")
        let picked = try await runSetup(home, backend: FakeBackend(products: [newestRefused, FakeBackend.newest]))
        XCTAssertEqual(picked.version, "27.0")

        // roothide Bootstrap rejects ad-hoc binaries (issue #35): refuse before any download.
        let bootstrap = try await ready(roothide: true)
        try writeFile("1900", to: URL(fileURLWithPath: bootstrap.layout.installRoot).appendingPathComponent(".thebootstrapped"))
        let bsService = ToolchainService(layout: bootstrap.layout, backend: FakeBackend(products: [Self.cannotRun, FakeBackend.newest, Self.older]))
        let bsListed = try await bsService.catalog().products
        XCTAssertEqual(bsListed.count, 3); XCTAssertEqual(Set(bsListed.map(\.unsupportedReason)), [HostSigning.bootstrapRefusal])
        for product in [FakeBackend.newest, Self.older] {
            XCTAssertEqual(assertApelinError(.unavailable) { try bsService.prepare(ToolchainSetupRequest(source: .appleCatalog(productID: product.productID))) }?.message, HostSigning.bootstrapRefusal)
        }
        XCTAssertFalse(exists(bootstrap.layout.toolchainJobs.path))
    }

    func testSelfTestSDKSelectionVersionLimitsAndSwiftGuards() async throws {
        [
            ("18.2.1", "18.2", true), ("17.4", "18.2", true), ("99.0", nil as String?, true), ("18.5", "18.2", false),
            ("27.0", "18.5", false), ("27.1", "27", true), ("27.4.1", "27", true), ("18.5", "27", true), ("28.0", "27", false),
        ].forEach { XCTAssertEqual(SDKVersionLimit.allows(sdkVersion: $0.0, newestSDK: $0.1), $0.2, "\($0.0) vs \($0.1 ?? "nil")") }

        let home = try await ready() // only iPhoneOS 99.0
        let err = await assertApelinErrorAsync(.badRequest, containing: "up to 18.5") { try await self.runSetup(home, backend: FakeBackend(products: [Self.older]), request: ToolchainSetupRequest(source: .appleCatalog(productID: Self.older.productID))) }
        XCTAssertTrue(err?.message.contains("99.0") == true)

        try await home.registerSDK(canonicalName: "iphoneos17.4", version: "17.4", name: "iPhoneOS17.4.sdk")
        try await home.registerSDK(canonicalName: "iphoneos18.2", version: "18.2", name: "iPhoneOS18.2.sdk")
        let seen = EventLog()
        let record = try await runSetup(home, backend: FakeBackend(products: [Self.older], onSDK: { seen.append("sdk", .string($0.lastPathComponent)) }), request: ToolchainSetupRequest(source: .appleCatalog(productID: Self.older.productID)))
        XCTAssertEqual(seen.events.first?.1?.stringValue.map { $0.hasPrefix("iphoneos18.2-") }, true)
        XCTAssertEqual(record.newestSDK, "18.5"); XCTAssertEqual(ToolchainService(layout: home.layout, backend: FakeBackend()).status(activeTasks: []).toolchains.first?.newestSDK, "18.5")

        // Every Swift self-test case must pass for the Swift component to pass.
        let swiftReq = ToolchainSetupRequest(source: .appleCatalog(productID: FakeBackend.newest.productID), components: [.c, .swift])
        let passed = try await runSetup(ready(), request: swiftReq)
        XCTAssertEqual(passed.components.map(\.kind), [.c, .swift]); XCTAssertEqual(passed.components.last?.selfCheckPassed, true); XCTAssertNil(passed.components.last?.problem)
        var failingSwift = FakeBackend(); failingSwift.swiftResults[2].passed = false
        let failed = try await runSetup(ready(), backend: failingSwift, request: swiftReq)
        XCTAssertEqual(failed.components.last?.selfCheckPassed, false); XCTAssertNotNil(failed.components.last?.problem)

        // Swift requires an SDK matching the release's major version.
        let swiftHome = try await ready()
        try await swiftHome.registerSDK(canonicalName: "iphoneos18.5", version: "18.5", name: "iPhoneOS18.5.sdk")
        let release = ToolchainProduct(productID: "001-00027", version: "27.0", url: "https://example.invalid/27.pkg", size: 1, newestSDK: "27.0")
        let swiftSeen = EventLog(), swiftBackend = FakeBackend(products: [release], onSDK: { swiftSeen.append("sdk", .string($0.lastPathComponent)) })
        let majorReq = ToolchainSetupRequest(source: .appleCatalog(productID: release.productID), components: [.c, .swift])
        await assertApelinErrorAsync(.badRequest, containing: "iPhoneOS 27 SDK") { try await self.runSetup(swiftHome, backend: swiftBackend, request: majorReq) }
        try await swiftHome.registerSDK(canonicalName: "iphoneos27.0", version: "27.0", name: "iPhoneOS27.0.sdk")
        try await runSetup(swiftHome, backend: swiftBackend, request: majorReq, taskID: "t2")
        XCTAssertEqual(swiftSeen.events.first?.1?.stringValue.map { $0.hasPrefix("iphoneos27.0-") }, true)
    }

    func testFailedSetupResumesAndPendingInstallTasksFollowOrReinstall() async throws {
        let home = try await ready()
        await assertApelinErrorAsync(.unavailable) { try await self.runSetup(home, backend: FakeBackend(failPrepare: true), taskID: "first") }
        let folder = jobFolder(home), job = try XCTUnwrap(try JSONFile.read(ToolchainJob.self, at: folder.appendingPathComponent("job.json")))
        XCTAssertEqual(job.stage, "adapting"); XCTAssertEqual(job.taskID, "first"); XCTAssertNotNil(job.failure); XCTAssertTrue(exists(folder.appendingPathComponent("staging/download").path))

        let log = EventLog()
        try await runSetup(home, taskID: "second", reporter: log.reporter)
        XCTAssertEqual(log.last("resumed")?["stage"]?.stringValue, "adapting"); XCTAssertEqual(log.last("resumed")?["previousTask"]?.stringValue, "first")

        // A pending host install task is followed, not resubmitted; a lost task installs afresh.
        let home2 = try await ready(), installer = FakeInstaller(installRoot: home2.layout.installRoot), log2 = EventLog()
        let pending = try await installer.startInstall(fakeArtifact(home2))
        try writePendingJob(home2, taskID: "same", installTaskID: pending.taskID.rawValue)
        let record = try await runSetup(home2, taskID: "same", installer: installer, reporter: log2.reporter)
        XCTAssertEqual(installer.submitted, 1); XCTAssertEqual(installer.installed.count, 1); XCTAssertEqual(record.installationID, "inst-1")
        XCTAssertEqual(log2.last("installResumed")?["installTask"]?.stringValue, pending.taskID.rawValue)

        try await ToolchainService(layout: home2.layout, backend: FakeBackend()).remove(record, installer: installer, reporter: .silent)
        try writePendingJob(home2, taskID: "x", installTaskID: "lost")
        let again = try await runSetup(home2, taskID: "y", installer: installer)
        XCTAssertEqual(installer.submitted, 2); XCTAssertEqual(again.installationID, "inst-2")
    }

    func testRecordedInstallResumesCancelsCleanlyAndHandsOffToRegisteredToolchain() async throws {
        let (home, installer, earlierID, _) = try await seededInstall(), log = EventLog()
        let record = try await runSetup(home, taskID: "again", installer: installer, reporter: log.reporter)
        XCTAssertEqual(installer.installed.count, 1); XCTAssertEqual(record.installationID, earlierID); XCTAssertEqual(log.last("resumed")?["previousTask"]?.stringValue, "killed")

        // Cancel during self-test rolls back an earlier run's unregistered install.
        let (home2, installer2, earlier2, folder2) = try await seededInstall(), flag = CancellationFlag()
        await assertApelinErrorAsync(.cancelled) { try await self.runSetup(home2, backend: FakeBackend(onSelfTest: { flag.cancel() }), taskID: "again", installer: installer2, reporter: TaskReporter(cancellation: flag) { _, _ in }) }
        XCTAssertEqual(installer2.installed.count, 1); XCTAssertEqual(installer2.removed, [earlier2]); XCTAssertFalse(exists(installedPath(home2))); XCTAssertFalse(exists(folder2.path))
        XCTAssertEqual(ToolchainService(layout: home2.layout, backend: FakeBackend()).status(activeTasks: []).toolchains, [])

        // Early failure hands an earlier run's install to the already-registered toolchain.
        let home3 = try await ready(), installer3 = FakeInstaller(installRoot: home3.layout.installRoot), registered = try await runSetup(home3, taskID: "first", installer: installer3)
        let earlier3 = try await installer3.install(fakeArtifact(home3), reporter: .silent), folder3 = try writePendingJob(home3, installationID: earlier3.installationID)
        await assertApelinErrorAsync(.unavailable) { try await self.runSetup(home3, backend: FakeBackend(failPrepare: true), taskID: "again", installer: installer3) }
        XCTAssertEqual(installer3.removed, []); XCTAssertTrue(exists(installedPath(home3)))
        let toolchains = ToolchainRegistry.load(home3.layout).toolchains
        XCTAssertEqual(toolchains.map(\.id), [registered.id]); XCTAssertEqual(toolchains.first?.installationID, earlier3.installationID)
        XCTAssertNil(try XCTUnwrap(try JSONFile.read(ToolchainJob.self, at: folder3.appendingPathComponent("job.json"))).installationID)
    }

    func testRetargetSchemeUpgradeAndEarlierSchemeInstallHandoff() async throws {
        let home = try await ready()
        let earlier = ToolchainRecord(id: "aaaaaaaaaaaaaaaaaaaaaaaa", version: FakeBackend.newest.version, components: [.init(kind: .c, selfCheckPassed: true)], installationID: "inst-earlier")
        let other = ToolchainRecord(id: "bbbbbbbbbbbbbbbbbbbbbbbb", version: "16.4", components: earlier.components)
        try ToolchainRegistry(toolchains: [earlier, other], defaultID: earlier.id).save(home.layout); XCTAssertTrue(earlier.predatesCurrentRetarget)

        let backend = FakeBackend(retargetScheme: ToolchainRecord.currentRetargetScheme), record = try await runSetup(home, backend: backend)
        XCTAssertEqual(record.retargetScheme, ToolchainRecord.currentRetargetScheme); XCTAssertFalse(record.predatesCurrentRetarget)
        let registry = ToolchainRegistry.load(home.layout)
        XCTAssertEqual(registry.toolchains.map(\.id), [earlier.id, other.id, record.id]); XCTAssertEqual(registry.toolchains.first, earlier); XCTAssertEqual(registry.defaultID, record.id)

        try ToolchainRegistry(toolchains: [earlier, other], defaultID: other.id).save(home.layout)
        try await runSetup(home, backend: backend, taskID: "u"); XCTAssertEqual(ToolchainRegistry.load(home.layout).defaultID, other.id)

        // Earlier scheme's unregistered install is removed; a registered earlier scheme receives the handoff.
        let (home2, installer2, priorID, folder2) = try await seededInstall(id: earlier.id, version: "27.0+aaaaaaaa", stage: "validating", taskID: "before-update")
        let updated = try await runSetup(home2, taskID: "after-update", installer: installer2)
        XCTAssertEqual(installer2.removed, [priorID]); XCTAssertEqual(updated.id, FakeBackend.id); XCTAssertEqual(updated.installationID, "inst-2")
        XCTAssertEqual(ToolchainRegistry.load(home2.layout).toolchains.map(\.id), [FakeBackend.id]); XCTAssertFalse(exists(folder2.path))

        let home3 = try await ready(), installer3 = FakeInstaller(installRoot: home3.layout.installRoot)
        try ToolchainRegistry(toolchains: [ToolchainRecord(id: earlier.id, version: "27.0", components: [.init(kind: .c, selfCheckPassed: true)], installationID: "inst-old")], defaultID: earlier.id).save(home3.layout)
        try writePendingJob(home3, stage: "validating", taskID: "before-update", toolchainID: earlier.id, installationID: "inst-newer")
        try await runSetup(home3, taskID: "after-update", installer: installer3); XCTAssertEqual(installer3.removed, [])
        let records = ToolchainRegistry.load(home3.layout).toolchains
        XCTAssertEqual(records.first { $0.id == earlier.id }?.installationID, "inst-newer"); XCTAssertEqual(records.first { $0.id == FakeBackend.id }?.installationID, "inst-1")
    }

    func testUnrecordedBytesSelfTestRollbackAndSettledCancelDuringInstall() async throws {
        // Matching bytes on disk without a registry record still go through the bridge.
        let home = try await ready(), installer = FakeInstaller(installRoot: home.layout.installRoot)
        try FileManager.default.createDirectory(atPath: installedPath(home) + "/usr/bin", withIntermediateDirectories: true)
        try FakeBackend.tool.write(to: URL(fileURLWithPath: installedPath(home) + "/usr/bin/clang"))
        let record = try await runSetup(home, installer: installer)
        XCTAssertEqual(installer.installed.count, 1); XCTAssertEqual(record.installationID, "inst-1")

        // Failed C self-test rolls back the install and records failure on the job.
        let home2 = try await ready(), installer2 = FakeInstaller(installRoot: home2.layout.installRoot)
        await assertApelinErrorAsync(.internal, containing: "C self-test") { try await self.runSetup(home2, backend: FakeBackend(failSelfTest: true), installer: installer2) }
        XCTAssertEqual(installer2.removed, ["inst-1"]); XCTAssertFalse(exists(installedPath(home2)))
        XCTAssertEqual(ToolchainService(layout: home2.layout, backend: FakeBackend()).status(activeTasks: []).toolchains, [])
        let job = try XCTUnwrap(try JSONFile.read(ToolchainJob.self, at: jobFolder(home2).appendingPathComponent("job.json")))
        XCTAssertNotNil(job.failure); XCTAssertNil(job.installationID)

        // Cancel during install waits for the bridge to finish, then rolls back.
        let home3 = try await ready(), installer3 = FakeInstaller(installRoot: home3.layout.installRoot); installer3.delay = 300_000_000
        let service = ToolchainService(layout: home3.layout, backend: FakeBackend()), flag = CancellationFlag(), prepared = try service.prepare(ToolchainSetupRequest())
        let task = Task { try await service.setup(prepared, taskID: TaskID("t"), installer: installer3, reporter: TaskReporter(cancellation: flag) { _, _ in }) }
        for _ in 0 ..< 200 where !installer3.started {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        flag.cancel(); task.cancel(); await assertApelinErrorAsync(.cancelled) { try await task.value }
        XCTAssertEqual(installer3.installed.count, 1); XCTAssertEqual(installer3.removed, ["inst-1"])
        XCTAssertEqual(service.status(activeTasks: []).toolchains, []); XCTAssertFalse(exists(jobFolder(home3).path))
    }

    func testSelfTestAgainAndRemovalOfExternallyRemovedOrRoothideEmptyTrees() async throws {
        let home = try await ready(), installer = FakeInstaller(installRoot: home.layout.installRoot), service = ToolchainService(layout: home.layout, backend: FakeBackend())
        let record = try await runSetup(home, installer: installer)

        let tested = try await service.selfTest(service.prepareSelfTest(ToolchainSelfTestRequest(id: record.id)), taskID: TaskID("again"), reporter: .silent)
        XCTAssertEqual(tested.selfTests?.map(\.seconds), [0.5, 0.5]); XCTAssertEqual(service.status(activeTasks: []).toolchains.first?.selfTests?.map(\.seconds), [0.5, 0.5])

        let failLog = EventLog(), failed = try await ToolchainService(layout: home.layout, backend: FakeBackend(failSelfTest: true)).selfTest(record, taskID: TaskID("fail"), reporter: failLog.reporter)
        XCTAssertEqual(failed.selfTests?.first?.passed, false); XCTAssertNotNil(failLog.last("warning")); XCTAssertEqual(service.status(activeTasks: []).toolchains.count, 1)

        // Package removed outside Apelin: refused while files exist; unregisters once gone or reduced to empty roothide `.jbroot` dirs.
        installer.removalFailure = ApelinError(.conflict, "no longer installed")
        await assertApelinErrorAsync(.conflict) { try await service.remove(record, installer: installer, reporter: .silent) }
        XCTAssertEqual(service.status(activeTasks: []).toolchains.count, 1)

        for leaveRoothideDirs in [false, true] {
            let current: ToolchainRecord = if leaveRoothideDirs {
                try await runSetup(home, taskID: "t2", installer: installer)
            } else {
                record
            }
            XCTAssertNil(service.status(activeTasks: []).toolchains.first?.components.first?.problem)
            let tree = installedPath(home)
            if leaveRoothideDirs {
                try FileManager.default.removeItem(atPath: tree + "/usr/bin/clang")
                try ["/usr/bin", "/usr/lib"].forEach { try FileManager.default.createDirectory(atPath: tree + $0, withIntermediateDirectories: true); try FileManager.default.createSymbolicLink(atPath: tree + $0 + "/.jbroot", withDestinationPath: "//") }
                XCTAssertEqual(service.status(activeTasks: []).toolchains.first?.components.first?.problem, "not found at its installed path")
            } else {
                try FileManager.default.removeItem(atPath: tree)
                assertApelinError(.conflict) { try service.prepareSelfTest(ToolchainSelfTestRequest(id: current.id)) }
                assertApelinError(.notFound) { try service.prepareSelfTest(ToolchainSelfTestRequest(id: "no-such-toolchain")) }
            }
            let rmLog = EventLog(); try await service.remove(current, installer: installer, reporter: rmLog.reporter)
            XCTAssertNotNil(rmLog.last("warning")); XCTAssertEqual(service.status(activeTasks: []).toolchains, [])
        }
    }

    /// Issue #33: unreadable records survive saves, unreadable registries are set aside, and SDK sweep keeps unreadable records.
    func testPreservedRecordsAndRetargetSchemeContracts() throws {
        let home = try TemporaryHome(self), layout = home.layout; try layout.make(layout.toolchains)
        let goodJSON = try String(decoding: JSONCoding.encode(ToolchainRecord(id: "good", version: "27.0", components: [.init(kind: .c, selfCheckPassed: true)])), as: UTF8.self)
        try writeFile(#"{"defaultID":"newer","toolchains":[\#(goodJSON),{"id":"newer","version":"28.0","components":[{"kind":"rust"}]}]}"#, to: layout.toolchainRegistry)
        var registry = ToolchainRegistry.load(layout); XCTAssertEqual(registry.toolchains.map(\.id), ["good"])
        registry.toolchains.append(ToolchainRecord(id: "added", version: "16.4", components: [])); try registry.save(layout)
        let saved = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: layout.toolchainRegistry))
        guard case let .array(items)? = saved["toolchains"] else { return XCTFail("no toolchains array") }
        XCTAssertEqual(items.compactMap { $0["id"]?.stringValue }, ["good", "added", "newer"]); XCTAssertEqual(saved["defaultID"]?.stringValue, "newer")

        let corrupt = try TemporaryHome(self); try writeFile("{\"toolchains\":[", to: corrupt.layout.toolchainRegistry)
        var broken = ToolchainRegistry.load(corrupt.layout); XCTAssertTrue(broken.toolchains.isEmpty)
        broken.toolchains.append(ToolchainRecord(id: "added", version: "16.4", components: [])); try broken.save(corrupt.layout)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: corrupt.layout.toolchains.path).contains { $0.hasPrefix("registry.json.unreadable-") })

        let sdkHome = try TemporaryHome(self), store = SDKStore(layout: sdkHome.layout)
        try ["kept-sdk", "orphan-sdk"].forEach { try FileManager.default.createDirectory(at: sdkHome.layout.sdks.appendingPathComponent($0), withIntermediateDirectories: true) }
        try writeFile("{\"id\":\"kept-sdk\"", to: sdkHome.layout.sdkRegistry.appendingPathComponent("kept-sdk.json"))
        XCTAssertTrue(store.list().isEmpty); store.sweepOrphans()
        XCTAssertTrue(exists(sdkHome.layout.sdks.appendingPathComponent("kept-sdk").path)); XCTAssertFalse(exists(sdkHome.layout.sdks.appendingPathComponent("orphan-sdk").path))

        XCTAssertEqual(ToolchainRecord.currentRetargetScheme, ToolchainSetup.schemeVersion); XCTAssertTrue(ToolchainSetup.readableSchemes.contains(2))
        let offered = Set(CommandLineToolsSupport.releases.filter { $0.packages.contains { !$0.withdrawn } }.map(\.version))
        XCTAssertEqual(Set(ToolchainRecord.replacedReleases.keys), Set(CommandLineToolsSupport.releases.map(\.version)).subtracting(offered))
        XCTAssertTrue(ToolchainRecord.replacedReleases.values.allSatisfy(offered.contains))
    }
}

// MARK: - ToolchainPackager

final class ToolchainPackagerTests: XCTestCase {
    private func tree(_ home: TemporaryHome) throws -> URL {
        let tree = home.home.appendingPathComponent("tree", isDirectory: true), bin = tree.appendingPathComponent("usr/bin")
        try writeFile("tool", to: bin.appendingPathComponent("clang")); chmod(bin.appendingPathComponent("clang").path, 0o4777)
        try writeFile("{}", to: tree.appendingPathComponent("manifest.json")); chmod(tree.appendingPathComponent("manifest.json").path, 0o600); chmod(bin.path, 0o700)
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("cc").path, withDestinationPath: "clang")
        return tree
    }

    private func prepared(_ tree: URL) -> PreparedToolchain {
        PreparedToolchain(id: FakeBackend.id, product: ToolchainProduct(productID: "001", version: "27.0", url: "https://example.invalid/x.pkg", size: 1), components: [.c], tree: tree, files: [:], installRelativePath: "usr/lib/apelin/toolchains/\(FakeBackend.id)", manifest: Data())
    }

    func testThePackageIsWhatTheBridgeAcceptsInBothLayouts() throws {
        let home = try TemporaryHome(self), tree = try tree(home)
        let roothide = EnvironmentLayout(data: home.layout.data, installRoot: home.home.path, home: home.home.appendingPathComponent("var/mobile").path)
        let rootless = EnvironmentLayout(data: home.layout.data, installRoot: "/var/jb", home: home.home.path)
        for (layout, prefix, architecture) in [(roothide, "", "iphoneos-arm64e"), (rootless, "/var/jb", "iphoneos-arm64")] {
            let artifact = try ToolchainPackager(layout: layout).package(prepared(tree))
            XCTAssertEqual(artifact.path, layout.artifacts.appendingPathComponent("toolchain-\(FakeBackend.id).deb").path)
            XCTAssertEqual(artifact.digest, try TransferDigest.file(URL(fileURLWithPath: artifact.path)).sha256)
            let contents = try DebArchiveReader.contents(of: .path(artifact.path)), control = try contents.control()
            XCTAssertEqual(contents.members.first, "debian-binary"); XCTAssertTrue(contents.members.contains("control.tar.gz")); XCTAssertEqual(Set(contents.controlFiles.keys), ["control"])
            XCTAssertEqual(control.package, "wiki.qaq.apelin.toolchain." + FakeBackend.id); XCTAssertEqual(control.architecture, architecture); XCTAssertNil(control["Depends"]); XCTAssertEqual(control["Icon"], "https://owngoal-dev.github.io/Apelin/icons/wiki.qaq.apelin.toolchain.png")
            XCTAssertTrue(control["Name"]?.hasPrefix("Command Line Tools ") == true && control["Name"]?.hasSuffix(" (Apelin)") == true)

            let root = prefix + "/usr/lib/apelin/toolchains/" + FakeBackend.id, entries = Dictionary(uniqueKeysWithValues: contents.entries.map { ($0.path, $0) })
            XCTAssertTrue(contents.entries.allSatisfy { ($0.path == root || $0.path.hasPrefix(root + "/") || root.hasPrefix($0.path)) && $0.userID == 0 && $0.groupID == 0 })
            XCTAssertEqual(entries[root + "/usr/bin"]?.mode, 0o755); XCTAssertEqual(entries[root + "/usr/bin/clang"]?.mode, 0o755); XCTAssertEqual(entries[root + "/manifest.json"]?.mode, 0o644)
            XCTAssertEqual(entries[root + "/usr/bin/cc"]?.kind, .symbolicLink(target: "clang"))
        }
    }

    func testSymlinkContainmentChainsAndLoops() throws {
        let home = try TemporaryHome(self), tree = try tree(home), lib = tree.appendingPathComponent("usr/lib")
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        try [("bin", "../bin"), ("cc", "bin/cc"), ("up", "bin/../../manifest.json"), ("gone", "nothing/here")].forEach { try FileManager.default.createSymbolicLink(atPath: lib.appendingPathComponent($0).path, withDestinationPath: $1) }
        XCTAssertNoThrow(try ToolchainPackager(layout: home.layout).package(prepared(tree)))

        // Absolute, relative, chained escape (`s -> .`, `e -> s/s/s/../../..`), and cycle must all be refused.
        for links in [[("usr/bin/out", "/usr/bin/clang")], [("usr/bin/out", "../../../../etc/passwd")], [("usr/bin/s", "."), ("usr/bin/e", "s/s/s/../../..")], [("usr/a", "b"), ("usr/b", "a")]] {
            let candidate = try self.tree(TemporaryHome(self))
            try links.forEach { try FileManager.default.createSymbolicLink(atPath: candidate.appendingPathComponent($0).path, withDestinationPath: $1) }
            if links.contains(where: { $0.0 == "usr/bin/e" }) {
                XCTAssertEqual(CanonicalPath.resolve(candidate.appendingPathComponent("usr/bin/e").path), CanonicalPath.resolve(candidate.deletingLastPathComponent().path))
            }
            XCTAssertThrowsError(try ToolchainPackager(layout: home.layout).package(prepared(candidate)), "\(links)")
        }
    }
}
