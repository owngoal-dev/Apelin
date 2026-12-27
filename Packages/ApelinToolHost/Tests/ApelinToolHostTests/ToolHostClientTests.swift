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

    @Test func `fork and drop wires descriptors and fails closed when drop fails`() throws {
        let input = try ToolAttachmentChannel.makePipe()
        let output = try ToolAttachmentChannel.makePipe()
        let errors = try ToolAttachmentChannel.makePipe()
        let sockets = try ToolAttachmentChannel.makePair()
        var openFDs = [input.read, input.write, output.read, output.write, errors.read, errors.write, sockets.0, sockets.1]
        func closeOnce(_ fd: Int32) {
            if let index = openFDs.firstIndex(of: fd) {
                openFDs.remove(at: index)
                close(fd)
            }
        }
        defer { openFDs.forEach { close($0) } }
        _ = "ok".withCString { Darwin.write(input.write, $0, 2) }
        closeOnce(input.write)

        func cStrings(_ items: [String]) -> [UnsafeMutablePointer<CChar>?] {
            items.map { strdup($0) } + [nil]
        }
        let argv = cStrings(["/bin/sh", "-c", "cat; printf ':err' >&2"])
        let envp = cStrings(["PATH=/usr/bin:/bin"])
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

        let pid = try ExtensionProcess.forkAndDrop(
            executable: "/bin/sh", argv: argv, envp: envp,
            stdinFD: input.read, stdoutFD: output.write, stderrFD: errors.write,
            attachmentFD: sockets.1, dropTo: nil,
        )
        closeOnce(output.write); closeOnce(errors.write); closeOnce(sockets.1)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        var outBuf = [UInt8](repeating: 0, count: 64), errBuf = [UInt8](repeating: 0, count: 64)
        let outN = outBuf.withUnsafeMutableBytes { read(output.read, $0.baseAddress, $0.count) }
        let errN = errBuf.withUnsafeMutableBytes { read(errors.read, $0.baseAddress, $0.count) }
        #expect(status == 0 && String(decoding: outBuf[..<max(0, outN)], as: UTF8.self) == "ok" && String(decoding: errBuf[..<max(0, errN)], as: UTF8.self) == ":err")

        // High attachmentTarget >= 10 (collides with old hardcoded reportWrite=10) + FD_CLOEXEC clearing.
        let highIn = try ToolAttachmentChannel.makePipe()
        let highOut = try ToolAttachmentChannel.makePipe()
        let highErr = try ToolAttachmentChannel.makePipe()
        let highAtt = try ToolAttachmentChannel.makePipe()
        var highFDs = [highIn.read, highIn.write, highOut.read, highOut.write, highErr.read, highErr.write, highAtt.read, highAtt.write]
        func closeHigh(_ fd: Int32) {
            if let index = highFDs.firstIndex(of: fd) {
                highFDs.remove(at: index)
                close(fd)
            }
        }
        defer { highFDs.forEach { close($0) } }
        #expect(fcntl(highIn.read, F_GETFD) & FD_CLOEXEC != 0 && fcntl(highAtt.read, F_GETFD) & FD_CLOEXEC != 0)
        _ = "in".withCString { Darwin.write(highIn.write, $0, 2) }
        _ = "att12".withCString { Darwin.write(highAtt.write, $0, 5) }
        closeHigh(highIn.write); closeHigh(highAtt.write)

        let highTarget: Int32 = 12
        let highArgv = cStrings(["/bin/sh", "-c", "cat; printf ':'; cat /dev/fd/\(highTarget)"])
        defer { highArgv.forEach { free($0) } }
        let highPID = try ExtensionProcess.forkAndDrop(
            executable: "/bin/sh", argv: highArgv, envp: envp,
            stdinFD: highIn.read, stdoutFD: highOut.write, stderrFD: highErr.write,
            attachmentFD: highAtt.read, attachmentTarget: highTarget, dropTo: nil,
        )
        closeHigh(highOut.write); closeHigh(highErr.write); closeHigh(highAtt.read)
        var highStatus: Int32 = 0
        while waitpid(highPID, &highStatus, 0) < 0, errno == EINTR {}
        var highBuf = [UInt8](repeating: 0, count: 64)
        let highN = highBuf.withUnsafeMutableBytes { read(highOut.read, $0.baseAddress, $0.count) }
        #expect(highStatus == 0 && String(decoding: highBuf[..<max(0, highN)], as: UTF8.self) == "in:att12")

        // Direct source/target FD collision (attachmentTarget == stdinFD) with FD_CLOEXEC set.
        let colIn = try ToolAttachmentChannel.makePipe()
        let colOut = try ToolAttachmentChannel.makePipe()
        let colErr = try ToolAttachmentChannel.makePipe()
        let colAtt = try ToolAttachmentChannel.makePipe()
        var colFDs = [colIn.read, colIn.write, colOut.read, colOut.write, colErr.read, colErr.write, colAtt.read, colAtt.write]
        func closeCol(_ fd: Int32) {
            if let index = colFDs.firstIndex(of: fd) {
                colFDs.remove(at: index)
                close(fd)
            }
        }
        defer { colFDs.forEach { close($0) } }
        #expect(fcntl(colIn.read, F_GETFD) & FD_CLOEXEC != 0 && fcntl(colAtt.read, F_GETFD) & FD_CLOEXEC != 0)
        _ = "std".withCString { Darwin.write(colIn.write, $0, 3) }
        _ = "col".withCString { Darwin.write(colAtt.write, $0, 3) }
        closeCol(colIn.write); closeCol(colAtt.write)

        let colTarget = colIn.read
        let colArgv = cStrings(["/bin/sh", "-c", "cat; printf ':'; cat /dev/fd/\(colTarget)"])
        defer { colArgv.forEach { free($0) } }
        let colPID = try ExtensionProcess.forkAndDrop(
            executable: "/bin/sh", argv: colArgv, envp: envp,
            stdinFD: colIn.read, stdoutFD: colOut.write, stderrFD: colErr.write,
            attachmentFD: colAtt.read, attachmentTarget: colTarget, dropTo: nil,
        )
        closeCol(colOut.write); closeCol(colErr.write); closeCol(colAtt.read)
        var colStatus: Int32 = 0
        while waitpid(colPID, &colStatus, 0) < 0, errno == EINTR {}
        var colBuf = [UInt8](repeating: 0, count: 64)
        let colN = colBuf.withUnsafeMutableBytes { read(colOut.read, $0.baseAddress, $0.count) }
        #expect(colStatus == 0 && String(decoding: colBuf[..<max(0, colN)], as: UTF8.self) == "std:col")

        let missingArgv = cStrings(["/nonexistent/extension"])
        defer { missingArgv.forEach { free($0) } }
        #expect(throws: ExtensionProcess.Failure.self) {
            _ = try ExtensionProcess.forkAndDrop(
                executable: "/nonexistent/extension", argv: missingArgv, envp: envp,
                stdinFD: input.read, stdoutFD: output.read, stderrFD: errors.read,
                attachmentFD: sockets.0, dropTo: nil,
            )
        }

        if geteuid() != 0, getgid() != ToolProcessIdentity.mobile.gid {
            let trueArgv = cStrings(["/usr/bin/true"])
            defer { trueArgv.forEach { free($0) } }
            do {
                _ = try ExtensionProcess.forkAndDrop(
                    executable: "/usr/bin/true", argv: trueArgv, envp: envp,
                    stdinFD: input.read, stdoutFD: output.read, stderrFD: errors.read,
                    attachmentFD: sockets.0, dropTo: .mobile,
                )
                Issue.record("expected privilegesKept when drop fails")
            } catch ExtensionProcess.Failure.privilegesKept {
                // Expected.
            }
        }
    }
}
