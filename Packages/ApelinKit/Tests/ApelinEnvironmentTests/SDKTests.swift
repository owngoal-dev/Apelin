import ApelinCore
@testable import ApelinEnvironment
import ApelinProtocol
import ApelinToolchain
import Foundation
import XCTest

// MARK: - SDKIdentificationTests

final class SDKIdentificationTests: XCTestCase {
    func testIdentificationAndTBDParsing() throws {
        let home = try TemporaryHome(self), root = try SDKFixture.make(at: home.home.appendingPathComponent("iPhoneOS1.0.sdk")), identity = try SDKInspector().identify(root)
        XCTAssertEqual(identity.canonicalName, "iphoneos99.0"); XCTAssertEqual(identity.version, "99.0")
        XCTAssertEqual(identity.targets, ["arm64e-ios", "arm64e.x1-ios"]); XCTAssertEqual(identity.swiftCompilerVersion, "Apple Swift version 9.9 (fixture)")
        XCTAssertTrue(identity.warnings.contains { $0.contains("arm64-ios") }, "\(identity.warnings)")

        XCTAssertEqual(SDKInspector.tbdTargets(#"{"tapi_tbd_version": 5, "target_info": [{"target": "arm64-ios"}, {"target": "arm64e-ios"}]}"#), ["arm64-ios", "arm64e-ios"])
        let v3 = "--- !tapi-tbd-v3\narchs: [ armv7, armv7s, arm64, arm64e ]\nplatform: ios\nflags: [ flat_namespace ]\ninstall-name: /System/Library/Frameworks/Foundation.framework/Foundation\nexports:\n  - archs: [ arm64, arm64e ]\n    symbols: [ _NSLog ]\n"
        XCTAssertEqual(SDKInspector.tbdTargets(v3), ["armv7-ios", "armv7s-ios", "arm64-ios", "arm64e-ios"])

        let macRoot = try SDKFixture.make(at: home.home.appendingPathComponent("MacOSX.sdk"), canonicalName: "macosx15.0")
        assertApelinError(.badRequest) { try SDKInspector().identify(macRoot) }
        try FileManager.default.removeItem(at: macRoot.appendingPathComponent("SDKSettings.json")); try FileManager.default.removeItem(at: root.appendingPathComponent("SDKSettings.json"))
        XCTAssertThrowsError(try SDKInspector().locateRoot(in: home.home))
    }

    func testInspectionDeterminismParallelOrderAndAllowedInputs() throws {
        let root = try SDKFixture.make(at: TemporaryHome(self).home.appendingPathComponent("SDK")), first = try SDKInspector().inspect(root)
        XCTAssertEqual(first.digest.count, 64); XCTAssertGreaterThanOrEqual(first.fileCount, 5); XCTAssertEqual(try SDKInspector().inspect(root).digest, first.digest)

        // Accepts fat dylib, fat Metal library (MTLB), executable-bit shell script, and dangling internal link (warning).
        try MachOFixture.fat([(MachOFixture.arm64, MachOFixture.dylib), (MachOFixture.x86_64, MachOFixture.thin(fileType: 6, cpu: MachOFixture.x86_64))]).write(to: root.appendingPathComponent("usr/lib/libfat.dylib"))
        let metalLib = Data("MTLB".utf8) + Data(count: 60)
        try MachOFixture.fat([(0x0100_0017, metalLib), (0x0100_0017, metalLib)]).write(to: root.appendingPathComponent("usr/lib/Kernels.metallib"))
        let script = root.appendingPathComponent("usr/lib/helper.sh"); try writeFile("#!/bin/sh\n", to: script); chmod(script.path, 0o755)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("usr/lib/missing.dylib").path, withDestinationPath: "libnothing.dylib")
        XCTAssertTrue(try SDKInspector().inspect(root).warnings.contains { $0.contains("lead nowhere") })

        // Parallel inspection stays deterministic in walk order for digests and first-failure reporting.
        let many = root.appendingPathComponent("usr/include/many"); try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        try (0 ..< 300).forEach { try Data("int value\($0) = \($0);\n".utf8).write(to: many.appendingPathComponent(String(format: "h%03d.h", $0))) }
        XCTAssertEqual(try Set((0 ..< 5).map { _ in try SDKInspector().inspect(root).digest }).count, 1)
        XCTAssertGreaterThanOrEqual(try SDKInspector().inspect(root).fileCount, 300)

        try MachOFixture.executable.write(to: many.appendingPathComponent("h100.h")); try MachOFixture.executable.write(to: many.appendingPathComponent("h250.h"))
        (0 ..< 5).forEach { _ in assertApelinError(.denied, containing: "h100.h") { try SDKInspector().inspect(root) } }
    }

    func testRefusesDisallowedMachOArchivesAndEscapingSymlinks() throws {
        let disallowed: [(Data, String)] = [
            (MachOFixture.executable, "MH_EXECUTE"),
            (MachOFixture.fat([(MachOFixture.arm64, MachOFixture.dylib), (MachOFixture.x86_64, MachOFixture.thin(fileType: 2, cpu: MachOFixture.x86_64))]), "MH_EXECUTE"),
            (MachOFixture.archive([("a.o", MachOFixture.object), ("tool", MachOFixture.executable)]), "MH_EXECUTE"),
            (MachOFixture.fat([(MachOFixture.arm64, MachOFixture.archive([("tool", MachOFixture.executable)]))]), "MH_EXECUTE"),
            (MachOFixture.bundle, "MH_BUNDLE"),
        ]
        try disallowed.forEach { data, needle in
            let root = try SDKFixture.make(at: TemporaryHome(self).home.appendingPathComponent("SDK"))
            try data.write(to: root.appendingPathComponent("usr/lib/suspect"))
            assertApelinError(.denied, containing: needle) { try SDKInspector().inspect(root) }
        }
        try ["/etc", "../../../nowhere"].forEach { target in
            let root = try SDKFixture.make(at: TemporaryHome(self).home.appendingPathComponent("SDK"))
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("usr/lib/escape").path, withDestinationPath: target)
            assertApelinError(.denied) { try SDKInspector().inspect(root) }
        }
    }
}

// MARK: - SDKImportTests

final class SDKImportTests: XCTestCase {
    private func importing(_ manager: SDKManager, _ source: SDKSource, home: TemporaryHome) async throws -> SDKRecord {
        let prepared = try manager.prepare(SDKImportRequest(source: source), descriptors: []), staging = try home.layout.makeStaging(UUID().uuidString), log = EventLog()
        defer { try? FileManager.default.removeItem(at: staging) }
        let record = try await manager.run(prepared, staging: staging, hasSwiftToolchain: false, reporter: log.reporter)
        XCTAssertEqual(log.events.filter { $0.0 == "stage" }.compactMap { $0.1?["stage"]?.stringValue }.last, "registering")
        return record
    }

    func testImportSourcesInboxArchivesDescriptorAndSanitizedURL() async throws {
        let home = try TemporaryHome(self), manager = SDKManager(layout: home.layout)
        try SDKFixture.make(at: home.inbox.appendingPathComponent("iPhoneOS99.0.sdk"))
        let record = try await importing(manager, .inbox(path: "iPhoneOS99.0.sdk"), home: home)
        XCTAssertTrue(record.id.hasPrefix("iphoneos99.0-")); XCTAssertEqual(record.id.count, "iphoneos99.0-".count + 8)
        XCTAssertEqual(record.digest?.prefix(8), record.id.suffix(8)[...]); XCTAssertEqual(record.origin, "inbox iPhoneOS99.0.sdk")
        XCTAssertEqual(record.path, home.layout.sdks.appendingPathComponent(record.id).path); XCTAssertEqual(manager.list(SDKListRequest()).sdks, [record])
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path + "/SDKSettings.json")); XCTAssertTrue(FileManager.default.fileExists(atPath: home.inbox.appendingPathComponent("iPhoneOS99.0.sdk/SDKSettings.json").path))
        let again = try await importing(manager, .inbox(path: "iPhoneOS99.0.sdk"), home: home)
        XCTAssertEqual(again, record); XCTAssertEqual(manager.list(SDKListRequest()).sdks.count, 1)

        for kind in [ArchiveFixture.Kind.tarXZ, .tarZstd, .zip] {
            let h = try TemporaryHome(self), src = try SDKFixture.make(at: h.home.appendingPathComponent("build/iPhoneOS99.0.sdk")), name = "sdk-\(kind)"
            try ArchiveFixture.write(ArchiveFixture.entries(of: src, prefix: "iPhoneOS99.0.sdk"), kind: kind, to: h.inbox.appendingPathComponent(name))
            let rec = try await importing(SDKManager(layout: h.layout), .inbox(path: name), home: h)
            XCTAssertEqual(rec.canonicalName, "iphoneos99.0", "\(kind)"); XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: rec.path + "/usr/lib/libfixture.1.dylib"), "libfixture.dylib")
        }

        // File descriptor and credential-stripped URL download share one zstd archive fixture.
        let src = try SDKFixture.make(at: home.home.appendingPathComponent("build/iPhoneOS99.0.sdk")), archive = home.home.appendingPathComponent("sdk.tar.zst")
        try ArchiveFixture.write(ArchiveFixture.entries(of: src, prefix: "iPhoneOS99.0.sdk"), kind: .tarZstd, to: archive)

        let fdHome = try TemporaryHome(self), fdManager = SDKManager(layout: fdHome.layout)
        let fdPrepared = try fdManager.prepare(SDKImportRequest(source: .file(DescriptorSlot(index: 0))), descriptors: [OwnedDescriptor(adopting: open(archive.path, O_RDONLY))])
        let fdRecord = try await fdManager.run(fdPrepared, staging: fdHome.layout.makeStaging("fd"), hasSwiftToolchain: false, reporter: .silent)
        XCTAssertEqual(fdRecord.origin, "file"); XCTAssertTrue(fdRecord.warnings.contains { $0.contains("Swift") })

        ArchiveURLStub.body = try Data(contentsOf: archive); URLProtocol.registerClass(ArchiveURLStub.self); defer { URLProtocol.unregisterClass(ArchiveURLStub.self) }
        let urlHome = try TemporaryHome(self)
        let urlRecord = try await importing(SDKManager(layout: urlHome.layout), .url("https://user:secret@sdk.example.invalid:8443/sdks/iPhoneOS99.0.tar.zst?token=hunter2#part"), home: urlHome)
        XCTAssertEqual(urlRecord.origin, "url https://sdk.example.invalid:8443/sdks/iPhoneOS99.0.tar.zst")
    }

    func testArchiveEscapesLimitsInboxBoundsAndURLScheme() throws {
        let escapeCases: [[ArchiveFixture.Entry]] = [
            [ArchiveFixture.Entry(name: "../escape", data: Data("x".utf8))], [ArchiveFixture.Entry(name: "/etc/escape", data: Data("x".utf8))],
            [ArchiveFixture.Entry(name: "sdk/../../escape", data: Data("x".utf8))],
            [ArchiveFixture.Entry(name: "link", symlink: "/tmp"), ArchiveFixture.Entry(name: "link/escape", data: Data("x".utf8))],
            [ArchiveFixture.Entry(name: "twice", data: Data("a".utf8)), ArchiveFixture.Entry(name: "twice", data: Data("b".utf8))],
        ]
        for (index, entries) in escapeCases.enumerated() {
            let home = try TemporaryHome(self), archive = home.home.appendingPathComponent("evil-\(index).tar.xz"), dest = try home.layout.makeStaging("evil-\(index)")
            try ArchiveFixture.write(entries, kind: .tarXZ, to: archive)
            assertApelinError(.badRequest) { try ArchiveExtractor().extract(.path(archive.path), into: dest) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.home.appendingPathComponent("escape").path))
        }

        let home = try TemporaryHome(self), big = home.home.appendingPathComponent("big.tar.xz"), manager = SDKManager(layout: home.layout)
        try ArchiveFixture.write([ArchiveFixture.Entry(name: "big", data: Data(count: 4096))], kind: .tarXZ, to: big)
        XCTAssertThrowsError(try ArchiveExtractor(limits: .init(maximumBytes: 1024)).extract(.path(big.path), into: home.layout.makeStaging("big")))

        _ = home.inbox; try FileManager.default.createDirectory(at: home.layout.sdks, withIntermediateDirectories: true)
        for path in ["../SDKs", home.layout.sdks.path, "", "."] {
            XCTAssertThrowsError(try manager.prepare(SDKImportRequest(source: .inbox(path: path)), descriptors: []), path.debugDescription)
        }
        try FileManager.default.createSymbolicLink(atPath: home.inbox.appendingPathComponent("out").path, withDestinationPath: home.layout.sdks.path)
        assertApelinError(.denied) { try manager.prepare(SDKImportRequest(source: .inbox(path: "out")), descriptors: []) }
        for source in [SDKSource.repository(url: "git@github.com:a/b.git", branch: "sdk/x"), .repository(url: "http://example.com/a.git", branch: "x"), .url("file:///etc/passwd"), .url("http://example.com/a.zip")] {
            XCTAssertThrowsError(try manager.prepare(SDKImportRequest(source: source), descriptors: []), "\(source)")
        }
    }

    func testExecutableRefusalRemovalOrphanSweepAndSources() async throws {
        let home = try TemporaryHome(self), manager = SDKManager(layout: home.layout)
        try MachOFixture.executable.write(to: SDKFixture.make(at: home.inbox.appendingPathComponent("Bad.sdk")).appendingPathComponent("usr/lib/tool"))
        await assertApelinErrorAsync(.denied) { try await self.importing(manager, .inbox(path: "Bad.sdk"), home: home) }
        XCTAssertEqual(manager.list(SDKListRequest()).sdks, []); XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: home.layout.sdks.path)) ?? [], [])

        let record = try await home.registerSDK(), project = home.layout.data.projects.appendingPathComponent("Hello")
        try writeFile(#"{"projectID": "8a6f3c1e-0000-4000-8000-000000000001", "environment": {"toolchain": {"id": "t", "digest": "d"}, "sdk": {"id": "\#(record.id)", "digest": "\#(XCTUnwrap(record.digest))"}}}"#, to: project.appendingPathComponent("apelin-project.json"))
        assertApelinError(.conflict, containing: "Hello") { try manager.remove(SDKRemoveRequest(id: record.id)) }
        try FileManager.default.removeItem(at: project); _ = try manager.remove(SDKRemoveRequest(id: record.id))
        XCTAssertEqual(manager.list(SDKListRequest()).sdks, []); XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        assertApelinError(.notFound) { try manager.remove(SDKRemoveRequest(id: record.id)) }

        let store = SDKStore(layout: home.layout), orphan = home.layout.sdks.appendingPathComponent("iphoneos99.0-deadbeef")
        try SDKFixture.make(at: orphan); XCTAssertEqual(store.list(), []); store.sweepOrphans()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))

        XCTAssertEqual(SDKSourceList.load(home.layout), .default); XCTAssertEqual(SDKSourceList.default.sources, SDKSourceList.knownSources)
        XCTAssertEqual(SDKSourceList.knownSources.map(\.enabled), [true]); XCTAssertTrue(SDKSourceList.knownSources[0].url.contains("owngoal-dev/iOS-SDKs"))
        try home.layout.make(home.layout.environment)
        try JSONFile.write(SDKSourceList(sources: [.init(name: "Mine", url: "https://example.invalid/sdks.git", enabled: false)]), to: home.layout.sdkSources)
        XCTAssertEqual(manager.list(SDKListRequest(includeSources: true, readSources: true)).sources, [SDKSourceStatus(name: "Mine", url: "https://example.invalid/sdks.git", enabled: false)])
        try JSONFile.write(SDKSourceList(), to: home.layout.sdkSources); XCTAssertFalse(SDKSourceList.load(home.layout).hasEnabledSource)
    }
}

private final class ArchiveURLStub: URLProtocol {
    static var body = Data()
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "sdk.example.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed); client?.urlProtocol(self, didLoad: Self.body); client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - SDKResolutionTests

private struct FixtureSDKSupplier: SDKSupplier {
    let layout: EnvironmentLayout
    let available: SDKOffers
    let log: EventLog
    var actualVersion: String?
    var beforeFetch: (@Sendable (TaskReporter) throws -> Void)?
    var hasEnabledSource: Bool {
        true
    }

    func offers() -> SDKOffers {
        log.append("list", nil); return available
    }

    func fetch(_ offer: SDKOffer, staging: URL, hasSwiftToolchain: Bool, reporter: TaskReporter) async throws -> SDKRecord {
        log.append("fetch", .string(offer.version)); reporter.stage("fetching"); reporter.progress("fetching", completed: 256, total: 512)
        try beforeFetch?(reporter)
        let version = actualVersion ?? offer.version, root = staging.appendingPathComponent("fixture.sdk")
        try SDKFixture.make(at: root, canonicalName: "iphoneos\(version)", version: version)
        return try await SDKManager(layout: layout).run(.inboxFolder(root, relative: "fixture.sdk"), staging: staging, hasSwiftToolchain: hasSwiftToolchain, reporter: reporter)
    }
}

final class SDKResolutionTests: XCTestCase {
    private static let release = ToolchainProduct(productID: "001-00015", version: "15.3", url: "https://example.invalid/15.pkg", size: 1, newestSDK: "17.4")

    private func offer(_ version: String) -> SDKOffer {
        SDKOffer(source: "Fixture", url: "https://example.invalid/sdks.git", branch: "sdk/iPhoneOS\(version)", version: version)
    }

    @discardableResult
    private func expectFailure(_ code: ApelinError.Code, containing needle: String? = nil, product: ToolchainProduct = release, components: [ToolchainComponentKind] = [.c], available: SDKOffers, actualVersion: String? = nil, beforeFetch: (@Sendable (TaskReporter) throws -> Void)? = nil) async throws -> (home: TemporaryHome, calls: EventLog, installer: FakeInstaller) {
        let home = try TemporaryHome(self), calls = EventLog(), installer = FakeInstaller(installRoot: home.layout.installRoot)
        let svc = ToolchainService(layout: home.layout, backend: FakeBackend(products: [product]), supplier: FixtureSDKSupplier(layout: home.layout, available: available, log: calls, actualVersion: actualVersion, beforeFetch: beforeFetch))
        await assertApelinErrorAsync(code, containing: needle) { try await svc.setup(svc.prepare(ToolchainSetupRequest(components: components)), taskID: TaskID("fail"), installer: installer, reporter: TaskReporter { _, _ in }) }
        XCTAssertTrue(installer.installed.isEmpty && svc.status(activeTasks: []).toolchains.isEmpty)
        return (home, calls, installer)
    }

    func testPreferredSDKCompatibilityWireAndBranchParsing() async throws {
        var release = Self.release; release.compatibility = ToolchainCompatibility(recommendedSDK: "17.2", verifiedSDKs: ["17.2", "17.4"])
        let offers = [offer("17.4"), offer("17.2"), offer("18.5")]
        XCTAssertEqual(ToolchainService.preferredSDK(offers, version: \.version, for: release, swift: false)?.version, "17.2")
        XCTAssertEqual(ToolchainService.preferredSDK([offer("17.4")], version: \.version, for: release, swift: false)?.version, "17.4")
        release.compatibility?.recommendedSDK = "18.5"
        XCTAssertEqual(ToolchainService.preferredSDK(offers, version: \.version, for: release, swift: false)?.version, "17.4")

        for item in CommandLineToolsSupport.releases {
            let compat = try RetargetToolchainBackend.compatibility(item.compatibility)
            XCTAssertEqual(compat.recommendedSDK, item.recommendedSDK); XCTAssertEqual(compat.verifiedSDKs, item.verifiedSDKs); XCTAssertEqual(compat.swiftMinimumHostBasis, item.swiftSupport?.minimumHostBasis)
            XCTAssertEqual(try JSONValue(encoding: compat), try JSONValue(encoding: item.compatibility))
        }
        var withCompat = Self.release; withCompat.compatibility = ToolchainCompatibility(recommendedSDK: "17.4")
        let catalog = try await ToolchainService(layout: TemporaryHome(self).layout, backend: FakeBackend(products: [withCompat])).catalog()
        XCTAssertEqual(catalog.products.first?.compatibility, withCompat.compatibility)

        XCTAssertEqual(SDKOffer.version(ofBranch: "sdk/iPhoneOS18.2.1", prefix: "sdk/"), "18.2.1")
        ["main", "sdk/MacOSX15.0", "sdk/iPhoneOS", "sdk/iPhoneOS17..4", "sdk/iPhoneOS17.4-extra", "sdk/iPhoneOS17.4/sub"].forEach { XCTAssertNil(SDKOffer.version(ofBranch: $0, prefix: "sdk/"), $0) }
        let statuses = [SDKSourceStatus(name: "Disabled", url: "https://example.invalid/disabled.git", enabled: false, branches: ["sdk/iPhoneOS99.0"]), SDKSourceStatus(name: "Enabled", url: "https://example.invalid/sdks.git", enabled: true, branches: ["main", "sdk/iPhoneOS17.4"])]
        XCTAssertEqual(SDKOffer.offers(from: statuses).map(\.version), ["17.4"])
    }

    func testMissingSDKFetchesNewestCompatibleAndResumesWithoutRefetching() async throws {
        let home = try TemporaryHome(self), calls = EventLog(), events = EventLog(), installer = FakeInstaller(installRoot: home.layout.installRoot)
        let supplier = FixtureSDKSupplier(layout: home.layout, available: SDKOffers(offers: [offer("17.2"), offer("18.5"), offer("17.4")]), log: calls)
        let request = ToolchainSetupRequest(source: .appleCatalog(productID: Self.release.productID))
        let failing = ToolchainService(layout: home.layout, backend: FakeBackend(failPrepare: true, products: [Self.release]), supplier: supplier)
        await assertApelinErrorAsync(.unavailable) { try await failing.setup(failing.prepare(request), taskID: TaskID("first"), installer: installer, reporter: events.reporter) }
        XCTAssertEqual(calls.last("fetch")?.stringValue, "17.4"); XCTAssertEqual(SDKStore(layout: home.layout).list().map(\.version), ["17.4"]); XCTAssertTrue(installer.installed.isEmpty)
        let transfer = try XCTUnwrap(events.events.first { $0.0 == "progress" && $0.1?["phase"]?.stringValue == "fetching" && $0.1?["total"] != nil }?.1)
        XCTAssertEqual(transfer["stage"]?.stringValue, "sdk"); XCTAssertEqual(transfer["completed"]?.doubleValue, 256); XCTAssertEqual(transfer["total"]?.doubleValue, 512)

        let service = ToolchainService(layout: home.layout, backend: FakeBackend(products: [Self.release]), supplier: supplier)
        let record = try await service.setup(service.prepare(request), taskID: TaskID("resumed"), installer: installer, reporter: .silent)
        XCTAssertEqual(record.selfTestSDK, "17.4"); XCTAssertEqual(record.components.first?.selfCheckPassed, true); XCTAssertEqual(calls.kinds, ["list", "fetch"])
    }

    func testSwiftMajorSelectionMislabeledDownloadAndSourceFailureGuards() async throws {
        var swiftRelease = Self.release; swiftRelease.version = "27.0"; swiftRelease.newestSDK = "27"
        let offers = [offer("18.5"), offer("27.0"), offer("27.1"), offer("28.0")]
        XCTAssertEqual(ToolchainService.newestReadable(offers, version: \.version, for: swiftRelease, swift: true)?.version, "27.1")
        XCTAssertNil(ToolchainService.newestReadable([offer("18.5")], version: \.version, for: swiftRelease, swift: true))

        // Branch name cannot override SDKSettings.json; incompatible/offline sources, unsupported Swift, and cancellation all fail cleanly.
        try await expectFailure(.badRequest, containing: "holds iPhoneOS 18.5", product: swiftRelease, components: [.c, .swift], available: SDKOffers(offers: offers), actualVersion: "18.5")
        for (available, expected) in [(SDKOffers(offers: [offer("18.5")]), ApelinError.Code.badRequest), (SDKOffers(problems: ["Fixture: offline"]), .unavailable)] {
            let result = try await expectFailure(expected, containing: "up to 17.4", available: available); XCTAssertEqual(result.calls.kinds, ["list"])
        }
        var noSwift = Self.release; noSwift.supportsSwift = false
        let noSwiftResult = try await expectFailure(.badRequest, containing: "Swift is not available", product: noSwift, components: [.c, .swift], available: SDKOffers(offers: [offer("17.4")]))
        XCTAssertTrue(noSwiftResult.calls.kinds.isEmpty)

        let cancelled = try await expectFailure(.cancelled, available: SDKOffers(offers: [offer("17.4")])) { reporter in reporter.cancellation.cancel(); try reporter.checkCancelled() }
        XCTAssertTrue(SDKStore(layout: cancelled.home.layout).list().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelled.home.layout.toolchainJobs.appendingPathComponent(ToolchainService.jobKey(product: Self.release, components: [.c])).path))
    }
}
