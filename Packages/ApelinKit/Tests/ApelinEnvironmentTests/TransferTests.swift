import ApelinCore
@testable import ApelinEnvironment
import ApelinGit
import ApelinProject
@testable import ApelinProtocol
import CryptoKit
import Foundation
import XCTest

// MARK: - FakeBackend transfer hooks

extension FakeBackend {
    static let unsupportedVersion = "9.9"

    private func prepared(_ tree: URL, version: String = FakeBackend.newest.version) -> PreparedToolchain {
        var product = FakeBackend.newest; product.version = version
        let facts = #"{"retargetSchemeVersion": 2, "sourceSHA256": "\#(String(repeating: "ab", count: 32))", "minimumOS": "16.0"}"#
        return PreparedToolchain(id: Self.id, product: product, components: [.c], tree: tree, files: ["usr/bin/clang": "digest"], installRelativePath: "usr/lib/apelin/toolchains/\(Self.id)", manifest: Data(facts.utf8))
    }

    func exportTree(installed: URL, into destination: URL) throws -> PreparedToolchain {
        guard FileManager.default.contents(atPath: installed.appendingPathComponent("usr/bin/clang").path) == Self.tool else { throw ApelinError(.conflict, "the installed toolchain was changed") }
        try FileManager.default.copyItem(at: installed, to: destination); return prepared(destination)
    }

    func importTree(_ tree: URL) throws -> PreparedToolchain {
        guard FileManager.default.contents(atPath: tree.appendingPathComponent("usr/bin/clang").path) == Self.tool else { throw ApelinError(.badRequest, "the toolchain's files do not match its manifest") }
        return prepared(tree)
    }

    func importRefusal(_ toolchain: TransferToolchain) -> String? {
        toolchain.record.version == Self.unsupportedVersion ? "Command Line Tools 9.9 is not a release this Apelin supports." : nil
    }
}

// MARK: - TransferTests

final class TransferTests: XCTestCase {
    private func device(roothide: Bool = false, registerSDK: Bool = true, bootstrapped: Bool = false) async throws -> TemporaryHome {
        let home = try TemporaryHome(self, roothide: roothide)
        if bootstrapped {
            try writeFile("1900", to: URL(fileURLWithPath: home.layout.installRoot).appendingPathComponent(".thebootstrapped"))
        }
        try home.layout.make(home.layout.environment); try JSONFile.write(SDKSourceList(), to: home.layout.sdkSources)
        if registerSDK {
            try await home.registerSDK()
        }
        return home
    }

    private func service(_ home: TemporaryHome, backend: FakeBackend = FakeBackend()) -> TransferService {
        TransferService(layout: home.layout, toolchains: ToolchainService(layout: home.layout, backend: backend), sdk: SDKManager(layout: home.layout))
    }

    private func export(_ home: TemporaryHome, _ kind: TransferKind, _ id: String, log: EventLog = EventLog()) async throws -> TransferExport {
        let transfers = service(home), prepared = try transfers.prepareExport(TransferExportRequest(kind: kind, id: id, createdBy: "Apelin 0.1.0 (1)"))
        return try await transfers.export(prepared, staging: home.layout.makeStaging("export-\(UUID().uuidString)"), reporter: log.reporter)
    }

    private func descriptor(_ path: String) throws -> OwnedDescriptor {
        let raw = open(path, O_RDONLY | O_CLOEXEC); guard raw >= 0 else { throw ApelinError(.notFound, path) }; return OwnedDescriptor(adopting: raw)
    }

    private func importFile(_ path: String, on home: TemporaryHome, named fileName: String? = nil, projectName: String? = nil, backend: FakeBackend = FakeBackend(), installer: FakeInstaller? = nil, log: EventLog = EventLog()) async throws -> JSONValue {
        let transfers = service(home, backend: backend), prepared = try transfers.prepareImport(TransferImportRequest(source: .file(DescriptorSlot(index: 0)), fileName: fileName ?? (path as NSString).lastPathComponent, projectName: projectName), descriptors: [descriptor(path)])
        return try await transfers.runImport(prepared, staging: home.layout.makeStaging("import-\(UUID().uuidString)"), taskID: TaskID("import"), installer: installer ?? FakeInstaller(installRoot: home.layout.installRoot), reporter: log.reporter)
    }

    private func importDecoded<T: Decodable>(_ type: T.Type, key: String, _ path: String, on home: TemporaryHome, projectName: String? = nil, installer: FakeInstaller? = nil, log: EventLog = EventLog()) async throws -> T {
        let result = try await importFile(path, on: home, projectName: projectName, installer: installer, log: log)
        return try XCTUnwrap(result[key]).decode(type)
    }

    private func inspect(_ path: String, on home: TemporaryHome, named fileName: String? = nil) throws -> TransferInspection {
        try service(home).inspect(TransferInspectRequest(source: .file(DescriptorSlot(index: 0)), fileName: fileName ?? (path as NSString).lastPathComponent), descriptors: [descriptor(path)])
    }

    private func setUpToolchain(_ home: TemporaryHome) async throws -> ToolchainRecord {
        let toolchains = ToolchainService(layout: home.layout, backend: FakeBackend())
        return try await toolchains.setup(toolchains.prepare(ToolchainSetupRequest()), taskID: TaskID("setup"), installer: FakeInstaller(installRoot: home.layout.installRoot), reporter: .silent)
    }

    private func craft(_ manifest: TransferManifest, payload: [(String, Data?)], on home: TemporaryHome, named name: String) throws -> URL {
        let entries = try [ArchiveFixture.Entry(name: TransferManifest.fileName, data: JSONCoding.encode(manifest))] + payload.map { p, d in d.map { ArchiveFixture.Entry(name: p, data: $0) } ?? ArchiveFixture.Entry(name: p, directory: true) }
        let url = home.home.appendingPathComponent(name); try ArchiveFixture.write(entries, kind: .tarZstd, to: url); return url
    }

    private func sdkManifest(_ members: [TransferMember]) -> TransferManifest {
        TransferManifest(kind: .sdk, id: "iphoneos99.0-00000000", name: "iPhoneOS 99.0", createdBy: "test", members: members, sdk: TransferSDK(record: SDKRecord(id: "iphoneos99.0-00000000", canonicalName: "iphoneos99.0", version: "99.0", path: "")))
    }

    private static func sha(_ data: Data) -> String {
        TransferDigest.hex(SHA256.hash(data: data))
    }

    private func makeProject(_ home: TemporaryHome, name: String = "Hello Tweak", id: String = "8a6f3c1e-0000-4000-8000-0000000000aa") throws -> URL {
        let root = home.layout.data.projects.appendingPathComponent(name, isDirectory: true), repository = try GitRepository.create(at: root)
        let desc = "{\n  \"schemaVersion\": 1,\n  \"projectID\": \"\(id)\",\n  \"environment\": {\"toolchain\": {\"id\": \"missing-toolchain\", \"digest\": \"sha256:0\"}, \"sdk\": {\"id\": \"missing-sdk\", \"digest\": \"sha256:0\"}}\n}\n"
        try [("apelin-project.json", desc), ("main.c", "int main(void) { return 0; }\n"), (".gitignore", "build/\n*.o\n")].forEach { try writeFile($1, to: root.appendingPathComponent($0)) }
        try repository.stage(["apelin-project.json", "main.c", ".gitignore"]); _ = try repository.commit(message: "Start", author: GitSignature(name: "A", email: "a@apelin.invalid"))
        try [("new.c", "// new\n"), ("build/out.bin", "junk"), ("main.o", "obj"), (".DS_Store", "x"), (".git/hooks/pre-commit", "#!/bin/sh\nexit 1\n")].forEach { try writeFile($1, to: root.appendingPathComponent($0)) }
        try repository.setLocalConfigValue("https://example.invalid/hello.git", for: "remote.origin.url"); try repository.setLocalConfigValue("/tmp/evil", for: "core.fsmonitor")
        return root
    }

    // MARK: SDK

    func testSDKTransferRoundTripDuplicateAndKindChecks() async throws {
        let first = try await device(), second = try await device(registerSDK: false), record = try XCTUnwrap(SDKStore(layout: first.layout).list().first)
        let log = EventLog(), exported = try await export(first, .sdk, record.id, log: log)
        XCTAssertEqual(exported.fileName, "iPhoneOS 99.0 SDK.apesdk"); XCTAssertEqual(exported.exportedPath, "sdk-\(record.id)/iPhoneOS 99.0 SDK.apesdk")
        XCTAssertTrue(exported.path.hasPrefix(first.layout.exports.path + "/")); XCTAssertEqual(exported.summary.kind, .sdk)
        XCTAssertEqual(exported.summary.sdk?.record.path, ""); XCTAssertEqual(exported.summary.createdBy, "Apelin 0.1.0 (1)")
        XCTAssertEqual(log.events.filter { $0.0 == "stage" }.compactMap { $0.1?["stage"]?.stringValue }, ["collecting", "hashing", "packing", "verifying"])
        XCTAssertEqual(try (FileManager.default.attributesOfItem(atPath: exported.path)[.size] as? NSNumber)?.int64Value, exported.size)

        let inspection = try inspect(exported.path, on: second)
        XCTAssertTrue(inspection.importable, "\(inspection.problems)"); XCTAssertEqual(inspection.summary.id, record.id); XCTAssertEqual(inspection.fileSize, exported.size)

        // Wrong extension, unexpected kind, and exported-folder lookup / path bounds.
        ["Tools.apetc", "Tools.zip"].forEach { bad in assertApelinError(.badRequest) { try self.inspect(exported.path, on: second, named: bad) } }
        assertApelinError(.badRequest) { try self.service(second).prepareImport(TransferImportRequest(source: .file(DescriptorSlot(index: 0)), fileName: exported.fileName, kind: .toolchain), descriptors: [self.descriptor(exported.path)]) }
        XCTAssertEqual(try service(first).inspect(TransferInspectRequest(source: .exported(path: exported.exportedPath)), descriptors: []).summary.id, record.id)
        XCTAssertEqual(try service(first).inspect(TransferInspectRequest(source: .exported(path: "sdk-\(record.id)")), descriptors: []).summary.id, record.id)
        XCTAssertThrowsError(try service(first).inspect(TransferInspectRequest(source: .exported(path: "../SDKs/x")), descriptors: []))

        let imported = try await importDecoded(SDKRecord.self, key: "sdk", exported.path, on: second)
        XCTAssertEqual(imported.id, record.id); XCTAssertEqual(imported.digest, record.digest); XCTAssertEqual(imported.targets, record.targets)
        XCTAssertTrue(imported.origin?.hasPrefix("transfer iPhoneOS 99.0 SDK.apesdk") == true); XCTAssertEqual(SDKStore(layout: second.layout).list().map(\.id), [record.id])

        let again = try inspect(exported.path, on: second); XCTAssertFalse(again.importable); XCTAssertEqual(again.existingID, record.id)
        await assertApelinErrorAsync(.conflict) { try await self.importFile(exported.path, on: second) }
    }

    // MARK: Toolchain

    func testToolchainTransferRoundTripDuplicateAndSelfTestRollback() async throws {
        let first = try await device(), record = try await setUpToolchain(first), exported = try await export(first, .toolchain, record.id), facts = try XCTUnwrap(exported.summary.toolchain)
        XCTAssertEqual(exported.fileName, "Command Line Tools 27.0.apetc"); XCTAssertNil(facts.record.path); XCTAssertNil(facts.record.installationID)
        XCTAssertEqual(facts.bootstrap, "rootless"); XCTAssertEqual(facts.retargetScheme, 2)

        let second = try await device(), installer = FakeInstaller(installRoot: second.layout.installRoot), log = EventLog()
        XCTAssertTrue(try inspect(exported.path, on: second).importable)
        let imported = try await importDecoded(ToolchainRecord.self, key: "toolchain", exported.path, on: second, installer: installer, log: log)
        XCTAssertEqual(imported.id, record.id); XCTAssertEqual(imported.installationID, "inst-1"); XCTAssertEqual(imported.path, second.layout.installRoot + "/usr/lib/apelin/toolchains/" + FakeBackend.id)
        XCTAssertEqual(imported.components, [ToolchainComponent(kind: .c, selfCheckPassed: true)]); XCTAssertEqual(installer.installed.map(\.packageID), ["wiki.qaq.apelin.toolchain.\(FakeBackend.id)"])
        XCTAssertEqual(log.events.filter { $0.0 == "stage" }.compactMap { $0.1?["stage"]?.stringValue }, ["reading", "packaging", "installing", "validating"])
        XCTAssertEqual(ToolchainService(layout: second.layout, backend: FakeBackend()).status(activeTasks: []).toolchains.map(\.id), [record.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.layout.toolchainJobs.appendingPathComponent("import-\(FakeBackend.id)").path))

        let again = try inspect(exported.path, on: second); XCTAssertEqual(again.existingID, record.id); XCTAssertFalse(again.importable)
        await assertApelinErrorAsync(.conflict) { try await self.importFile(exported.path, on: second) }

        // Failed self-test rolls back the bridge install and registers nothing.
        let third = try await device(), failInstaller = FakeInstaller(installRoot: third.layout.installRoot)
        await assertApelinErrorAsync(.internal) { try await self.importFile(exported.path, on: third, backend: FakeBackend(failSelfTest: true), installer: failInstaller) }
        XCTAssertEqual(failInstaller.removed, ["inst-1"]); XCTAssertTrue(ToolchainRegistry.load(third.layout).toolchains.isEmpty)
    }

    func testToolchainCrossBootstrapAndRefusals() async throws {
        let first = try await device(), exported = try await export(first, .toolchain, setUpToolchain(first).id)

        // Rootless export imported on roothide is repackaged for roothide.
        let roothide = try await device(roothide: true), rhInspect = try inspect(exported.path, on: roothide)
        XCTAssertTrue(roothide.layout.isRoothide); XCTAssertTrue(rhInspect.importable, "\(rhInspect.problems)")
        XCTAssertTrue(rhInspect.notes.contains { $0.contains("packaged again for this roothide one") }, "\(rhInspect.notes)")
        let rhInstaller = FakeInstaller(installRoot: roothide.layout.installRoot), rhLog = EventLog()
        _ = try await importFile(exported.path, on: roothide, installer: rhInstaller, log: rhLog)
        XCTAssertEqual(rhInstaller.installed.count, 1); XCTAssertEqual(rhLog.last("artifact")?["packageID"]?.stringValue, "wiki.qaq.apelin.toolchain.\(FakeBackend.id)")

        // roothide Bootstrap refuses toolchain import before anything is installed (issue #35).
        let bootstrap = try await device(roothide: true, bootstrapped: true), bsInspect = try inspect(exported.path, on: bootstrap), bsInstaller = FakeInstaller(installRoot: bootstrap.layout.installRoot)
        XCTAssertFalse(bsInspect.importable); XCTAssertEqual(bsInspect.problems, [HostSigning.bootstrapRefusal])
        await assertApelinErrorAsync(.badRequest) { try await self.importFile(exported.path, on: bootstrap, installer: bsInstaller) }
        XCTAssertTrue(bsInstaller.installed.isEmpty)

        // Unsupported release version is refused before reading payload.
        let fresh = try await device()
        var oldRecord = ToolchainRecord(id: FakeBackend.id, version: FakeBackend.unsupportedVersion, components: [ToolchainComponent(kind: .c, selfCheckPassed: true)]); oldRecord.contentDigest = "x"
        let manifest = TransferManifest(kind: .toolchain, id: FakeBackend.id, name: "Command Line Tools 9.9", createdBy: "test", members: [TransferMember(path: "usr", kind: .directory)], toolchain: TransferToolchain(record: oldRecord, retargetScheme: 2, productID: "001", sourceSHA256: "ab", bootstrap: "rootless", architecture: "iphoneos-arm64", minimumOS: "16.0"))
        let oldFile = try craft(manifest, payload: [("payload/usr", nil)], on: fresh, named: "Old.apetc"), oldInspect = try inspect(oldFile.path, on: fresh)
        XCTAssertFalse(oldInspect.importable); XCTAssertEqual(oldInspect.problems.first, "Command Line Tools 9.9 is not a release this Apelin supports.")
        await assertApelinErrorAsync(.badRequest) { try await self.importFile(oldFile.path, on: fresh) }
    }

    // MARK: Damaged and hostile files

    func testDamagedAndHostileTransferFilesAreRefused() async throws {
        let home = try await device(registerSDK: false), original = Data(#"{"CanonicalName": "iphoneos99.0"}"#.utf8), tampered = Data(#"{"CanonicalName": "iphoneos66.6"}"#.utf8)
        let badDigest = try craft(sdkManifest([TransferMember(path: "SDKSettings.json", kind: .file, size: Int64(original.count), sha256: Self.sha(original))]), payload: [("payload/SDKSettings.json", tampered)], on: home, named: "Bad.apesdk")
        XCTAssertTrue(try inspect(badDigest.path, on: home).importable)
        await assertApelinErrorAsync(.badRequest, containing: "damaged or was changed") { try await self.importFile(badDigest.path, on: home) }
        XCTAssertTrue(SDKStore(layout: home.layout).list().isEmpty)

        // Inspect-time refusals: path escapes, outward symlinks, future format versions, non-transfer archives.
        let data = Data("x".utf8), sha = Self.sha(data)
        var newer = sdkManifest([]); newer.formatVersion = TransferManifest.currentFormatVersion + 1
        let inspectBad: [URL] = try ["../escape", "/etc/escape", "a/../../escape"].enumerated().map { idx, path in
            try craft(sdkManifest([TransferMember(path: path, kind: .file, size: 1, sha256: sha)]), payload: [("payload/" + path, data)], on: home, named: "Escape\(idx).apesdk")
        } + [craft(sdkManifest([TransferMember(path: "out", kind: .link, target: "../../etc")]), payload: [], on: home, named: "Link.apesdk"), craft(newer, payload: [], on: home, named: "Newer.apesdk")]
        let plain = home.home.appendingPathComponent("Plain.apesdk"); try ArchiveFixture.write([ArchiveFixture.Entry(name: "README", data: Data("hi".utf8))], kind: .tarZstd, to: plain)
        (inspectBad + [plain]).forEach { url in assertApelinError(.badRequest) { try self.inspect(url.path, on: home) } }

        // Import-time refusals: unlisted extra payload member or missing listed member.
        let listed = sdkManifest([TransferMember(path: "a", kind: .file, size: 1, sha256: sha)])
        for (name, payload) in [("Extra.apesdk", [("payload/a", data), ("payload/b", data)]), ("Missing.apesdk", [])] as [(String, [(String, Data?)])] {
            let url = try craft(listed, payload: payload, on: home, named: name)
            await assertApelinErrorAsync(.badRequest) { try await self.importFile(url.path, on: home) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.home.appendingPathComponent("escape").path))
    }

    // MARK: Project

    func testProjectTransferHistorySanitizationRenamingAndNestedRepoRefusal() async throws {
        let first = try await device(), oldID = "8a6f3c1e-0000-4000-8000-0000000000aa", root = try makeProject(first), head = try GitRepository(at: root).head().commit
        let exported = try await export(first, .project, "Hello Tweak"), project = try XCTUnwrap(exported.summary.project)
        XCTAssertEqual(exported.fileName, "Hello Tweak.apeproj"); XCTAssertEqual(project.projectID, oldID); XCTAssertTrue(project.includesRepository); XCTAssertEqual(project.remoteURL, "https://example.invalid/hello.git")
        XCTAssertEqual(try service(first).inspect(TransferInspectRequest(source: .exported(path: exported.exportedPath)), descriptors: []).summary.kind, .project)

        let paths = try Set(TransferArchiveReader().manifest(.path(exported.path)).members.map(\.path))
        XCTAssertEqual(Set(["main.c", "new.c", ".gitignore", ".git/HEAD"]).subtracting(paths), [])
        XCTAssertEqual(Set(["build", "build/out.bin", "main.o", ".DS_Store", ".git/hooks", ".git/hooks/pre-commit", ".git/config"]).intersection(paths), [])

        let second = try await device(), inspection = try inspect(exported.path, on: second)
        XCTAssertTrue(inspection.importable); XCTAssertEqual(inspection.suggestedName, "Hello Tweak")
        let imported = try await importDecoded(TransferProjectResult.self, key: "project", exported.path, on: second)
        XCTAssertEqual(imported.name, "Hello Tweak"); XCTAssertEqual(imported.previousProjectID, oldID); XCTAssertNotEqual(imported.projectID, oldID); XCTAssertTrue(imported.includesRepository)

        let placed = second.layout.data.projects.appendingPathComponent("Hello Tweak")
        let description = try Data(contentsOf: placed.appendingPathComponent("apelin-project.json")), sent = try String(contentsOf: root.appendingPathComponent("apelin-project.json"), encoding: .utf8)
        XCTAssertEqual(description, ProjectManifestFormat.formatted(Data(sent.replacingOccurrences(of: oldID, with: imported.projectID).utf8)))
        XCTAssertFalse(String(decoding: description, as: UTF8.self).contains(oldID)); XCTAssertEqual(try String(contentsOf: placed.appendingPathComponent("new.c"), encoding: .utf8), "// new\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: placed.appendingPathComponent(".git/hooks/pre-commit").path))
        let repo = try GitRepository(at: placed)
        XCTAssertEqual(repo.head().commit, head); XCTAssertEqual(repo.remoteURL(), "https://example.invalid/hello.git"); XCTAssertNil(repo.localConfigValue("core.fsmonitor"))
        XCTAssertEqual(ProjectLocator(layout: second.layout).all().first?.projectID, imported.projectID)

        // Repeated imports auto-number, reject taken explicit names, and accept explicit free names.
        let secondImport = try await importDecoded(TransferProjectResult.self, key: "project", exported.path, on: second)
        XCTAssertEqual(secondImport.name, "Hello Tweak 2"); XCTAssertEqual(try inspect(exported.path, on: second).suggestedName, "Hello Tweak 3")
        await assertApelinErrorAsync(.conflict) { try await self.importFile(exported.path, on: second, projectName: "Hello Tweak") }
        let renamed = try await importDecoded(TransferProjectResult.self, key: "project", exported.path, on: second, projectName: "Copy"); XCTAssertEqual(renamed.name, "Copy")

        // A project carrying a nested `.GIT` repository inside itself is refused.
        let desc = Data(#"{"projectID": "p-1"}"#.utf8), cfg = Data("[core]\n\tfsmonitor = /tmp/evil\n".utf8)
        let nestedManifest = TransferManifest(kind: .project, id: "p-1", name: "Nested", createdBy: "test", members: [
            TransferMember(path: "apelin-project.json", kind: .file, size: Int64(desc.count), sha256: Self.sha(desc)),
            TransferMember(path: "vendor", kind: .directory), TransferMember(path: "vendor/.GIT", kind: .directory),
            TransferMember(path: "vendor/.GIT/config", kind: .file, size: Int64(cfg.count), sha256: Self.sha(cfg)),
        ], project: TransferProject(projectID: "p-1", name: "Nested"))
        let nested = try craft(nestedManifest, payload: [("payload/apelin-project.json", desc), ("payload/vendor", nil), ("payload/vendor/.GIT", nil), ("payload/vendor/.GIT/config", cfg)], on: second, named: "Nested.apeproj")
        await assertApelinErrorAsync(.badRequest) { try await self.importFile(nested.path, on: second) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.layout.data.projects.appendingPathComponent("Nested").path))
    }

    func testProjectIgnoreRulesWithAndWithoutGit() async throws {
        let home = try await device(registerSDK: false), root = try makeProject(home), repository = try GitRepository(at: root)
        try writeFile("contents", to: root.appendingPathComponent("tracked/keep.bin")); try repository.stage(["tracked/keep.bin"])
        try [(".gitignore", "build/\n*.o\ntracked/\ncache/*\n!cache/keep.txt\nblocked/\n!blocked/keep.txt\n/root-only.txt\n*.tmp\n\\#literal\nescaped\\ name\n"), (".git/info/exclude", "local.secret\n"), ("deep/.gitignore", "*.log\n!keep.log\n/generated/\n")].forEach { try writeFile($1, to: root.appendingPathComponent($0)) }
        try ["tracked/drop.bin", "cache/drop.txt", "cache/keep.txt", "blocked/keep.txt", "root-only.txt", "deep/root-only.txt", "local.secret", "#literal", "escaped name", "line\nbreak.tmp", "deep/drop.log", "deep/keep.log", "deep/generated/file.c", "deep/nested/generated/file.c"].forEach { try writeFile("contents", to: root.appendingPathComponent($0)) }
        let exported = try await export(home, .project, "Hello Tweak"), paths = try Set(TransferArchiveReader().manifest(.path(exported.path)).members.map(\.path))
        XCTAssertEqual(Set(["tracked/keep.bin", "cache/keep.txt", "deep/root-only.txt", "deep/keep.log", "deep/nested/generated/file.c", "deep/.gitignore"]).subtracting(paths), [])
        XCTAssertEqual(Set(["tracked/drop.bin", "cache/drop.txt", "blocked", "root-only.txt", "local.secret", "#literal", "escaped name", "line\nbreak.tmp", "deep/drop.log", "deep/generated"]).intersection(paths), [])
        let other = try await device(registerSDK: false); _ = try await importFile(exported.path, on: other)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.layout.data.projects.appendingPathComponent("Hello Tweak/cache/keep.txt").path))

        // Without `.git`, ignore rules still apply and `apelin-project.json` is never dropped.
        let plainHome = try await device(registerSDK: false), plainRoot = try makeProject(plainHome)
        try FileManager.default.removeItem(at: plainRoot.appendingPathComponent(".git"))
        try [(".gitignore", "*.json\n*.o\nbuild/\nnew.c\n"), ("junk.json", "{}"), ("Sources/.gitignore", "*.cache\n!keep.cache\n"), ("Sources/keep.cache", "keep"), ("Sources/drop.cache", "drop")].forEach { try writeFile($1, to: plainRoot.appendingPathComponent($0)) }
        let plainExport = try await export(plainHome, .project, "Hello Tweak"), plainPaths = try Set(TransferArchiveReader().manifest(.path(plainExport.path)).members.map(\.path))
        XCTAssertEqual(Set(["apelin-project.json", "main.c", "Sources/keep.cache"]).subtracting(plainPaths), [])
        XCTAssertEqual(Set(["junk.json", "main.o", "build", "new.c", ".git", "Sources/drop.cache"]).intersection(plainPaths), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: plainRoot.appendingPathComponent(".git").path)); XCTAssertFalse(try XCTUnwrap(plainExport.summary.project).includesRepository)
        let plainOther = try await device(registerSDK: false); _ = try await importFile(plainExport.path, on: plainOther)
        XCTAssertNotNil(ProjectLocator(layout: plainOther.layout).all().first)
    }

    func testLargeProjectProgressCancellationAndSourceSymlinkRace() async throws {
        func assertCleanExports(_ home: TemporaryHome, _ label: String) {
            let files = (try? FileManager.default.subpathsOfDirectory(atPath: home.layout.exports.path)) ?? []
            XCTAssertFalse(files.contains { $0.hasSuffix(".partial") || $0.hasSuffix(".apeproj") }, label)
        }

        let home = try await device(registerSDK: false), root = try makeProject(home), file = root.appendingPathComponent("large.bin")
        try Data(repeating: 0xA5, count: 16 << 20).write(to: file)

        var bytesBeforeCancel: Int64 = 0
        assertApelinError(.cancelled) { try TransferDigest.file(file) { count in bytesBeforeCancel = count; throw ApelinError(.cancelled, "cancelled") } }
        XCTAssertEqual(bytesBeforeCancel, 1 << 20)

        let log = EventLog(), exported = try await export(home, .project, "Hello Tweak", log: log)
        for stage in ["collecting", "hashing", "packing", "verifying"] {
            let samples = log.events.filter { $0.0 == "progress" && $0.1?["stage"]?.stringValue == stage }.compactMap(\.1), completed = samples.compactMap { $0["completed"]?.doubleValue }
            XCTAssertFalse(completed.isEmpty, stage); XCTAssertEqual(completed, completed.sorted(), stage); XCTAssertEqual(completed.first, 0, stage)
            if stage != "collecting" {
                let totals = samples.compactMap { $0["total"]?.doubleValue }; XCTAssertEqual(Set(totals).count, 1, stage); XCTAssertEqual(completed.last, totals.last, stage)
            }
        }
        XCTAssertTrue(log.events.contains { $0.0 == "progress" && $0.1?["stage"]?.stringValue == "hashing" && ($0.1?["completed"]?.doubleValue ?? 0) > 0 && ($0.1?["completed"]?.doubleValue ?? 0) < ($0.1?["total"]?.doubleValue ?? 0) })
        let other = try await device(registerSDK: false); _ = try await importFile(exported.path, on: other)
        XCTAssertEqual(try TransferDigest.file(other.layout.data.projects.appendingPathComponent("Hello Tweak/large.bin")).sha256, try TransferDigest.file(file).sha256)
        try FileManager.default.removeItem(at: URL(fileURLWithPath: exported.path).deletingLastPathComponent())

        for stage in ["collecting", "hashing", "packing", "verifying"] {
            let cancellation = CancellationFlag(), transfers = service(home), prepared = try transfers.prepareExport(TransferExportRequest(kind: .project, id: "Hello Tweak"))
            let reporter = TaskReporter(cancellation: cancellation) { kind, payload in
                guard kind == "progress", payload?["stage"]?.stringValue == stage, (payload?["completed"]?.doubleValue ?? 0) > 0 else { return }
                cancellation.cancel()
            }
            await assertApelinErrorAsync(.cancelled) { try await transfers.export(prepared, staging: home.layout.makeStaging("cancel-\(stage)"), reporter: reporter) }
            assertCleanExports(home, stage)
        }
        _ = try await export(home, .project, "Hello Tweak")

        // Replacing a source directory with an outside symlink between stages is refused.
        for stage in ["hashing", "packing"] {
            let raceHome = try await device(registerSDK: false), raceRoot = try makeProject(raceHome)
            let source = raceRoot.appendingPathComponent("source"), outside = raceHome.inbox.appendingPathComponent("outside")
            try writeFile("same bytes", to: source.appendingPathComponent("file.txt")); try writeFile("same bytes", to: outside.appendingPathComponent("file.txt"))
            let reporter = TaskReporter { kind, payload in
                guard kind == "stage", payload?["stage"]?.stringValue == stage else { return }
                try? FileManager.default.moveItem(at: source, to: raceRoot.appendingPathComponent("original")); try? FileManager.default.createSymbolicLink(at: source, withDestinationURL: outside)
            }
            let transfers = service(raceHome), prepared = try transfers.prepareExport(TransferExportRequest(kind: .project, id: "Hello Tweak"))
            await assertApelinErrorAsync(.conflict) { try await transfers.export(prepared, staging: raceHome.layout.makeStaging("changed-source"), reporter: reporter) }
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: source.path), outside.path); assertCleanExports(raceHome, stage)
        }
    }
}
