@testable import ApelinBuild
import ApelinCore
import ApelinDebArchive
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class BuildWorkerTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = try scratchDirectory()
    }

    override func tearDownWithError() throws {
        if let scratch {
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    func testEmptyWorkspaceNeedsNoEnvironmentAndNeverOverwritesAProject() throws {
        let (_, worker) = try makeWorker(in: scratch, installRoot: "/nonexistent", extensions: false)
        let template = try XCTUnwrap(worker.extensionList().extensions.first { $0.kind == .workspace }?.templates.first)
        XCTAssertEqual(template.byteCount, 0)
        let request = ProjectCreateRequest(templateID: template.id, name: "Empty Workspace")
        let created = try worker.projectCreate(request)
        XCTAssertNil(created.baseline)
        XCTAssertEqual(try worker.store.root(of: created.projectID).name, request.name)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: created.path).sorted(), [".git", "apelin-project.json"])
        XCTAssertEqual(try String(contentsOfFile: created.path + "/.git/HEAD", encoding: .utf8), "ref: refs/heads/main\n")
        XCTAssertThrowsError(try worker.projectCreate(request))
        XCTAssertThrowsError(try worker.projectCreate(ProjectCreateRequest(templateID: template.id, name: "../outside")))
    }

    func testCatalogReportsTemplateSourceSizesWithoutAnEnvironment() throws {
        let (_, worker) = try makeWorker(in: scratch, installRoot: "/nonexistent")
        for item in worker.extensionList().extensions where item.kind != .workspace && item.problems.isEmpty {
            for template in item.templates {
                let (found, _, definition) = try XCTUnwrap(Repository.catalog.template(template.id))
                let files = try XCTUnwrap(FileManager.default.enumerator(at: found.root.appendingPathComponent(definition.directory), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])).compactMap { $0 as? URL }
                let expected = try files.reduce(Int64(0)) { total, file in
                    let v = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    return total + (v.isRegularFile == true ? Int64(v.fileSize ?? 0) : 0)
                }
                XCTAssertEqual(template.byteCount, expected, template.id)
                XCTAssertGreaterThan(expected, 0)
            }
        }
    }

    func testCreateCheckBuildAsTheHostSeesIt() throws {
        let (home, worker) = try makeWorker(in: scratch, registry: requireMacRegistry())
        let list = worker.extensionList()
        XCTAssertTrue(list.extensions.contains { $0.id == "wiki.qaq.apelin.dev.tweak" && $0.kind == .tweak && $0.problems.isEmpty })
        let tweak = try XCTUnwrap(list.extensions.first { $0.id == "wiki.qaq.apelin.dev.tweak" }?.templates.first)
        XCTAssertEqual(tweak.id, "wiki.qaq.apelin.dev.tweak/objc-hook")
        XCTAssertEqual(tweak.parameters.first { $0.name == "filterBundles" }?.defaultValue, .array([.string("com.apple.springboard")]))

        let created = try worker.projectCreate(ProjectCreateRequest(templateID: tweak.id, name: "Worker Tweak", values: ["displayName": .string("Worker Tweak")]))
        XCTAssertEqual(created.baseline?.projectID, created.projectID)
        XCTAssertEqual(created.descriptionDigests?.build, created.baseline?.build.digest)
        XCTAssertEqual(created.descriptionDigests?.packaging, created.baseline?.packaging.digest)
        XCTAssertNotNil(try JSONValue(encoding: created)["descriptionDigests"]?["build"]?.stringValue)
        XCTAssertEqual(created.path, home.path + "/Documents/wiki.qaq.apelin/Projects/Worker Tweak")
        let check = try worker.projectCheck(ProjectCheckRequest(projectID: created.projectID))
        XCTAssertTrue(check.passed, "\(check.diagnostics)")
        XCTAssertEqual(check.descriptionDigests, created.descriptionDigests)

        let (taskID, events) = try runWorkerBuild(worker, BuildStartRequest(projectID: created.projectID, configuration: .debug))
        let last = try XCTUnwrap(events.last)
        XCTAssertEqual(events.state, "succeeded", "\(events.logLines.suffix(20))")
        XCTAssertTrue(last["artifactID"]?.stringValue == taskID.rawValue && last["buildID"]?.stringValue == taskID.rawValue && last["bootstrap"]?.stringValue == "rootless")
        XCTAssertEqual(events.stages, ["check", "compile", "link", "lipo", "dsym", "strip", "sign", "package", "verify"])
        XCTAssertFalse(events.logLines.contains { $0.contains("apelin-project.json") })

        let artifact = try events.artifact()
        XCTAssertTrue(artifact.digest == last["digest"]?.stringValue && artifact.projectID == created.projectID && artifact.packagingDigest == created.descriptionDigests?.packaging)
        let debPath = try XCTUnwrap(artifact.path)
        XCTAssertTrue(debPath.hasPrefix(home.path + "/Documents/wiki.qaq.apelin/Builds/"), debPath)
        XCTAssertEqual(try CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: debPath))), artifact.digest)
        XCTAssertTrue(try DebArchiveReader.contents(of: .path(debPath), contentsLimit: 0).members.contains("control.tar.gz"))
        let record = try ArtifactStore(store: worker.store).load(artifact.artifactID)
        XCTAssertEqual(record.loadCheck?.marker, "ApelinLoaded \(taskID.rawValue)")
        XCTAssertEqual(record.loadCheck?.dylibInstalledPath, "/var/jb/Library/MobileSubstrate/DynamicLibraries/WorkerTweak.dylib")

        // Resumed build clears the lost run's record and folder and restarts under the same task ID.
        let work = worker.store.workDirectory(projectID: created.projectID, buildID: taskID.rawValue)
        try Data("left by the lost run".utf8).write(to: work.appendingPathComponent("stale"))
        let resumed = BuildEvents()
        try worker.buildStart(BuildStartRequest(projectID: created.projectID, configuration: .debug), taskID: taskID, resumed: true) { resumed.append($0, $1, $2) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ArtifactStore(store: worker.store).url(of: taskID.rawValue).path))
        XCTAssertEqual(resumed.finished.wait(timeout: .now() + 120), .success)
        XCTAssertEqual(resumed.state, "succeeded", "\(resumed.logLines.suffix(20))")
        XCTAssertEqual(resumed.last?["buildID"]?.stringValue, taskID.rawValue)
        XCTAssertEqual(resumed.stages.first, "check")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("stale").path))
        XCTAssertEqual(try ArtifactStore(store: worker.store).load(taskID.rawValue).buildID, taskID.rawValue)

        let cancelled = BuildEvents(), second = TaskID.make()
        try worker.buildStart(BuildStartRequest(projectID: created.projectID), taskID: second) { cancelled.append($0, $1, $2) }
        worker.cancel(second)
        XCTAssertEqual(cancelled.finished.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(cancelled.state, "cancelled")
    }

    func testABuildApprovedForAnotherDescriptionStopsAtTheCheck() throws {
        let (_, worker) = try makeWorker(in: scratch, registry: requireMacRegistry())
        let project = try worker.projectCreate(ProjectCreateRequest(templateID: "wiki.qaq.apelin.dev.cli/c", name: "Approved"))
        let approved = try XCTUnwrap(project.descriptionDigests?.build)
        let manifest = URL(fileURLWithPath: project.path).appendingPathComponent("apelin-project.json")
        let formatted = try Data(contentsOf: manifest)
        XCTAssertEqual(ProjectManifestFormat.formatted(formatted), formatted)
        let oneLine = try Data((StrictJSON.parse(formatted).description + "\n").utf8)
        try oneLine.write(to: manifest)
        XCTAssertEqual(try worker.projectCheck(ProjectCheckRequest(projectID: project.projectID)).descriptionDigests, project.descriptionDigests)

        let (_, stale) = try runWorkerBuild(worker, BuildStartRequest(projectID: project.projectID, approvedBuildDigest: "sha256:" + String(repeating: "0", count: 64)), timeout: 60)
        XCTAssertEqual(stale.state, "failed")
        XCTAssertTrue(stale.last?["message"]?.stringValue?.contains("changed after it was approved") == true, "\(String(describing: stale.last))")
        XCTAssertEqual(stale.stages, ["check"])
        XCTAssertTrue(stale.payloads("artifact").isEmpty)
        XCTAssertEqual(try Data(contentsOf: manifest), oneLine)

        let (_, current) = try runWorkerBuild(worker, BuildStartRequest(projectID: project.projectID, approvedBuildDigest: approved))
        XCTAssertEqual(current.state, "succeeded", "\(current.logLines.suffix(20))")
        XCTAssertTrue(current.logLines.contains { $0.hasPrefix("formatted apelin-project.json") })
        XCTAssertEqual(try Data(contentsOf: manifest), formatted)
        XCTAssertEqual(try worker.projectCheck(ProjectCheckRequest(projectID: project.projectID)).descriptionDigests, project.descriptionDigests)
    }

    func testDistributionCheckWarnsAboutWhatTheTemplateLeft() throws {
        let (_, worker) = try makeWorker(in: scratch, registry: requireMacRegistry())
        let created = try worker.projectCreate(ProjectCreateRequest(templateID: "wiki.qaq.apelin.dev.app/uikit-objc", name: "Shipping"))
        func codes() throws -> Set<String> {
            let check = try worker.projectCheck(ProjectCheckRequest(projectID: created.projectID, purpose: .distribution))
            XCTAssertTrue(check.passed, "\(check.diagnostics)")
            let dist = check.diagnostics.filter { $0.code.hasPrefix("distribution.") }
            XCTAssertTrue(dist.allSatisfy { $0.severity == .warning })
            return Set(dist.map(\.code))
        }
        XCTAssertEqual(try codes(), ["distribution.package.name.template", "distribution.package.description.template", "distribution.package.author.template", "distribution.package.version.template", "distribution.package.id.local", "distribution.bundleID.local", "distribution.icon.missing"])
        XCTAssertFalse(try worker.projectCheck(ProjectCheckRequest(projectID: created.projectID)).diagnostics.contains { $0.code.hasPrefix("distribution.") })

        let root = URL(fileURLWithPath: created.path), manifest = root.appendingPathComponent("apelin-project.json")
        var text = try String(contentsOf: manifest, encoding: .utf8)
        for (old, new) in [("\"Apelin App\"", "\"Shipping Notes\""), ("Built on this device with Apelin.", "Notes that ship."), ("\"Apelin User\"", "\"Ada\""), ("\"0.0.1\"", "\"1.0.0\""), ("local.apelin.shipping", "wiki.example.shipping")] {
            XCTAssertTrue(text.contains(old), old)
            text = text.replacingOccurrences(of: old, with: new)
        }
        try text.write(to: manifest, atomically: true, encoding: .utf8)
        let plistURL = root.appendingPathComponent("Resources/Info.plist")
        var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any])
        plist["CFBundleIdentifier"] = "wiki.example.shipping"
        plist["CFBundleIcons"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": ["AppIcon60x60"]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL)
        XCTAssertEqual(try codes(), [])
    }

    func testDistributionBuildsDistinctBootstrapArtifacts() throws {
        let (_, worker) = try makeWorker(in: scratch, registry: requireMacRegistry())
        let project = try worker.projectCreate(ProjectCreateRequest(templateID: "wiki.qaq.apelin.dev.cli/c", name: "Distribution"))
        var digests = Set<String>()
        for target in BuildBootstrap.allCases {
            let (_, events) = try runWorkerBuild(worker, BuildStartRequest(projectID: project.projectID, configuration: .release, bootstrap: target))
            XCTAssertEqual(events.state, "succeeded", "\(events.logLines.suffix(20))")
            let artifact = try events.artifact(), path = try XCTUnwrap(artifact.path)
            let contents = try DebArchiveReader.contents(of: .path(path))
            XCTAssertEqual(artifact.bootstrap, target.rawValue)
            XCTAssertEqual(try contents.control().architecture, target == .rootless ? "iphoneos-arm64" : "iphoneos-arm64e")
            XCTAssertTrue(contents.files.contains(target == .rootless ? "/var/jb/usr/bin/Distribution" : "/usr/bin/Distribution"), "\(contents.files)")
            XCTAssertEqual(events.stages.last, "verify")
            XCTAssertEqual(try CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: path))), artifact.digest)
            digests.insert(artifact.digest)
        }
        XCTAssertEqual(digests.count, 2)
        for target in BuildBootstrap.allCases {
            let check = try worker.projectCheck(ProjectCheckRequest(projectID: project.projectID, purpose: .distribution, bootstrap: target))
            XCTAssertTrue(check.passed && check.diagnostics.contains { $0.code == "distribution.version.packaged" && $0.message.contains(target.rawValue) }, "\(check.diagnostics)")
        }
        let legacy = try JSONCoding.decode(BuildStartRequest.self, from: Data(#"{"projectID":"legacy","configuration":"debug"}"#.utf8))
        XCTAssertTrue(legacy.bootstrap == nil && legacy.approvedBuildDigest == nil)
    }
}
