import ApelinCore
@testable import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class ExtensionAndProjectTests: XCTestCase {
    private let tweakTemplate = "wiki.qaq.apelin.dev.tweak/objc-hook"

    func testShippedExtensionsIsolationAndSymlinkChecks() throws {
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        XCTAssertEqual(catalog.extensions.map(\.folderName).sorted(), [
            "Packaging", "wiki.qaq.apelin.dev.app", "wiki.qaq.apelin.dev.cli", "wiki.qaq.apelin.dev.preferences", "wiki.qaq.apelin.dev.tweak",
        ])
        XCTAssertFalse(try XCTUnwrap(catalog.extensions.first { $0.folderName == "Packaging" }?.isUsable))
        for item in catalog.extensions where item.folderName != "Packaging" {
            XCTAssertEqual(item.problems, [], item.folderName)
        }
        XCTAssertNotNil(catalog.template(tweakTemplate)); XCTAssertNil(catalog.template("wiki.qaq.apelin.dev.tweak/nope"))

        try withScratch { scratch in
            let tweak = Repository.extensions.appendingPathComponent("wiki.qaq.apelin.dev.tweak")
            try FileManager.default.copyItem(at: tweak, to: scratch.appendingPathComponent("wiki.qaq.apelin.dev.tweak"))
            try FileManager.default.copyItem(at: Repository.extensions.appendingPathComponent("wiki.qaq.apelin.dev.cli"), to: scratch.appendingPathComponent("wiki.qaq.apelin.dev.cli"))
            try FileManager.default.copyItem(at: tweak, to: scratch.appendingPathComponent("com.example.copy"))
            let broken = scratch.appendingPathComponent("com.example.broken")
            try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
            try Data("{".utf8).write(to: broken.appendingPathComponent("manifest.json"))
            try Data("x".utf8).write(to: scratch.appendingPathComponent("wiki.qaq.apelin.dev.cli/templates/c/Sources/extra.c"))

            let isolated = ExtensionCatalog(directory: scratch)
            let byName = Dictionary(uniqueKeysWithValues: isolated.extensions.map { ($0.folderName, $0) })
            XCTAssertFalse(try XCTUnwrap(byName["com.example.broken"]?.isUsable))
            XCTAssertTrue(try XCTUnwrap(byName["wiki.qaq.apelin.dev.cli"]?.problems.contains { $0.contains("extra.c is not listed") }))
            XCTAssertTrue(try XCTUnwrap(byName["wiki.qaq.apelin.dev.tweak"]?.problems.contains { $0.contains("both are set aside") }))
            XCTAssertTrue(try XCTUnwrap(byName["com.example.copy"]?.problems.contains { $0.contains("differs from the folder name") }))
            XCTAssertTrue(isolated.usable.isEmpty)
        }

        try withScratch { scratch in
            let root = scratch.appendingPathComponent("wiki.qaq.apelin.dev.tweak")
            try FileManager.default.copyItem(at: Repository.extensions.appendingPathComponent("wiki.qaq.apelin.dev.tweak"), to: root)
            let source = root.appendingPathComponent("templates/objc-hook/Sources/Tweak.m")
            try (String(contentsOf: source, encoding: .utf8) + "\n// edited\n").write(to: source, atomically: true, encoding: .utf8)
            XCTAssertTrue(ExtensionCatalog(directory: scratch).extensions[0].problems.contains { $0.contains("digest is") })
            try FileManager.default.removeItem(at: source)
            try FileManager.default.createSymbolicLink(atPath: source.path, withDestinationPath: "/etc/hosts")
            XCTAssertTrue(ExtensionCatalog(directory: scratch).extensions[0].problems.contains { $0.contains("is a symbolic link") })
        }
    }

    func testCreationMatchesTheReferenceImplementation() throws {
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        for item in catalog.usable {
            let manifest = try XCTUnwrap(item.manifest)
            for template in manifest.templates {
                try withScratch { scratch in
                    let home = scratch.appendingPathComponent("home")
                    try FileManager.default.createDirectory(at: home.appendingPathComponent("Documents/wiki.qaq.apelin"), withIntermediateDirectories: true)
                    let store = ProjectStore(dataFolder: DataFolder(home: home.path))
                    let projectID = "00000000-0000-4000-8000-000000000001"
                    let name = "Sample \(template.id)"
                    let created = try store.create(templateID: "\(manifest.id)/\(template.id)", name: name, values: [
                        "packageID": .string("com.example.sample"), "bundleID": .string("com.example.sample"),
                    ], catalog: catalog, registry: sampleRegistry(), projectID: projectID)
                    XCTAssertEqual(created.root.lastPathComponent, name)
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.projectsDirectory.path), [name])
                    XCTAssertEqual(try store.locate(projectID).project.package.icon, "https://owngoal-dev.github.io/Apelin/icons/\(manifest.id).png", template.id)

                    let reference = scratch.appendingPathComponent("reference")
                    let archs = JSONWriter.compact(.object(JSONObject(Bootstrap.allCases.compactMap { b in
                        manifest.requirements.architectures[b].map { (b.rawValue, .array($0.map { .string($0.rawValue) })) }
                    })))
                    let prod = template.parameters.contains { $0.name == "productName" } ? ", \"productName\": \(CanonicalJSON.quote(ProjectStore.identifier(name)!))" : ""
                    let values = """
                    {"projectName": \(CanonicalJSON.quote(name)), "projectID": "\(projectID)", "bundleID": "com.example.sample",
                     "packageID": "com.example.sample", "deploymentTarget": "16.0", "architectures": \(String(decoding: archs, as: UTF8.self)),
                     "templateExtensionID": "\(manifest.id)", "templateID": "\(template.id)", "templateVersion": "\(manifest.version)",
                     "templateDigest": "\(template.digest)", "toolchainID": "clt-27.0-sample", "toolchainDigest": "sha256:\(String(repeating: "1", count: 64))",
                     "sdkID": "iPhoneOS27.0-00000000", "sdkDigest": "sha256:\(String(repeating: "2", count: 64))"\(prod)}
                    """
                    let output = try runReference("""
                    import json, apelin_schema as s
                    from pathlib import Path
                    ext = Path(sys.argv[2]); m = s.load_json(ext / 'manifest.json')
                    t = next(t for t in m['templates'] if t['id'] == sys.argv[3])
                    s.instantiate(ext, m, t, json.loads(sys.argv[4]), Path(sys.argv[5]))
                    print(json.dumps(s.project_digests(Path(sys.argv[5]))))
                    """, arguments: [item.root.path, template.id, values, reference.path])
                    let expected = try StrictJSON.parse(Data(output.utf8))
                    XCTAssertEqual(created.baseline.build.digest, expected["build"]?["digest"]?.stringValue, template.id)
                    XCTAssertEqual(created.baseline.packaging.digest, expected["packaging"]?["digest"]?.stringValue, template.id)
                    XCTAssertEqual(created.baseline.build.canonical, expected["build"]?["canonical"]?.stringValue, template.id)
                    try assertSameTree(created.root, reference, template.id)
                    XCTAssertEqual(try String(contentsOf: created.root.appendingPathComponent(".git/HEAD"), encoding: .utf8), "ref: refs/heads/main\n", template.id)
                    XCTAssertEqual(try String(contentsOf: created.root.appendingPathComponent(".git/info/exclude"), encoding: .utf8), "/Attachments/\n/.apelin-metadata-*\n.*.apelin-*\n", template.id)
                }
            }
        }
    }

    private func assertSameTree(_ a: URL, _ b: URL, _ label: String) throws {
        func files(_ root: URL) -> [String] {
            (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { path in
                guard path != ".git", !path.hasPrefix(".git/") else { return false }
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDir)
                return !isDir.boolValue
            }.sorted()
        }
        XCTAssertEqual(files(a), files(b), label)
        for path in files(a) {
            XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent(path)), try Data(contentsOf: b.appendingPathComponent(path)), "\(label)/\(path)")
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: a.appendingPathComponent(path).path)[.posixPermissions] as? Int,
                           try FileManager.default.attributesOfItem(atPath: b.appendingPathComponent(path).path)[.posixPermissions] as? Int, "\(label)/\(path) mode")
        }
    }

    func testCreationRulesDeploymentTargetsAndProductNaming() throws {
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        try withStore { _, _, store in
            for name in ["", ".", "..", ".hidden", "a/b", "a\u{0}b"] {
                XCTAssertThrowsError(try store.create(templateID: tweakTemplate, name: name, values: [:], catalog: catalog, registry: sampleRegistry()), name)
            }
            for badValues: [String: JSONDocument] in [["projectID": .string("a")], ["nope": .string("a")], ["productName": .string("not an identifier")]] {
                XCTAssertThrowsError(try store.create(templateID: tweakTemplate, name: "x", values: badValues, catalog: catalog, registry: sampleRegistry()))
            }
            XCTAssertThrowsError(try store.create(templateID: tweakTemplate, name: "x", values: [:], catalog: catalog, registry: StaticEnvironmentRegistry(toolchains: [], sdks: [])))

            let created = try store.create(templateID: tweakTemplate, name: "Hello", values: ["displayName": .string(#"Quote " and \ back"#)], catalog: catalog, registry: sampleRegistry())
            let project = try ProjectStore(dataFolder: store.dataFolder).locate(created.projectID)
            XCTAssertEqual(project.project.package.name, #"Quote " and \ back"#)
            XCTAssertEqual(project.project.package.id, "local.apelin.hello")
            XCTAssertThrowsError(try store.create(templateID: tweakTemplate, name: "Hello", values: [:], catalog: catalog, registry: sampleRegistry())) {
                XCTAssertTrue(String(describing: $0).contains("already exists"))
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.projectsDirectory.path), ["Hello"])

            for (name, values, expected) in [
                ("Default", [String: JSONDocument](), "16.0"),
                ("Oldest", ["deploymentTarget": .string("15.0")], "15.0"),
                ("Patch", ["deploymentTarget": .string("15.4.1")], "15.4.1"),
            ] {
                let c = try store.create(templateID: tweakTemplate, name: name, values: values, catalog: catalog, registry: sampleRegistry())
                XCTAssertEqual(try store.locate(c.projectID).project.deploymentTarget, expected)
            }
            for refused in ["14.8", "9.0", "15"] {
                XCTAssertThrowsError(try store.create(templateID: tweakTemplate, name: "Refused", values: ["deploymentTarget": .string(refused)], catalog: catalog, registry: sampleRegistry()), refused)
            }
            let answers = try runReference("""
            import json, apelin_schema as s
            p = {"name": "deploymentTarget", "type": "deploymentTarget"}
            def takes(v):
                try: s.validate_value("deploymentTarget", p, v); return True
                except s.TemplateError: return False
            print(json.dumps([takes(v) for v in json.loads(sys.argv[2])]))
            """, arguments: [#"["16.0", "15.0", "15.4.1", "14.8", "9.0", "15"]"#])
            XCTAssertEqual(answers.trimmingCharacters(in: .whitespacesAndNewlines), "[true, true, true, false, false, false]")

            for (name, values, expected) in [
                ("I3 Chain Tweak", [String: JSONDocument](), "I3ChainTweak"),
                ("console build-check", [:], "ConsoleBuildCheck"),
                ("3D touch", [:], "_3DTouch"),
                ("Named", ["productName": .string("Chosen")], "Chosen"),
                ("…", [:], "ApelinTweak"),
            ] {
                let c = try store.create(templateID: tweakTemplate, name: name, values: values, catalog: catalog, registry: sampleRegistry())
                XCTAssertEqual(try store.locate(c.projectID).project.products.first?.name, expected)
            }
        }
    }

    func testProjectCheckSwiftFloorBindingsToolchainSDKAndBootstrap() throws {
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        func sdk(_ version: String, _ fill: Character = "2", path: String = "/nonexistent") -> RegisteredSDK {
            RegisteredSDK(id: "iPhoneOS\(version)-00000000", digest: "sha256:" + String(repeating: fill, count: 64), version: version, path: path)
        }
        try withStore { scratch, _, store in
            // Swift iOS 16 floor
            let check = ProjectCheck(store: store, catalog: catalog, registry: sampleRegistry())
            func floorDiags(_ tpl: String, _ name: String, _ target: String) throws -> [ProjectDiagnostic] {
                let c = try store.create(templateID: tpl, name: name, values: ["deploymentTarget": .string(target)], catalog: catalog, registry: sampleRegistry())
                return check.run(projectID: c.projectID).diagnostics.filter { $0.code == "project.swift.deploymentTarget" }
            }
            let below = try floorDiags("wiki.qaq.apelin.dev.app/uikit-swift", "Swift Fifteen", "15.4")
            XCTAssertEqual(below.map(\.severity), [.error]); XCTAssertEqual(below.first?.field, "/deploymentTarget")
            XCTAssertTrue(below.first?.message.contains("16.0 or later (currently 15.4)") == true)
            XCTAssertEqual(try floorDiags("wiki.qaq.apelin.dev.app/uikit-swift", "Swift Sixteen", "16.0"), [])
            XCTAssertEqual(try floorDiags("wiki.qaq.apelin.dev.app/uikit-objc", "ObjC Fifteen", "15.0"), [])

            // Older toolchain SDK compatibility + candidate binding check + tooOld warning
            let tc = RegisteredToolchain(id: "clt-16.4", digest: "sha256:" + String(repeating: "1", count: 64), version: "16.4", path: "/nonexistent", components: ["c-family"], newestSDK: "18.5")
            let reg = StaticEnvironmentRegistry(toolchains: [tc], sdks: [sdk("27.0", "3"), sdk("18.2", "2"), sdk("17.4")])
            let older = try store.create(templateID: tweakTemplate, name: "Older", values: [:], catalog: catalog, registry: reg)
            let current = try store.locate(older.projectID).project.environment
            XCTAssertEqual(current.sdk.id, "iPhoneOS18.2-00000000")
            let tcCheck = ProjectCheck(store: store, catalog: catalog, registry: reg)
            XCTAssertFalse(tcCheck.run(projectID: older.projectID).diagnostics.contains { $0.code == "environment.sdk.tooNewForToolchain" })
            let candidate = try tcCheck.binding(ProjectEnvironmentChoice(sdkID: "iPhoneOS27.0-00000000"), replacing: current)
            XCTAssertEqual(candidate.sdk.digest, "sha256:" + String(repeating: "3", count: 64))
            XCTAssertEqual(candidate.toolchain, current.toolchain)
            let refused = tcCheck.run(projectID: older.projectID, environment: candidate)
            XCTAssertTrue(refused.diagnostics.contains { $0.code == "environment.sdk.tooNewForToolchain" && $0.severity == .error })
            XCTAssertEqual(refused.project?.environment, candidate)
            XCTAssertEqual(refused.digests?.build.digest, older.baseline.build.digest)
            XCTAssertThrowsError(try tcCheck.binding(ProjectEnvironmentChoice(toolchainID: "clt-99.0"), replacing: current)) {
                XCTAssertEqual(($0 as? ApelinError)?.code, .notFound)
            }
            let newer = try store.create(templateID: tweakTemplate, name: "Newer", values: ["sdkID": .string("iPhoneOS27.0-00000000")], catalog: catalog, registry: reg)
            XCTAssertTrue(tcCheck.run(projectID: newer.projectID).diagnostics.contains { $0.code == "environment.sdk.tooNewForToolchain" && $0.severity == .error })
            XCTAssertThrowsError(try store.create(templateID: tweakTemplate, name: "None", values: [:], catalog: catalog, registry: StaticEnvironmentRegistry(toolchains: [tc], sdks: [sdk("27.0")]))) {
                XCTAssertTrue(String(describing: $0).contains("up to 18.5"))
            }
            var oldTC = tc; oldTC.version = "14.2"; oldTC.newestSDK = "16.2"
            let oldReg = StaticEnvironmentRegistry(toolchains: [oldTC], sdks: [sdk("15.5")])
            let leg = try store.create(templateID: tweakTemplate, name: "Legacy", values: [:], catalog: catalog, registry: oldReg)
            XCTAssertEqual(ProjectCheck(store: store, catalog: catalog, registry: oldReg).run(projectID: leg.projectID).diagnostics.first { $0.code == "environment.sdk.tooOld" }?.severity, .warning)

            // Swift SDK macro mismatch + missing Swift architecture
            let sdkRoot = scratch.appendingPathComponent("iPhoneOS18.5.sdk")
            let swiftMod = sdkRoot.appendingPathComponent("usr/lib/swift/Swift.swiftmodule")
            try FileManager.default.createDirectory(at: swiftMod, withIntermediateDirectories: true)
            try Data().write(to: swiftMod.appendingPathComponent("arm64e-apple-ios.swiftinterface"))
            let swiftTC = RegisteredToolchain(id: "clt-27.0-swift", digest: "sha256:" + String(repeating: "1", count: 64), version: "27.0", path: "/nonexistent", components: ["c-family", "swift"], newestSDK: "27.0")
            let swiftReg = StaticEnvironmentRegistry(toolchains: [swiftTC], sdks: [sdk("18.5", path: sdkRoot.path)])
            let swifty = try store.create(templateID: "wiki.qaq.apelin.dev.app/uikit-swift", name: "Swifty", values: [:], catalog: catalog, registry: swiftReg)
            let sDiags = ProjectCheck(store: store, catalog: catalog, registry: swiftReg).run(projectID: swifty.projectID).diagnostics
            XCTAssertTrue(sDiags.contains { $0.code == "environment.sdk.swiftMacros" && $0.severity == .warning })
            XCTAssertEqual(sDiags.filter { $0.code == "environment.sdk.noSwiftArchitecture" }.map(\.field), ["/architectures/rootless"])

            // roothide Bootstrap refusal + general check diagnostics
            let checked = try store.create(templateID: tweakTemplate, name: "Checked", values: [:], catalog: catalog, registry: sampleRegistry())
            let jbRoot = scratch.appendingPathComponent(".jbroot-F1E6FD3C82204430", isDirectory: true)
            try FileManager.default.createDirectory(at: jbRoot, withIntermediateDirectories: true)
            XCTAssertFalse(ProjectCheck(store: store, catalog: catalog, registry: sampleRegistry(), installRoot: jbRoot.path).run(projectID: checked.projectID).diagnostics.contains { $0.code == "environment.device.toolchain" })
            FileManager.default.createFile(atPath: jbRoot.appendingPathComponent(".thebootstrapped").path, contents: Data("1900".utf8))
            let boot = ProjectCheck(store: store, catalog: catalog, registry: sampleRegistry(), installRoot: jbRoot.path).run(projectID: checked.projectID)
            XCTAssertFalse(boot.passed)
            XCTAssertEqual(boot.diagnostics.first { $0.code == "environment.device.toolchain" }?.message, HostSigning.bootstrapRefusal)

            let incomplete = check.run(projectID: checked.projectID)
            XCTAssertFalse(incomplete.passed); XCTAssertTrue(incomplete.diagnostics.contains { $0.code == "environment.toolchain.incomplete" })
            if let mac = try? macRegistry() {
                let rebound = try store.create(templateID: tweakTemplate, name: "Bound", values: [:], catalog: catalog, registry: mac)
                XCTAssertTrue(ProjectCheck(store: store, catalog: catalog, registry: mac).run(projectID: rebound.projectID).passed)
            }
            try withScratch { empty in
                XCTAssertTrue(ProjectCheck(store: store, catalog: ExtensionCatalog(directory: empty), registry: sampleRegistry()).run(projectID: checked.projectID).diagnostics.contains { $0.code == "extension.support.missing" && $0.fixes == ["installExtension"] })
            }
            let manifestURL = checked.root.appendingPathComponent("apelin-project.json")
            try FileManager.default.removeItem(at: checked.root.appendingPathComponent("Sources/Tweak.m"))
            XCTAssertTrue(check.run(projectID: checked.projectID).diagnostics.contains { $0.code == "project.glob.empty" && $0.field == "/products/0/sources" })
            try String(contentsOf: manifestURL, encoding: .utf8).replacingOccurrences(of: #""section": "Tweaks""#, with: #""section": "Nope""#).write(to: manifestURL, atomically: true, encoding: .utf8)
            XCTAssertTrue(check.run(root: checked.root).diagnostics.contains { $0.code == "project.invalid" && $0.field == "/package/section" })
            XCTAssertThrowsError(try store.locate("00000000-0000-4000-8000-00000000dead"))
        }
    }

    func testEnvironmentStoresReadsRebasesAndPreservesMetadata() throws {
        let empty = EnvironmentStores(dataFolder: DataFolder(home: "/nonexistent-apelin-home"))
        XCTAssertEqual(try empty.toolchains(), []); XCTAssertEqual(try empty.sdks(), []); XCTAssertNil(try empty.defaultSDKID())

        try withScratch { scratch in
            let data = DataFolder(home: scratch.path)
            try FileManager.default.createDirectory(at: data.toolchains, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: data.sdkRegistry, withIntermediateDirectories: true)
            let reqs = SwiftToolchainRequirements(version: "5.7.2", minimumHost: "17.3.1", cpuFeatures: ["FEAT_LRCPC"])
            let compat = ToolchainCompatibility(recommendedSDK: "16.2", verifiedSDKs: ["16.1", "16.2"])
            let installed = ToolchainRecord(id: "clt-27.0-abcdef01", version: "27.0", components: [
                ToolchainComponent(kind: .c, selfCheckPassed: true), ToolchainComponent(kind: .swift, selfCheckPassed: false, problem: "failed"),
            ], path: "/var/jb/usr/lib/apelin/toolchains/clt-27.0-abcdef01", contentDigest: String(repeating: "c", count: 64), newestSDK: "18.5", swiftRequirements: reqs, clangModuleCPUFeatures: [], compatibility: compat)
            let unfinished = ToolchainRecord(id: "clt-26.0", version: "26.0", components: [ToolchainComponent(kind: .c)])
            try JSONCoding.encode(JSONValue.object(["toolchains": .array([JSONValue(encoding: installed), JSONValue(encoding: unfinished)]), "defaultID": .string(installed.id)])).write(to: data.toolchainRegistry)
            for (v, hex) in [("26.0", "d"), ("27.0", "e")] {
                let rec = SDKRecord(id: "iPhoneOS\(v)-\(String(repeating: hex, count: 8))", canonicalName: "iphoneos\(v)", version: v, path: data.sdks.path + "/iPhoneOS\(v)", targets: ["arm64e-ios"], digest: String(repeating: hex, count: 64))
                try JSONCoding.encode(rec).write(to: data.sdkRegistry.appendingPathComponent(rec.id + ".json"))
            }
            try Data("{".utf8).write(to: data.sdkRegistry.appendingPathComponent(".pending.json"))

            let stores = EnvironmentStores(dataFolder: data)
            let found = try XCTUnwrap(stores.toolchains().first)
            XCTAssertEqual(found.components, ["c-family"])
            XCTAssertEqual(found.swiftRequirements, reqs); XCTAssertEqual(found.clangModuleCPUFeatures, []); XCTAssertEqual(found.compatibility, compat)
            XCTAssertTrue(found.reads(sdkVersion: "18.5") && found.reads(sdkVersion: "17.0") && !found.reads(sdkVersion: "27.0"))
            XCTAssertEqual(found.tool("clang").path, "/var/jb/usr/lib/apelin/toolchains/clt-27.0-abcdef01/usr/bin/clang")
            XCTAssertEqual(try stores.defaultToolchainID(), installed.id)
            XCTAssertEqual(try stores.sdks().map(\.digest), ["sha256:" + String(repeating: "d", count: 64), "sha256:" + String(repeating: "e", count: 64)])
            XCTAssertEqual(try stores.defaultSDKID(), "iPhoneOS27.0-eeeeeeee")
        }

        // roothide reboot root rebasing (#34)
        try withScratch { scratch in
            let old = scratch.path + "/.jbroot-F1E6FD3C82204430"
            let new = scratch.appendingPathComponent(".jbroot-809D56B82B2E1CEA")
            let data = DataFolder(home: new.appendingPathComponent("var/mobile").path)
            try FileManager.default.createDirectory(at: data.toolchains, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: data.sdkRegistry, withIntermediateDirectories: true)
            let tc = ToolchainRecord(id: "clt-27.0-abcdef01", version: "27.0", components: [.init(kind: .c, selfCheckPassed: true)], path: old + "/usr/lib/apelin/toolchains/clt-27.0-abcdef01", contentDigest: String(repeating: "c", count: 64))
            try JSONCoding.encode(JSONValue.object(["toolchains": .array([JSONValue(encoding: tc)])])).write(to: data.toolchainRegistry)
            let sdkRec = SDKRecord(id: "iPhoneOS27.0-eeeeeeee", canonicalName: "iphoneos27.0", version: "27.0", path: old + "/var/mobile/Documents/wiki.qaq.apelin/SDKs/iPhoneOS27.0-eeeeeeee", targets: ["arm64e-ios"], digest: String(repeating: "e", count: 64))
            try JSONCoding.encode(sdkRec).write(to: data.sdkRegistry.appendingPathComponent(sdkRec.id + ".json"))

            XCTAssertEqual(try EnvironmentStores(dataFolder: data).toolchains().first?.path, new.path + "/usr/lib/apelin/toolchains/clt-27.0-abcdef01")
            XCTAssertEqual(try EnvironmentStores(dataFolder: data).sdks().first?.path, data.sdks.path + "/iPhoneOS27.0-eeeeeeee")
            let reg = RegisteredEnvironment.read(data)
            XCTAssertEqual(reg.toolchains.first?.path, new.path + "/usr/lib/apelin/toolchains/clt-27.0-abcdef01")
            XCTAssertEqual(reg.sdks.first?.path, data.sdks.path + "/iPhoneOS27.0-eeeeeeee")
        }
    }
}

func macRegistry() throws -> StaticEnvironmentRegistry {
    func run(_ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun"); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        try p.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.executableNotLoadable) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let clang = try run(["--sdk", "iphoneos", "--find", "clang"])
    let tc = URL(fileURLWithPath: clang).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
    let sdk = try run(["--sdk", "iphoneos", "--show-sdk-path"])
    let ver = try run(["--sdk", "iphoneos", "--show-sdk-version"])
    return StaticEnvironmentRegistry(
        toolchains: [RegisteredToolchain(id: "xcode-default", digest: "sha256:" + String(repeating: "a", count: 64), version: "xcode", path: tc, components: ["c-family", "swift"])],
        sdks: [RegisteredSDK(id: "iPhoneOS\(ver)-xcode", digest: "sha256:" + String(repeating: "b", count: 64), version: ver, path: sdk)],
    )
}
