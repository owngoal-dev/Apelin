@testable import ApelinBuild
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class ToolRunnerTests: XCTestCase {
    private func run(_ executable: String, _ arguments: [String] = [], in dir: String = "/", cancellation: BuildCancellation = BuildCancellation()) throws -> ToolResult {
        try ToolRunner.run(ToolInvocation(executable: executable, arguments: arguments, workingDirectory: dir, environment: ["PATH": "/usr/bin:/bin"]), cancellation: cancellation)
    }

    func testArgumentsAreNotInterpreted() throws {
        XCTAssertEqual(try run("/bin/echo", ["$HOME;", "`id`", "a b"]), ToolResult(status: 0, output: "$HOME; `id` a b\n"))
    }

    func testWorkingDirectoryStatusAndStderr() throws {
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        XCTAssertEqual(try run("/bin/pwd", in: scratch.path).output.trimmingCharacters(in: .newlines), scratch.path)
        let failing = try run("/bin/ls", ["/nonexistent-apelin"])
        XCTAssertTrue(failing.status != 0 && failing.output.contains("nonexistent-apelin"))
    }

    func testDescriptorsAreNotInherited() throws {
        let opened = open("/dev/null", O_RDONLY), leaked = dup2(opened, 47)
        close(opened)
        defer { close(leaked) }
        let descriptors = try run("/bin/sh", ["-c", "ls /dev/fd"]).output.split(whereSeparator: \.isNewline).compactMap { Int($0) }
        XCTAssertFalse(descriptors.contains(Int(leaked)), "\(descriptors)")
    }

    func testCancellationKillsTheProcessGroup() throws {
        let cancellation = BuildCancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { cancellation.cancel() }
        let started = Date()
        XCTAssertThrowsError(try run("/bin/sh", ["-c", "sleep 30 & sleep 30; wait"], cancellation: cancellation)) { XCTAssertTrue($0 is BuildCancelled) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertThrowsError(try run("/bin/echo", cancellation: cancellation))
    }
}

final class ToolDiagnosticsTests: XCTestCase {
    func testClangLines() {
        let output = """
        /p/Hello/Sources/Tweak.m:12:5: error: use of undeclared identifier 'x'
        Sources/Tweak.m:3:1: warning: unused variable 'y' [-Wunused-variable]
        ./Sources/a.h:1:10: fatal error: 'missing.h' file not found
            12 |     x = 1;
        1 error generated.
        ld: warning: dylib (/x/libsubstrate.tbd) was built for newer iOS version (17.0) than being linked (16.0)
        ld: library 'nope' not found
        clang: error: linker command failed with exit code 1 (use -v to see invocation)
        Undefined symbols for architecture arm64e:
        """
        let diagnostics = ToolDiagnostics.parse(output, tool: "clang", projectRoot: "/p/Hello")
        XCTAssertEqual(diagnostics.count, 7, "\(diagnostics)")
        XCTAssertEqual(diagnostics[0], ProjectDiagnostic(code: "clang.error", severity: .error, message: "use of undeclared identifier 'x'", file: "Sources/Tweak.m", line: 12, column: 5))
        XCTAssertEqual(diagnostics.map(\.severity), [.error, .warning, .error, .warning, .error, .error, .error])
        XCTAssertEqual(diagnostics[2].file, "Sources/a.h")
        XCTAssertNil(diagnostics[3].file)
        XCTAssertEqual(diagnostics[4].message, "library 'nope' not found")
    }
}

final class PackagerControlTests: XCTestCase {
    /// `Icon`, `Depiction` and `SileoDepiction` appear in order after `Name` only when set (issue #44).
    func testTheIconAndTheDepictionsAreWrittenOnlyWhenTheProjectHasThem() throws {
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (home, store) = try makeHome(in: scratch)
        let toolchain = RegisteredToolchain(id: "clt-27.0-sample", digest: "sha256:" + String(repeating: "1", count: 64), version: "27.0", path: "/nonexistent", components: ["c-family"])
        let sdk = RegisteredSDK(id: "iPhoneOS27.0-00000000", digest: "sha256:" + String(repeating: "2", count: 64), version: "27.0", path: "/nonexistent")
        let created = try store.create(templateID: "wiki.qaq.apelin.dev.tweak/objc-hook", name: "Icon Tweak", values: [:], catalog: Repository.catalog, registry: StaticEnvironmentRegistry(toolchains: [toolchain], sdks: [sdk]))
        var inputs = try BuildInputs(buildID: "control", projectRoot: created.root, project: store.locate(created.projectID).project, configuration: .release, bootstrap: .rootless, toolchain: toolchain, sdk: sdk, catalog: Repository.catalog, workDirectory: scratch, installRoot: "/var/jb", home: home.path)
        let icon = "https://owngoal-dev.github.io/Apelin/icons/wiki.qaq.apelin.dev.tweak.png"
        let page = "https://example.github.io/repo/depictions/local.apelin.icon-tweak/"
        let native = page + "depiction.json"
        let baseHead = ["Package", "Version", "Architecture", "Description", "Name"]
        let baseTail = ["Author", "Maintainer", "Section", "Depends"]

        let cases: [(icon: String?, depiction: String?, sileo: String?, extra: [String], contains: String?, absent: [String])] = [
            (icon, nil, nil, ["Icon"], "\nIcon: \(icon)\n", ["Depiction"]),
            (nil, nil, nil, [], nil, ["Icon:"]),
            (icon, page, native, ["Icon", "Depiction", "SileoDepiction"], "\nIcon: \(icon)\nDepiction: \(page)\nSileoDepiction: \(native)\n", []),
            (icon, nil, native, ["Icon", "SileoDepiction"], nil, ["\nDepiction:"]),
        ]
        for item in cases {
            inputs.project.package.icon = item.icon
            inputs.project.package.depiction = item.depiction
            inputs.project.package.sileoDepiction = item.sileo
            let control = try Packager(inputs: inputs, products: BuildProducts(products: [], dsyms: [], log: ""), shell: "/bin/sh").control()
            XCTAssertEqual(control["Icon"], item.icon)
            XCTAssertEqual(control["Depiction"], item.depiction)
            XCTAssertEqual(control["SileoDepiction"], item.sileo)
            XCTAssertEqual(control.fields.map(\.name), baseHead + item.extra + baseTail)
            let rendered = try control.rendered()
            if let snippet = item.contains {
                XCTAssertTrue(rendered.contains(snippet))
            }
            for forbidden in item.absent {
                XCTAssertFalse(rendered.contains(forbidden), forbidden)
            }
        }
    }
}

final class ManifestAndBootstrapTests: XCTestCase {
    func testBootstrapResolutionFromAssignment() {
        let jbroot = "/var/containers/Bundle/Application/.jbroot-0123456789ABCDEF"
        for (installRoot, home, expected) in [
            ("/var/jb", "/var/mobile", Bootstrap.rootless),
            ("/private/preboot/ABC/jb-X/procursus", "/var/mobile", .rootless),
            (jbroot, jbroot + "/var/mobile", .roothide),
            (jbroot + "x", jbroot + "/var/mobile", .rootless),
        ] {
            XCTAssertEqual(Bootstrap.resolve(installRoot: installRoot, home: home), expected, installRoot)
        }
    }

    /// A manifest digested as a build/package file (directly or via symlink) is left untouched.
    func testAManifestThePackageCarriesIsLeftAsItIs() throws {
        let root = try scratchDirectory("apelin-manifest")
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = root.appendingPathComponent(ProjectStore.projectFileName)
        let oneLine = Data(#"{"schemaVersion":1,"projectID":"p","kind":"workspace","buildSystem":"external"}"#.utf8)
        try oneLine.write(to: manifest)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("self.json").path, withDestinationPath: ProjectStore.projectFileName)

        for checked in [[ProjectStore.projectFileName: "sha256:x"], ["self.json": "sha256:x"]] {
            XCTAssertEqual(ManifestFormatting.run(projectRoot: root, checkedFiles: checked), "apelin-project.json was left as it is: the build or the package takes it as a file")
            XCTAssertEqual(try Data(contentsOf: manifest), oneLine)
        }
        XCTAssertEqual(ManifestFormatting.run(projectRoot: root, checkedFiles: ["Sources/Tweak.m": "sha256:x"])?.hasPrefix("formatted apelin-project.json"), true)
        XCTAssertEqual(try Data(contentsOf: manifest), ProjectManifestFormat.formatted(oneLine))
    }
}
