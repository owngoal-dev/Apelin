@testable import ApelinBuild
import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class ExternalBuildTests: XCTestCase {
    private var scratch: URL!
    private var worker: BuildWorker!

    override func setUpWithError() throws {
        scratch = try scratchDirectory("apelin-external-build")
        // The Mac's own /bin/sh stands in for the bootstrap's.
        (_, worker) = try makeWorker(in: scratch, installRoot: "/", extensions: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func workspace(script: String, external: String? = #"{"script": "apelin/build.sh"}"#) throws -> (id: String, root: URL) {
        let template = try XCTUnwrap(worker.extensionList().extensions.first { $0.kind == .workspace }?.templates.first)
        let created = try worker.projectCreate(ProjectCreateRequest(templateID: template.id, name: "Imported \(UUID().uuidString.prefix(8))"))
        let root = URL(fileURLWithPath: created.path, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("apelin"), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: root.appendingPathComponent("apelin/build.sh"))
        if let external {
            try editManifest(at: root) { $0["external"] = try JSONSerialization.jsonObject(with: Data(external.utf8), options: .fragmentsAllowed) }
        }
        return (created.projectID, root)
    }

    private func package(_ layout: PackageLayout, id: String = "com.example.imported", version: String = "1.0.1", depends: String = "mobilesubstrate") throws -> URL {
        var control = DebianControlFile(package: id, version: version, architecture: layout.architecture, description: "Imported")
        control["Depends"] = depends
        var writer = DebPackageWriter(control: control)
        writer.entries = try [
            .file(layout.tweakLibrary(named: "Imported"), contents: Data(repeating: 0xCF, count: 64), mode: 0o755),
            .file(layout.tweakFilter(named: "Imported"), contents: Data("{ Filter = { Bundles = ( \"com.apple.springboard\" ); }; }\n".utf8)),
        ]
        let url = scratch.appendingPathComponent("\(UUID().uuidString)-sample.deb")
        try writer.write(toPath: url.path)
        return url
    }

    private func build(_ projectID: String, configuration: BuildConfiguration = .debug, bootstrap: BuildBootstrap = .roothide) throws -> (TaskID, BuildEvents) {
        try runWorkerBuild(worker, BuildStartRequest(projectID: projectID, configuration: configuration, bootstrap: bootstrap), timeout: 60)
    }

    func testDeclarationIsReadStrictly() throws {
        let root = scratch.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try Data("exit 0\n".utf8).write(to: root.appendingPathComponent("scripts/build.sh"))
        func read(_ external: String) throws -> ExternalBuildDeclaration? {
            try ExternalBuildDeclaration.read(StrictJSON.parse(Data(#"{"kind": "workspace", "external": \#(external)}"#.utf8)), root: root)
        }
        XCTAssertEqual(try read(#"{"script": "scripts/build.sh", "interpreter": "bash", "arguments": ["--fast"]}"#), ExternalBuildDeclaration(script: "scripts/build.sh", interpreter: .bash, arguments: ["--fast"]))
        XCTAssertEqual(try read(#"{"script": "scripts/build.sh"}"#)?.interpreter, .sh)
        XCTAssertNil(try ExternalBuildDeclaration.read(StrictJSON.parse(Data(#"{"kind": "workspace"}"#.utf8)), root: root))
        for (external, field) in [
            (#""scripts/build.sh""#, "/external "), (#"{"interpreter": "sh"}"#, "/external/script"),
            (#"{"script": "../outside.sh"}"#, "/external/script"), (#"{"script": "/bin/sh"}"#, "/external/script"),
            (#"{"script": ".hidden/build.sh"}"#, "/external/script"), (#"{"script": "scripts/missing.sh"}"#, "/external/script"),
            (#"{"script": "scripts"}"#, "/external/script"), (#"{"script": "scripts/build.sh", "command": "make"}"#, "/external/command"),
            (#"{"script": "scripts/build.sh", "interpreter": "ruby"}"#, "/external/interpreter"),
            (#"{"script": "scripts/build.sh", "arguments": "--fast"}"#, "/external/arguments"),
            (#"{"script": "scripts/build.sh", "arguments": ["a\nb"]}"#, "/external/arguments/0"),
        ] {
            XCTAssertThrowsError(try read(external), external) { XCTAssertTrue("\($0)".contains(field), "\(external): \($0)") }
        }
        let many = "[" + Array(repeating: #""x""#, count: 33).joined(separator: ",") + "]"
        XCTAssertThrowsError(try read(#"{"script": "scripts/build.sh", "arguments": \#(many)}"#))
    }

    func testCheckSaysExternalAndWhetherABuildIsDeclared() throws {
        let undeclared = try workspace(script: "exit 0\n", external: nil)
        let bare = try worker.projectCheck(ProjectCheckRequest(projectID: undeclared.id))
        XCTAssertEqual(bare.buildSystem, .external)
        XCTAssertTrue(!bare.passed && bare.diagnostics.first?.field == "/external" && bare.descriptionDigests == nil)

        let declared = try workspace(script: "exit 0\n")
        let checked = try worker.projectCheck(ProjectCheckRequest(projectID: declared.id))
        XCTAssertTrue(checked.buildSystem == .external && checked.passed && checked.descriptionDigests == nil, "\(checked.diagnostics)")

        XCTAssertThrowsError(try worker.buildStart(BuildStartRequest(projectID: undeclared.id), taskID: TaskID.make()) { _, _, _ in }) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .badRequest)
        }
    }

    /// A workspace rewritten by hand as a description answers its SDK switch with field-by-field diagnostics.
    func testASwitchOnAWorkspaceRewrittenAsADescriptionAnswersItsCheck() throws {
        let imported = try workspace(script: "exit 0\n")
        try editManifest(at: imported.root) { $0["kind"] = "tweak"; $0["buildSystem"] = nil; $0["external"] = nil }
        let check = try worker.projectCheck(ProjectCheckRequest(projectID: imported.id, environment: ProjectEnvironmentChoice(sdkID: "iPhoneOS18.2-aaaaaaaa")))
        XCTAssertTrue(!check.passed && check.environment == nil && check.buildSystem == nil)
        let invalid = check.diagnostics.filter { $0.code == "project.invalid" }
        for missing in ["missing template", "missing environment"] {
            XCTAssertTrue(invalid.contains { $0.field == "/" && $0.message == missing }, "\(missing): \(check.diagnostics)")
        }
    }

    func testBuildRunsTheScriptAndRegistersItsOnePackage() throws {
        let deb = try package(.roothide)
        let project = try workspace(script: "env > \"$APELIN_PROJECT_ROOT/env.txt\"\necho building\ncp \"$1\" \"$APELIN_PACKAGE_DIR/\"\n", external: #"{"script": "apelin/build.sh", "arguments": ["\#(deb.path)"]}"#)
        let (taskID, events) = try build(project.id)
        let last = try XCTUnwrap(events.last)
        XCTAssertEqual(events.state, "succeeded", "\(last) \(events.logLines)")
        XCTAssertTrue(last["artifactID"]?.stringValue == taskID.rawValue && last["packageID"]?.stringValue == "com.example.imported" && last["version"]?.stringValue == "1.0.1" && last["bootstrap"]?.stringValue == "roothide")
        XCTAssertEqual(events.stages, ["script", "verify"])
        XCTAssertTrue(events.logLines.contains("building"))

        let artifact = try events.artifact()
        let work = worker.store.workDirectory(projectID: project.id, buildID: taskID.rawValue)
        XCTAssertTrue(artifact.projectID == project.id && artifact.buildID == taskID.rawValue && artifact.path == work.appendingPathComponent("package/\(deb.lastPathComponent)").path)
        XCTAssertEqual(artifact.digest, try CanonicalJSON.sha256Tag(Data(contentsOf: deb)))
        XCTAssertEqual(artifact.packageFiles, ["/Library/MobileSubstrate/DynamicLibraries/Imported.dylib", "/Library/MobileSubstrate/DynamicLibraries/Imported.plist"])

        let record = try ArtifactStore(store: worker.store).load(taskID.rawValue)
        XCTAssertTrue(record.buildSystem == .external && record.buildDigest == nil && record.packagingDigest == artifact.packagingDigest && record.architecture == "iphoneos-arm64e")
        let check = try XCTUnwrap(record.loadCheck)
        XCTAssertEqual([check.marker, check.markerSubsystem, check.dylibLogicalPath, check.dylibInstalledPath], ["ApelinLoaded \(taskID.rawValue)", "com.example.imported", "/Library/MobileSubstrate/DynamicLibraries/Imported.dylib", "/Library/MobileSubstrate/DynamicLibraries/Imported.dylib"])
        XCTAssertEqual(check.bundles, ["com.apple.springboard"])

        let envLines = try String(contentsOf: project.root.appendingPathComponent("env.txt"), encoding: .utf8).split(separator: "\n")
        for line in ["APELIN_BUILD_ID=\(taskID.rawValue)", "APELIN_BOOTSTRAP=roothide", "APELIN_ARCHITECTURE=iphoneos-arm64e", "APELIN_PREFIX=", "APELIN_CONFIGURATION=debug", "APELIN_PACKAGE_DIR=\(work.appendingPathComponent("package").path)"] {
            XCTAssertTrue(envLines.contains(Substring(line)), "\(line) in \(envLines)")
        }
    }

    func testABuildFormatsTheManifestOnceAndThenLeavesItAlone() throws {
        let deb = try package(.roothide)
        let project = try workspace(script: "cp apelin-project.json \"$APELIN_PACKAGE_DIR/../seen.json\"\ncp \"$1\" \"$APELIN_PACKAGE_DIR/\"\n", external: #"{"script": "apelin/build.sh", "arguments": ["\#(deb.path)"]}"#)
        let manifest = project.root.appendingPathComponent("apelin-project.json")
        XCTAssertEqual(chmod(manifest.path, 0o640), 0)
        let oneLine = try Data(contentsOf: manifest), expected = try XCTUnwrap(ProjectManifestFormat.formatted(oneLine))
        XCTAssertNotEqual(oneLine, expected)
        let manifestLines: (BuildEvents) -> [String] = { $0.logLines.filter { $0.contains("apelin-project.json") } }

        let (taskID, first) = try build(project.id)
        XCTAssertEqual(first.state, "succeeded", "\(first.logLines)")
        XCTAssertEqual(manifestLines(first), ["formatted apelin-project.json: two spaces a level, one member a line; no value changed"])
        XCTAssertEqual(try Data(contentsOf: manifest), expected)
        XCTAssertEqual(try StrictJSON.parse(expected).description, try StrictJSON.parse(oneLine).description)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest.path)[.posixPermissions] as? Int, 0o640)
        let work = worker.store.workDirectory(projectID: project.id, buildID: taskID.rawValue)
        XCTAssertEqual(try Data(contentsOf: work.appendingPathComponent("seen.json")), expected)
        XCTAssertTrue(try String(contentsOf: work.appendingPathComponent("build.log"), encoding: .utf8).contains("formatted apelin-project.json"))

        let inode = try FileManager.default.attributesOfItem(atPath: manifest.path)[.systemFileNumber] as? Int
        let (_, second) = try build(project.id)
        XCTAssertEqual(second.state, "succeeded", "\(second.logLines)")
        XCTAssertEqual(manifestLines(second), [])
        XCTAssertEqual(try Data(contentsOf: manifest), expected)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest.path)[.systemFileNumber] as? Int, inode)
    }

    func testPackageFilesKeepTheShallowestWhenCapped() throws {
        var writer = DebPackageWriter(control: DebianControlFile(package: "com.example.big", version: "1", architecture: "iphoneos-arm64e", description: "Big"))
        writer.entries = (0 ..< 300).map { .file(String(format: "/Applications/Big.app/Assets/a%03d", $0), contents: Data()) }
            + [.file("/Applications/Big.app/Big", contents: Data(), mode: 0o755), .symbolicLink("/usr/bin/big", target: "../../Applications/Big.app/Big")]
        let files = try ArtifactRecord.packageFiles(of: DebArchiveReader.contents(of: .data(writer.data())))
        XCTAssertEqual(files.count, BuildArtifact.maximumPackageFiles)
        XCTAssertEqual(Array(files.prefix(3)), ["/Applications/Big.app/Big", "/usr/bin/big", "/Applications/Big.app/Assets/a000"])
        XCTAssertFalse(files.contains("/Applications/Big.app"))
    }

    func testReleaseBuildReportsWhatThePackageShouldNotCarry() throws {
        let local = try package(.roothide, id: "local.apelin.imported"), rootless = try package(.rootless, id: "com.example.other")
        let project = try workspace(script: "if [ \"$APELIN_BOOTSTRAP\" = rootless ]; then cp \"$2\" \"$APELIN_PACKAGE_DIR/\"; else cp \"$1\" \"$APELIN_PACKAGE_DIR/\"; fi\n", external: #"{"script": "apelin/build.sh", "arguments": ["\#(local.path)", "\#(rootless.path)"]}"#)
        func findings(_ events: BuildEvents) -> [String] {
            XCTAssertEqual(events.state, "succeeded", "\(events.logLines)")
            return events.payloads("diagnostic").compactMap { $0["code"]?.stringValue }.filter { $0.hasPrefix("distribution.") }
        }
        XCTAssertEqual(try findings(build(project.id).1), [])
        XCTAssertEqual(try findings(build(project.id, configuration: .release).1), ["distribution.package.id.local"])
        XCTAssertEqual(try findings(build(project.id, configuration: .release).1), ["distribution.package.id.local", "distribution.version.packaged"])
        let other = try build(project.id, configuration: .release, bootstrap: .rootless).1
        XCTAssertEqual(findings(other), ["distribution.package.id.differs"])
        XCTAssertEqual(other.payloads("diagnostic").first?["severity"]?.stringValue, "warning")
    }

    func testPackagingDigestIgnoresTheVersionButNotTheControlOrPaths() throws {
        func digest(_ url: URL) throws -> String {
            let contents = try DebArchiveReader.contents(of: .path(url.path))
            return try ExternalBuild.packagingDigest(control: contents.control(), contents: contents)
        }
        let first = try digest(package(.roothide))
        XCTAssertEqual(try digest(package(.roothide, version: "1.0.2")), first)
        XCTAssertNotEqual(try digest(package(.roothide, depends: "mobilesubstrate, preferenceloader")), first)
        XCTAssertNotEqual(try digest(package(.rootless)), first)
    }

    func testBuildFailsWithWhy() throws {
        let (roothide, rootless) = try (package(.roothide), package(.rootless))
        for (script, arguments, expected) in [
            ("echo broken >&2\nexit 3\n", "[]", "apelin/build.sh failed with status 3"),
            ("exit 0\n", "[]", "wrote no package"),
            ("cp \"$1\" \"$APELIN_PACKAGE_DIR/a.deb\"\ncp \"$1\" \"$APELIN_PACKAGE_DIR/b.deb\"\n", #"["\#(roothide.path)"]"#, "wrote 2 packages"),
            ("cp \"$1\" \"$APELIN_PACKAGE_DIR/\"\n", #"["\#(rootless.path)"]"#, "is for iphoneos-arm64, not iphoneos-arm64e"),
            ("echo not a package > \"$APELIN_PACKAGE_DIR/x.deb\"\n", "[]", "is not a package Apelin can read"),
        ] {
            let project = try workspace(script: script, external: #"{"script": "apelin/build.sh", "arguments": \#(arguments)}"#)
            let (_, events) = try build(project.id)
            let message = events.last?["message"]?.stringValue ?? ""
            XCTAssertTrue(events.state == "failed" && message.contains(expected), "\(script): \(message)")
        }
    }

    func testTheTimeoutStopsTheScript() throws {
        let project = try workspace(script: "sleep 30\n")
        let inputs = ExternalBuild.Inputs(buildID: TaskID.make().rawValue, projectID: project.id, projectRoot: project.root, declaration: ExternalBuildDeclaration(script: "apelin/build.sh"), configuration: .debug, bootstrap: .roothide, workDirectory: scratch.appendingPathComponent("timeout-work"), installRoot: "/", home: scratch.appendingPathComponent("home").path, timeout: 1)
        let started = Date()
        XCTAssertThrowsError(try ExternalBuild.run(inputs: inputs, store: worker.store, reporter: Collector(), cancellation: BuildCancellation())) {
            XCTAssertEqual("\($0)", "apelin/build.sh ran past 1 seconds and was stopped")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }
}
