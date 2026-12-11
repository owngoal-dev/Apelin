@testable import ApelinBuild
import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

enum Repository {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let extensions = root.appendingPathComponent("Extensions/Development")
    static let catalog = ExtensionCatalog(directory: extensions)
}

func scratchDirectory(_ label: String = "apelin-i3-build") throws -> URL {
    let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("\(label).\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return URL(fileURLWithPath: CanonicalPath.resolve(url.path)!, isDirectory: true)
}

func makeHome(in scratch: URL) throws -> (home: URL, store: ProjectStore) {
    let home = scratch.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home.appendingPathComponent("Documents/wiki.qaq.apelin"), withIntermediateDirectories: true)
    return (home, ProjectStore(dataFolder: DataFolder(home: home.path)))
}

func makeWorker(in scratch: URL, installRoot: String = "/var/jb", registry: EnvironmentRegistry? = nil, extensions: Bool = true) throws -> (home: URL, worker: BuildWorker) {
    let (home, _) = try makeHome(in: scratch)
    return (home, BuildWorker(installRoot: installRoot, home: home.path, registry: registry, extensionDirectory: extensions ? Repository.extensions : nil))
}

func installRoot(for bootstrap: Bootstrap) -> String {
    bootstrap == .rootless ? "/var/jb" : "/var/containers/Bundle/Application/.jbroot-0123456789ABCDEF"
}

func editManifest(at root: URL, _ change: (inout [String: Any]) throws -> Void) throws {
    let manifest = root.appendingPathComponent(ProjectStore.projectFileName)
    var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
    try change(&document)
    try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes]).write(to: manifest)
}

@discardableResult
func runTool(_ tool: String, _ arguments: [String], in directory: URL? = nil) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    if let directory {
        process.currentDirectoryURL = directory
    }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// Xcode's tools and iPhoneOS SDK as a registry, or `APELIN_TEST_TOOLCHAIN` + `APELIN_TEST_SDK` under review.
func requireMacRegistry() throws -> StaticEnvironmentRegistry {
    func registry(id: String, version: String, toolchain: String, components: [String], sdkID: String, sdkVersion: String, sdk: String) -> StaticEnvironmentRegistry {
        StaticEnvironmentRegistry(
            toolchains: [RegisteredToolchain(id: id, digest: "sha256:" + String(repeating: "a", count: 64), version: version, path: toolchain, components: components)],
            sdks: [RegisteredSDK(id: sdkID, digest: "sha256:" + String(repeating: "b", count: 64), version: sdkVersion, path: sdk)],
        )
    }
    let env = ProcessInfo.processInfo.environment
    if let toolchain = env["APELIN_TEST_TOOLCHAIN"], let sdk = env["APELIN_TEST_SDK"] {
        guard let settings = try? Data(contentsOf: URL(fileURLWithPath: sdk).appendingPathComponent("SDKSettings.json")),
              let sdkVersion = ((try? JSONSerialization.jsonObject(with: settings)) as? [String: Any])?["Version"] as? String
        else { throw XCTSkip("no iPhoneOS SDK on this Mac") }
        return registry(id: "clt-under-review", version: "review", toolchain: toolchain, components: ["c-family"], sdkID: "iPhoneOS\(sdkVersion)-review", sdkVersion: sdkVersion, sdk: sdk)
    }
    guard let clang = try? runTool("/usr/bin/xcrun", ["--sdk", "iphoneos", "--find", "clang"]), clang.status == 0,
          let sdk = try? runTool("/usr/bin/xcrun", ["--sdk", "iphoneos", "--show-sdk-path"]), sdk.status == 0,
          let version = try? runTool("/usr/bin/xcrun", ["--sdk", "iphoneos", "--show-sdk-version"]), version.status == 0
    else { throw XCTSkip("no iPhoneOS SDK on this Mac") }
    let toolchain = URL(fileURLWithPath: clang.output.trimmingCharacters(in: .whitespacesAndNewlines)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
    let sdkVersion = version.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return registry(id: "xcode-default", version: "xcode", toolchain: toolchain, components: ["c-family", "swift"], sdkID: "iPhoneOS\(sdkVersion)-xcode", sdkVersion: sdkVersion, sdk: sdk.output.trimmingCharacters(in: .whitespacesAndNewlines))
}

final class Collector: BuildReporter, @unchecked Sendable {
    private let lock = PthreadLock()
    private(set) var stages: [String] = []
    private(set) var lines: [String] = []
    private(set) var diagnostics: [ProjectDiagnostic] = []

    func stage(_ name: String, product: String?) {
        lock.withLock { stages.append(product.map { "\(name):\($0)" } ?? name) }
    }

    func log(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    func diagnostic(_ diagnostic: ProjectDiagnostic) {
        lock.withLock { diagnostics.append(diagnostic) }
    }
}

final class BuildEvents: @unchecked Sendable {
    private let lock = PthreadLock()
    private var all: [(TaskID, String, JSONValue?)] = []
    let finished = DispatchSemaphore(value: 0)

    func append(_ taskID: TaskID, _ kind: String, _ payload: JSONValue?) {
        lock.withLock { all.append((taskID, kind, payload)) }
        if kind == TaskEvent.stateKind {
            finished.signal()
        }
    }

    var last: JSONValue? {
        lock.withLock { all.last?.2 }
    }

    var state: String? {
        last?["state"]?.stringValue
    }

    var stages: [String] {
        payloads("stage").compactMap { $0["stage"]?.stringValue }
    }

    var logLines: [String] {
        payloads("log").compactMap { $0["line"]?.stringValue }
    }

    func payloads(_ kind: String) -> [JSONValue] {
        lock.withLock { all.filter { $0.1 == kind }.compactMap(\.2) }
    }

    func artifact() throws -> BuildArtifact {
        try XCTUnwrap(payloads("artifact").first).decode(BuildArtifact.self)
    }
}

func runWorkerBuild(_ worker: BuildWorker, _ request: BuildStartRequest, taskID: TaskID = TaskID.make(), resumed: Bool = false, timeout: TimeInterval = 120) throws -> (TaskID, BuildEvents) {
    let events = BuildEvents()
    try worker.buildStart(request, taskID: taskID, resumed: resumed) { events.append($0, $1, $2) }
    XCTAssertEqual(events.finished.wait(timeout: .now() + timeout), .success)
    return (taskID, events)
}
