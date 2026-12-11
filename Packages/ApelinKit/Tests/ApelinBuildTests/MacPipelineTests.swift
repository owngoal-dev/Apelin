@testable import ApelinBuild
import ApelinCore
import ApelinDebArchive
import ApelinMachO
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

/// End-to-end pipeline on the Mac with Xcode's toolchain and iPhoneOS SDK, cross-checked by dpkg-deb, codesign and ldid when installed.
final class MacPipelineTests: XCTestCase {
    private var registry: StaticEnvironmentRegistry!
    private var scratch: URL!
    private var home: URL!
    private var store: ProjectStore!

    override func setUpWithError() throws {
        registry = try requireMacRegistry()
        scratch = try scratchDirectory()
        (home, store) = try makeHome(in: scratch)
    }

    override func tearDownWithError() throws {
        if let scratch {
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    private func tool(_ name: String) -> String? {
        ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func create(_ templateID: String, name: String, values: [String: JSONDocument] = [:]) throws -> ProjectStore.Created {
        try store.create(templateID: templateID, name: name, values: values, catalog: Repository.catalog, registry: registry)
    }

    private func resolve(_ projectID: String, buildID: String, configuration: ConfigurationName = .debug, bootstrap: Bootstrap = .rootless, root: String? = nil) throws -> BuildInputs {
        try BuildInputs.resolve(buildID: buildID, projectID: projectID, configuration: configuration, store: store, catalog: Repository.catalog, registry: registry, installRoot: root ?? installRoot(for: bootstrap), home: home.path, bootstrap: bootstrap)
    }

    private func mustBuild(_ projectID: String, buildID: String, label: String = "", configuration: ConfigurationName = .debug, bootstrap: Bootstrap = .rootless, root: String? = nil) throws -> (record: ArtifactRecord, products: BuildProducts, reporter: Collector)? {
        let reporter = Collector()
        do {
            let result = try BuildService.build(inputs: resolve(projectID, buildID: buildID, configuration: configuration, bootstrap: bootstrap, root: root), store: store, reporter: reporter, cancellation: BuildCancellation())
            return (result.record, result.products, reporter)
        } catch {
            XCTFail("\(label.isEmpty ? "\(bootstrap)" : label): \(error)\n\(reporter.lines.suffix(30).joined(separator: "\n"))")
            return nil
        }
    }

    func testTweakTemplateBuildsAndPackagesForBothBootstraps() throws {
        let created = try create("wiki.qaq.apelin.dev.tweak/objc-hook", name: "Hello Tweak", values: ["packageID": .string("com.example.hellotweak")])
        for bootstrap in [Bootstrap.roothide, .rootless] {
            let buildID = "mac-\(bootstrap.rawValue)-\(UUID().uuidString.prefix(8).lowercased())", root = installRoot(for: bootstrap)
            guard let (record, products, reporter) = try mustBuild(created.projectID, buildID: buildID, configuration: .release, bootstrap: bootstrap, root: root) else { continue }
            XCTAssertEqual(reporter.stages, ["check", "compile:tweak", "link:tweak", "lipo:tweak", "dsym:tweak", "strip:tweak", "sign:tweak", "package", "verify"])
            XCTAssertEqual(reporter.diagnostics.filter { $0.severity == .error }, [])
            XCTAssertEqual(try ArtifactStore(store: store).load(buildID), record)
            XCTAssertEqual(record.digest, try CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: record.path))))
            XCTAssertTrue(record.architecture == bootstrap.layout.architecture && record.buildDigest == created.baseline.build.digest && record.packagingDigest == created.baseline.packaging.digest)

            let product = try XCTUnwrap(products.product("tweak")), image = try MachOImage(contentsOfFile: product.executable)
            XCTAssertEqual(image.slices.map(\.architecture).sorted(), bootstrap == .rootless ? ["arm64", "arm64e"] : ["arm64e"])
            let substrate = bootstrap == .rootless ? "@rpath/CydiaSubstrate.framework/CydiaSubstrate" : "@loader_path/.jbroot/usr/lib/libsubstrate.dylib"
            XCTAssertTrue(image.slices.allSatisfy { $0.isCodeSigned && $0.linkedLibraries.contains(substrate) })
            XCTAssertEqual(image.slices.first?.installName, "@rpath/HelloTweak.dylib")
            let dsym = try XCTUnwrap(record.dsyms.first)
            XCTAssertEqual(dsym.uuids, product.uuids)
            let dwarfdump = try runTool("/usr/bin/xcrun", ["dwarfdump", "--uuid", dsym.path]).output
            XCTAssertTrue(product.uuids.values.allSatisfy { dwarfdump.contains($0) }, dwarfdump)
            if bootstrap == .rootless {
                XCTAssertEqual(try image.inspect(image.slices[0]).runpaths, ["/var/jb/Library/Frameworks", "/var/jb/usr/lib"])
            }

            let strings = try runTool("/usr/bin/strings", [product.executable]).output
            XCTAssertTrue(strings.contains(buildID) && strings.contains("ApelinLoaded %{public}s in %{public}s") && !strings.contains(created.root.path) && !strings.contains(scratch.path))

            let check = try XCTUnwrap(record.loadCheck)
            XCTAssertEqual([check.marker, check.markerSubsystem, check.dylibLogicalPath, check.filterPlistLogicalPath, check.dylibInstalledPath], ["ApelinLoaded \(buildID)", "com.example.hellotweak", "/Library/MobileSubstrate/DynamicLibraries/HelloTweak.dylib", "/Library/MobileSubstrate/DynamicLibraries/HelloTweak.plist", root + check.dylibLogicalPath])
            XCTAssertEqual(check.bundles, ["com.apple.springboard"])

            let contents = try DebArchiveReader.contents(of: .path(record.path), contentsLimit: 64 * 1024), control = try contents.control()
            let icon = "https://owngoal-dev.github.io/Apelin/icons/wiki.qaq.apelin.dev.tweak.png"
            XCTAssertTrue(control.package == "com.example.hellotweak" && control.architecture == record.architecture && control["Depends"] == "firmware (>= 16.0), mobilesubstrate" && control["Icon"] == icon)
            let dylibEntry = bootstrap.layout.installPrefix + "/Library/MobileSubstrate/DynamicLibraries/HelloTweak.dylib"
            let plistEntry = bootstrap.layout.installPrefix + "/Library/MobileSubstrate/DynamicLibraries/HelloTweak.plist"
            let files = try XCTUnwrap(record.packageFiles)
            XCTAssertEqual(Set(files), Set(contents.entries.filter { $0.kind != .directory }.map(\.path)))
            XCTAssertTrue(files.contains(dylibEntry) && files.contains(plistEntry), "\(files)")
            XCTAssertEqual(record.wireArtifact.packageFiles, files)

            if let dpkgDeb = tool("dpkg-deb") {
                let info = try runTool(dpkgDeb, ["-f", record.path, "Package", "Version", "Architecture", "Depends", "Icon"])
                XCTAssertTrue(info.status == 0 && info.output.contains("Architecture: \(record.architecture)") && info.output.contains("Icon: \(icon)\n"), info.output)
                let listing = try runTool(dpkgDeb, ["-c", record.path])
                XCTAssertTrue(listing.status == 0 && listing.output.contains(".\(dylibEntry)") && (listing.output.contains("root/wheel") || listing.output.contains("0/0")), listing.output)
                let extracted = scratch.appendingPathComponent("extracted-\(bootstrap.rawValue)")
                XCTAssertEqual(try runTool(dpkgDeb, ["-x", record.path, extracted.path]).status, 0)
                let dylib = extracted.appendingPathComponent(dylibEntry)
                XCTAssertEqual(try Data(contentsOf: dylib), try Data(contentsOf: URL(fileURLWithPath: product.executable)))
                let filter = try PropertyListSerialization.propertyList(from: Data(contentsOf: extracted.appendingPathComponent(plistEntry)), format: nil) as? [String: Any]
                XCTAssertEqual((filter?["Filter"] as? [String: Any])?["Bundles"] as? [String], ["com.apple.springboard"])

                let codesign = try runTool("/usr/bin/codesign", ["-dv", "--verbose=4", dylib.path]).output
                XCTAssertTrue(codesign.contains("Identifier=HelloTweak.dylib") && codesign.contains("Hash type=sha256"), codesign)
                if let ldid = tool("ldid") {
                    // Re-signing under the same filename must be a byte-for-byte no-op.
                    let copy = scratch.appendingPathComponent("ldid-\(bootstrap.rawValue)/HelloTweak.dylib")
                    try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: dylib, to: copy)
                    XCTAssertEqual(try runTool(ldid, ["-Hsha256", "-S", copy.path]).status, 0)
                    XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: dylib))
                    XCTAssertEqual(try runTool(ldid, ["-e", dylib.path]).status, 0)
                }
            }
        }
    }

    /// Every C/ObjC template builds at iOS 15.0 for both bootstraps (issue #71).
    func testCFamilyTemplatesBuildForTheOldestIOS() throws {
        let templates = Repository.catalog.usable.flatMap { item in
            (item.manifest?.templates ?? []).filter { $0.language != .swift }.map { "\(item.manifest!.id)/\($0.id)" }
        }
        XCTAssertEqual(templates.count, 5, "\(templates)")
        for template in templates {
            let created = try create(template, name: "Oldest \(template.split(separator: "/").last!)", values: ["deploymentTarget": .string("15.0")])
            for bootstrap in [Bootstrap.roothide, .rootless] {
                guard let built = try mustBuild(created.projectID, buildID: "oldest-\(bootstrap.rawValue)-\(UUID().uuidString.prefix(8).lowercased())", label: "\(template) \(bootstrap)", configuration: .release, bootstrap: bootstrap) else { continue }
                // Templates' own warnings (cli/objc's unused argc) match 16.0; reject errors and availability warnings.
                XCTAssertEqual(built.reporter.diagnostics.filter { $0.severity == .error || $0.message.contains("availab") }, [], "\(template) \(bootstrap)")
                for product in built.products.products {
                    let image = try MachOImage(contentsOfFile: product.executable)
                    for slice in image.slices {
                        XCTAssertEqual(try image.inspect(slice).minimumOS, "15.0.0", "\(template) \(bootstrap) \(slice.architecture)")
                    }
                    if product.type == .app || product.type == .bundle {
                        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: product.path).appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
                        XCTAssertEqual(info?["MinimumOSVersion"] as? String, "15.0", "\(template) \(bootstrap)")
                    }
                }
                let control = try DebArchiveReader.contents(of: .path(built.record.path), contentsLimit: 0).control()
                XCTAssertTrue(control["Depends"]?.hasPrefix("firmware (>= 15.0)") == true, "\(template) \(bootstrap): \(control["Depends"] ?? "")")
            }
        }
    }

    func testCompileErrorsAreStructured() throws {
        let created = try create("wiki.qaq.apelin.dev.cli/c", name: "Broken")
        let source = created.root.appendingPathComponent("Sources/main.c")
        try (String(contentsOf: source, encoding: .utf8) + "\nint broken(void) { return undeclared_name; }\n").write(to: source, atomically: true, encoding: .utf8)
        let lineCount = try String(contentsOf: source, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).count - 1
        let reporter = Collector()
        XCTAssertThrowsError(try BuildService.build(inputs: resolve(created.projectID, buildID: "broken"), store: store, reporter: reporter, cancellation: BuildCancellation())) { error in
            let d = (error as? BuildFailure)?.diagnostics.first { $0.severity == .error }
            XCTAssertTrue(d?.file == "Sources/main.c" && d?.line == lineCount && d?.column != nil && d?.message.contains("undeclared_name") == true, "\(String(describing: d))")
        }
        XCTAssertTrue(reporter.diagnostics.contains { $0.code == "clang.error" && $0.file == "Sources/main.c" })
    }

    func testCommandLineTemplateWithEntitlements() throws {
        let created = try create("wiki.qaq.apelin.dev.cli/objc", name: "Tool")
        let built = try XCTUnwrap(mustBuild(created.projectID, buildID: "tool-build"))
        let image = try MachOImage(contentsOfFile: XCTUnwrap(built.products.products.first).executable)
        for slice in image.slices {
            let entitlements = try image.entitlementsDictionary(of: slice)
            XCTAssertEqual(entitlements?["com.apple.private.security.no-sandbox"] as? Bool, true)
            for key in ["com.apple.security.iokit-user-client-class", "com.apple.security.exception.iokit-user-client-class"] {
                XCTAssertTrue((entitlements?[key] as? [String])?.contains("IOSurfaceRootUserClient") == true, key)
            }
        }
        XCTAssertNil(built.record.loadCheck)
        XCTAssertTrue(try DebArchiveReader.contents(of: .path(built.record.path), contentsLimit: 0).entries.contains { $0.path.hasPrefix("/var/jb/usr/bin/") && $0.mode == 0o755 })
    }

    func testPreferenceBundleWithAPaneBuiltInCode() throws {
        let created = try create("wiki.qaq.apelin.dev.preferences/objc-bundle", name: "Coded Pane")
        try Data(Self.codedPane.utf8).write(to: created.root.appendingPathComponent("Sources/CodedListController.m"))
        for bootstrap in [Bootstrap.roothide, .rootless] {
            guard let built = try mustBuild(created.projectID, buildID: "coded-\(bootstrap.rawValue)", bootstrap: bootstrap) else { continue }
            XCTAssertEqual(built.reporter.diagnostics, [], "\(bootstrap)")
        }
    }

    private static let codedPane = """
    #import <Preferences/PSListController.h>
    @interface CodedListController : PSListController
    @end
    @implementation CodedListController
    - (NSArray *)specifiers {
        if (!_specifiers) {
            PSSpecifier *t = [PSSpecifier preferenceSpecifierNamed:@"Enabled" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:Nil cell:PSSwitchCell edit:Nil];
            [t setProperty:@"enabled" forKey:@"key"]; [t setProperty:@YES forKey:@"default"]; [t removePropertyForKey:@"footerText"]; t.identifier = @"enabled";
            if (t.cellType == PSSwitchCell && t.target == self) t.name = @"Enabled";
            _specifiers = [@[[PSSpecifier groupSpecifierWithName:@"General"], t, [PSSpecifier emptyGroupSpecifier]] mutableCopy];
        }
        return _specifiers;
    }
    - (void)viewDidLoad {
        [super viewDidLoad];
        PSSpecifier *r = [self specifierForID:@"enabled"];
        [self reloadSpecifier:r]; [self removeSpecifier:r animated:NO]; [self insertSpecifier:r atIndex:1 animated:YES]; [self addSpecifier:[PSSpecifier groupSpecifierWithName:@"More"]];
    }
    @end
    """

    func testAFileChangedAfterTheCheckFailsTheBuild() throws {
        let created = try create("wiki.qaq.apelin.dev.cli/c", name: "Changing")
        try editManifest(at: created.root) { document in
            var build = try XCTUnwrap(document["build"] as? [String: Any]), package = try XCTUnwrap(document["package"] as? [String: Any])
            build["steps"] = (build["steps"] as? [Any] ?? []) + [["type": "script", "id": "rewrite", "interpreter": "sh", "file": "rewrite.sh", "requiresApproval": true]]
            package["layout"] = (package["layout"] as? [Any] ?? []) + [["path": "/usr/share/changing/notes.txt", "file": "notes.txt"]]
            document["build"] = build; document["package"] = package
        }
        try Data("approved\n".utf8).write(to: created.root.appendingPathComponent("notes.txt"))
        try Data("printf 'changed\\n' > notes.txt\n".utf8).write(to: created.root.appendingPathComponent("rewrite.sh"))

        // Install root `/` so the script step finds this Mac's /bin/sh.
        let reporter = Collector()
        XCTAssertThrowsError(try BuildService.build(inputs: resolve(created.projectID, buildID: "changing", root: "/"), store: store, reporter: reporter, cancellation: BuildCancellation())) {
            XCTAssertTrue(String(describing: $0).contains("notes.txt changed after the project check"), "\($0)")
        }
        XCTAssertEqual(reporter.stages.suffix(2), ["script", "package"])
        XCTAssertThrowsError(try ArtifactStore(store: store).load("changing"))
    }

    func testADescriptionChangedAfterResolvingFailsTheBuild() throws {
        let created = try create("wiki.qaq.apelin.dev.cli/c", name: "Moving")
        let renamed = try resolve(created.projectID, buildID: "renamed")
        try editManifest(at: created.root) { $0["displayName"] = "Moved" }
        XCTAssertNoThrow(try BuildService.build(inputs: renamed, store: store, reporter: Collector(), cancellation: BuildCancellation()))

        let moved = try resolve(created.projectID, buildID: "moved")
        try editManifest(at: created.root) {
            var package = $0["package"] as? [String: Any] ?? [:]
            package["section"] = "System"
            $0["package"] = package
        }
        XCTAssertThrowsError(try BuildService.build(inputs: moved, store: store, reporter: Collector(), cancellation: BuildCancellation())) {
            XCTAssertTrue(String(describing: $0).contains("apelin-project.json changed"), "\($0)")
        }
    }
}
