import ApelinCore
import ApelinDebArchive
import ApelinEnvironment
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

// Test harness (`make harness`): runs EnvironmentWorker with HarnessBackend over fd 3,
// or unpacks a `.deb` into a root directory like irisind. Never shipped.

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "worker": serveWorker()
case "unpack" where arguments.count >= 4:
    do { try unpack(arguments[2], into: arguments[3], stripping: arguments.count > 4 ? arguments[4] : ""); exit(0) }
    catch { fputs("unpack: \(error)\n", stderr); exit(1) }
default:
    fputs("usage: apelin-environment-harness worker | unpack <deb> <root> [<prefix>]\n", stderr)
    exit(EX_USAGE)
}

func serveWorker() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let channel = WorkerChannel(adopting: 3), worker = Locked<EnvironmentWorker?>(nil)
    channel.onClose { exit(0) }
    channel.onControl { frame in
        switch frame.header.name {
        case WorkerControl.assign?:
            guard let assignment = try? JSONCoding.decode(WorkerAssignment.self, from: frame.body), assignment.role == .environment else { exit(EX_PROTOCOL) }
            setenv("HOME", assignment.home, 1)
            worker.value = EnvironmentWorker(
                layout: EnvironmentLayout(assignment: assignment), backend: HarnessBackend(),
                installer: HostPackageInstaller(host: ApelinService(transport: ChannelTransport(channel: channel))),
                emit: { try? channel.sendEvent(taskID: $0, kind: $1, payload: $2) },
            )
            try? channel.sendControl(WorkerControl.ready)
        case WorkerControl.cancel?:
            if let taskID = frame.header.taskID {
                worker.value?.cancel(taskID)
            }
        default: break
        }
    }
    channel.onRequest { request in
        guard let active = worker.value else { return (.failure(request.request.requestID, ApelinError(.unavailable, "no assignment yet")), []) }
        return await active.handle(request)
    }
    channel.start()
    dispatchMain()
}

/// Minimal `ToolchainBackend` for end-to-end host tests; touching
/// `Environment/harness-fail-self-test` makes the C self-test fail.
struct HarnessBackend: ToolchainBackend {
    static let id = "a1b2c3d4e5f60718293a4b5c"

    func catalog() async throws -> [ToolchainProduct] {
        [ToolchainProduct(productID: "099-00027", version: "27.0", url: "https://example.invalid/CLTools_Executables.pkg", size: 4, upstreamDigest: "0", upstreamDigestAlgorithm: "xar-toc-sha1")]
    }

    func prepare(product: ToolchainProduct, components: [ToolchainComponentKind], staging _: URL, output: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> PreparedToolchain {
        for stage in ["downloading", "extracting", "adapting"] {
            progress(ToolchainBackendProgress(stage: stage))
        }
        let manager = FileManager.default
        if !manager.fileExists(atPath: output.appendingPathComponent("manifest.json").path) {
            try? manager.removeItem(at: output)
            for folder in ["usr/bin", "usr/lib/clang/27/include"] {
                try manager.createDirectory(at: output.appendingPathComponent(folder), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let clang = output.appendingPathComponent("usr/bin/clang"), header = output.appendingPathComponent("usr/lib/clang/27/include/stddef.h")
            try Data("#!/bin/sh\necho apelin-ok\n".utf8).write(to: clang); chmod(clang.path, 0o700)
            try Data("typedef unsigned long size_t;\n".utf8).write(to: header); chmod(header.path, 0o600)
            try manager.createSymbolicLink(atPath: output.appendingPathComponent("usr/bin/cc").path, withDestinationPath: "clang")
            let files = try Dictionary(uniqueKeysWithValues: ["usr/bin/clang", "usr/lib/clang/27/include/stddef.h"].map { try ($0, sha256(output.appendingPathComponent($0))) })
            try JSONSerialization.data(withJSONObject: ["id": Self.id, "files": files], options: [.sortedKeys]).write(to: output.appendingPathComponent("manifest.json"))
        }
        progress(ToolchainBackendProgress(stage: "packaging"))
        let manifest = try Data(contentsOf: output.appendingPathComponent("manifest.json"))
        let files = try (JSONSerialization.jsonObject(with: manifest) as? [String: Any])?["files"] as? [String: String] ?? [:]
        return PreparedToolchain(id: Self.id, product: product, components: components, tree: output, files: files, installRelativePath: "usr/lib/apelin/toolchains/" + Self.id, manifest: manifest)
    }

    func installAndValidate(_ prepared: PreparedToolchain, installRoot: URL, sdk: URL, journal _: URL, scratch _: URL, install: @escaping ToolchainInstallStep, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult] {
        guard CanonicalPath.resolve(installRoot.path) == installRoot.path, CanonicalPath.resolve(sdk.path) == sdk.path else {
            throw ApelinError(.internal, "the install root and the SDK must come canonical")
        }
        guard FileManager.default.fileExists(atPath: sdk.appendingPathComponent("SDKSettings.json").path) else {
            throw ApelinError(.internal, "the SDK is not a registered SDK")
        }
        let destination = installRoot.appendingPathComponent(prepared.installRelativePath)
        progress(ToolchainBackendProgress(stage: "installing"))
        if (try? verify(prepared, at: destination)) == nil {
            try await install(prepared)
        }
        try Task.checkCancellation()
        try verify(prepared, at: destination)

        progress(ToolchainBackendProgress(stage: "validating"))
        let failing = FileManager.default.fileExists(atPath: (ProcessInfo.processInfo.environment["HOME"] ?? "") + "/Documents/wiki.qaq.apelin/Environment/harness-fail-self-test")
        let passed = try run(destination.appendingPathComponent("usr/bin/clang")).contains("apelin-ok")
        return ["C", "C++", "ObjC"].map { language in
            ToolchainSelfTestResult(language: language, architecture: "arm64", passed: passed && !(failing && language == "C"), detail: "ran \(destination.path)/usr/bin/clang against \(sdk.path)")
        }
    }

    func verify(_ prepared: PreparedToolchain, at root: URL) throws {
        let canonicalRoot = CanonicalPath.resolve(root.path) ?? root.path
        for (relative, digest) in prepared.files {
            let file = root.appendingPathComponent(relative)
            guard let resolved = CanonicalPath.resolve(file.path), CanonicalPath.isCanonical(resolved, inside: canonicalRoot),
                  try sha256(file) == digest
            else { throw ApelinError(.internal, "toolchain content digest mismatch: \(relative)") }
            var metadata = stat()
            guard stat(file.path, &metadata) == 0, metadata.st_mode & 0o022 == 0, metadata.st_mode & 0o044 == 0o044 else {
                throw ApelinError(.internal, "\(relative) is not installed readable by all and writable by its owner alone")
            }
        }
    }

    func run(_ executable: URL) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = executable; process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

func sha256(_ url: URL) throws -> String {
    try SHA256.hash(data: Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

func unpack(_ deb: String, into root: String, stripping prefix: String) throws {
    let contents = try DebArchiveReader.contents(of: .path(deb), contentsLimit: 64 << 20)
    let manager = FileManager.default
    var written: [String] = []
    for entry in contents.entries {
        var path = entry.path
        if !prefix.isEmpty {
            guard path == prefix || path.hasPrefix(prefix + "/") else { throw ApelinError(.badRequest, "\(path) is outside \(prefix)") }
            path = String(path.dropFirst(prefix.count))
        }
        guard CanonicalPath.isPlainRelative(String(path.drop { $0 == "/" })) || path.isEmpty || path == "/" else { continue }
        let target = root + path
        switch entry.kind {
        case .directory:
            if !manager.fileExists(atPath: target) {
                try manager.createDirectory(atPath: target, withIntermediateDirectories: true)
            }
            chmod(target, mode_t(entry.mode))
        case .file:
            try (entry.contents ?? Data()).write(to: URL(fileURLWithPath: target))
            chmod(target, mode_t(entry.mode))
            written.append(target)
        case let .symbolicLink(destination):
            try? manager.removeItem(atPath: target)
            try manager.createSymbolicLink(atPath: target, withDestinationPath: destination)
            written.append(target)
        default: throw ApelinError(.badRequest, "\(entry.path): not a file, folder or link")
        }
    }
    print(written.joined(separator: "\n"))
}
