@testable import ApelinToolHost
import Darwin
import Foundation
import Testing

private final class BundleToken {}

var fakeToolExecutable: String {
    Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("FakeToolExtension").path
}

final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) {
        lock.withLock { storage.append(line) }
    }

    var lines: [String] {
        lock.withLock { storage }
    }
}

@Suite("ToolHostClient")
struct ToolHostClientTests {
    private func makeClient(
        limits: ToolProtocolLimits = .init(), env: [String: String] = [:],
        manifest: ToolManifest? = nil, log: LogCollector? = nil,
    ) -> ToolHostClient {
        let merged = ToolHostClient.Configuration.defaultEnvironment().merging(env) { _, new in new }
        let handler: (@Sendable (String) -> Void)? = log.map { collector in { @Sendable line in collector.append(line) } }
        return ToolHostClient(configuration: .init(executable: fakeToolExecutable, environment: merged, limits: limits, manifest: manifest, logHandler: handler))
    }

    private func withClient(
        limits: ToolProtocolLimits = .init(), env: [String: String] = [:], manifest: ToolManifest? = nil,
        log: LogCollector? = nil, _ body: (ToolHostClient, ToolExtensionHello) async throws -> Void,
    ) async throws {
        let client = makeClient(limits: limits, env: env, manifest: manifest, log: log)
        let hello = try await client.start()
        try await body(client, hello)
        await client.terminate()
    }

    @Test func `good calls errors and logs`() async throws {
        let log = LogCollector(), client = makeClient(log: log)
        let hello = try await client.start()
        #expect(hello.peer.name == "wiki.qaq.apelin.agent-tools.fake" && hello.protocolVersion == ToolProtocol.version && hello.tools.contains("echo") && hello.maxConcurrentCalls == 2)
        #expect(await client.call(tool: "echo", arguments: ["text": "hello, tool"]).result?.text == "hello, tool")
        #expect(await client.call(tool: "echo", arguments: ["text": "second"]).result?.text == "second")
        #expect(await client.call(tool: "print").result?.text == "printed")
        let failed = await client.call(tool: "fail")
        #expect(failed.failure?.code == .toolFailed && failed.failure?.message == "deliberate failure")
        #expect(await client.call(tool: "echo", arguments: ["wrong": 1]).failure?.code == .invalidArguments)
        #expect(await client.call(tool: "nonexistent").failure?.code == .unknownTool && client.isRunning)
        #expect(await client.terminate() == .exited(0) && log.lines.contains("stray stdout line"))
    }

    @Test func `protocol violations and crash`() async throws {
        let garbage = makeClient(); try await garbage.start()
        #expect(await garbage.call(tool: "garbage").failure?.code == .badFrame)
        #expect(await garbage.waitForExit() == .signalled(SIGKILL) && !garbage.isRunning)
        #expect(await garbage.call(tool: "echo", arguments: ["text": "x"]).failure?.code == .extensionNotRunning)

        let small = ToolProtocolLimits(maxFrameBytes: 64 * 1024)
        let huge = makeClient(limits: small); try await huge.start()
        #expect(await huge.call(tool: "huge", arguments: ["bytes": 200_000]).failure?.code == .frameTooLarge)
        _ = await huge.waitForExit()

        try await withClient(limits: small) { big, _ in
            #expect(await big.call(tool: "bigResult", arguments: ["bytes": 100_000]).failure?.code == .resultTooLarge)
            #expect(await big.call(tool: "echo", arguments: ["text": "still here"]).result?.text == "still here")
        }

        let log = LogCollector(), crash = makeClient(log: log); try await crash.start()
        let crashed = await crash.call(tool: "crash")
        #expect(crashed.failure?.code == .extensionCrashed && crashed.failure?.message.contains("signal \(SIGABRT)") == true && crashed.failure?.message.contains("about to crash") == true)
        #expect(await crash.waitForExit() == .signalled(SIGABRT) && log.lines.contains("about to crash"))
    }

    @Test func `timeouts cancellation and terminate`() async throws {
        func startSleep(_ client: ToolHostClient, id: String? = nil) async throws -> Task<ToolCallOutcome, Never> {
            let task = Task { await client.call(tool: "sleep", arguments: ["seconds": 10], requestID: id) }
            try await Task.sleep(nanoseconds: 200_000_000)
            return task
        }
        try await withClient { client, _ in
            let started = Date()
            #expect(await client.call(tool: "sleep", arguments: ["seconds": 10], timeout: 0.3).failure?.code == .timeout && Date().timeIntervalSince(started) < 2)
            #expect(await client.call(tool: "echo", arguments: ["text": "after timeout"]).result?.text == "after timeout")

            let task = try await startSleep(client); task.cancel()
            #expect(await task.value.failure?.code == .cancelled)
            let explicit = try await startSleep(client, id: "sleepy"); client.cancel(requestID: "sleepy")
            #expect(await explicit.value.failure?.code == .cancelled)

            async let first = client.call(tool: "sleep", arguments: ["seconds": 0.1], timeout: 3)
            async let second = client.call(tool: "sleep", arguments: ["seconds": 0.1], timeout: 3)
            #expect(await [first, second].allSatisfy { $0.result != nil })
        }

        let stuck = makeClient(limits: ToolProtocolLimits(cancelGrace: 0.5)); try await stuck.start()
        #expect(await stuck.call(tool: "hang", timeout: 0.3).failure?.code == .timeout)
        #expect(await stuck.waitForExit() == .signalled(SIGKILL))
        let after = await stuck.call(tool: "echo", arguments: ["text": "x"])
        #expect(after.failure?.code == .extensionNotRunning && after.failure?.message.contains("did not end") == true)

        // Timing out while claiming a missing result file must release the slot without killing the extension.
        try await withClient(limits: ToolProtocolLimits(cancelGrace: 0.8, attachmentWait: 0.5)) { claim, _ in
            #expect(await claim.call(tool: "missingFile", timeout: 0.2).failure?.code == .timeout)
            try await Task.sleep(nanoseconds: 1_200_000_000)
            #expect(claim.isRunning)
            #expect(await claim.call(tool: "echo", arguments: ["text": "still here"]).result?.text == "still here")
        }

        let term = makeClient(); try await term.start()
        let inFlight = try await startSleep(term)
        await term.terminate()
        #expect(await inFlight.value.failure?.code == .extensionTerminated)
    }

    @Test func `concurrency and start guards`() async throws {
        try await withClient { client, _ in
            let started = Date()
            async let a = client.call(tool: "sleep", arguments: ["seconds": 0.4])
            async let b = client.call(tool: "sleep", arguments: ["seconds": 0.4])
            async let c = client.call(tool: "sleep", arguments: ["seconds": 0.4])
            #expect(await [a, b, c].allSatisfy { $0.result != nil } && Date().timeIntervalSince(started) >= 0.8)
        }
        let mismatched = makeClient(env: ["FAKE_PROTOCOL_VERSIONS": "99"])
        #expect(await #expect(throws: ToolCallFailure.self) { try await mismatched.start() }?.code == .protocolVersionMismatch && !mismatched.isRunning)
        #expect(await #expect(throws: ToolCallFailure.self) { try await ToolHostClient(configuration: .init(executable: "/nonexistent/extension")).start() }?.code == .extensionNotRunning)

        let echo = ToolDescriptor(name: "echo", description: "Echo.", parameters: ["type": "object"], risk: .readOnly)
        let manifest = ToolManifest(id: "wiki.qaq.apelin.agent-tools.fake", name: "Fake", version: "1.0", license: "MIT", executable: "fake", tools: [echo])
        try await withClient(manifest: manifest) { auth, _ in
            #expect(await auth.call(tool: "hang").failure?.code == .unknownTool)
        }
        var missing = manifest
        missing.tools.append(ToolDescriptor(name: "absent", description: "Absent.", parameters: ["type": "object"], risk: .readOnly))
        await #expect(throws: ToolCallFailure.self) { try await makeClient(manifest: missing).start() }
        await #expect(throws: ToolCallFailure.self) { try await makeClient(env: ["FAKE_EXTENSION_ID": "someone.else"], manifest: manifest).start() }
    }

    @Test func `attachments travel as read only descriptors and reject directories`() async throws {
        try await withClient { client, _ in
            func writeTemp(_ suffix: String, _ bytes: String) -> String {
                let path = NSTemporaryDirectory() + "apelin-tool-\(suffix)-\(getpid())"
                FileManager.default.createFile(atPath: path, contents: Data(bytes.utf8))
                return path
            }
            let path = writeTemp("attachment", "hello"); defer { unlink(path) }
            let pathResult = try #require(try await client.call(tool: "inspect", attachments: [ToolOutgoingAttachment(path: path, argument: "file", mimeType: "text/plain")]).result)
            guard case let .file(reversed)? = pathResult.content.last else { Issue.record("no file"); return }
            #expect(try pathResult.text.hasPrefix("received 5 bytes") && reversed.mimeType == "application/octet-stream" && (reversed.readAll()) == Data("olleh".utf8))

            let copyPath = writeTemp("copy", "abc\u{0}def")
            let fd = open(copyPath, O_RDONLY | O_CLOEXEC); unlink(copyPath); defer { close(fd) }
            let fdResult = try #require(try await client.call(tool: "inspect", attachments: [ToolOutgoingAttachment(duplicating: fd, argument: "file", name: "copy")]).result)
            guard case let .file(returned)? = fdResult.content.last else { Issue.record("no file"); return }
            #expect(fdResult.text.hasPrefix("received 7 bytes") && fdResult.text.hasSuffix("read-only"))
            #expect(try returned.byteCount == 7 && (returned.readAll()) == Data("fed\u{0}cba".utf8) && (fcntl(returned.descriptor, F_GETFL) & O_ACCMODE) == O_RDONLY)

            #expect(try await client.call(tool: "inspect", attachments: [ToolOutgoingAttachment(path: NSTemporaryDirectory(), argument: "file")]).failure?.code == .attachmentRejected)
        }
    }
}
