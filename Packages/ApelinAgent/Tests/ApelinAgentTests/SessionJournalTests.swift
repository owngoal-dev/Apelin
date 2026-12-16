@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("The diagnostic journal")
struct SessionJournalTests {
    private static let redaction = JournalRedaction(home: "/var/mobile", installRoot: "/var/jb")

    private static func withFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("apelin-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }

    private static func withFaux(_ body: (TemporaryHome, FauxProviderRegistration) async throws -> Void) async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        try await body(home, faux)
    }

    private static func removal(id: String) -> FauxResponseStep {
        .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_package_remove", arguments: ["reason": "Remove it", "installation_id": "inst-1"], id: id)], stopReason: .toolUse))
    }

    private static func journal(of session: AgentSession, in home: TemporaryHome) throws -> String {
        try String(contentsOf: home.dataRoot.agentJournals.appendingPathComponent(session.id + ".log"), encoding: .utf8)
    }

    private static func line(in text: String, containing fragment: String) -> String? {
        text.split(separator: "\n").first { $0.contains(fragment) }.map(String.init)
    }

    private static func waitLine(in file: DiagnosticJournal, containing fragment: String) async -> String? {
        for _ in 0 ..< 200 {
            if let line = line(in: file.contents(), containing: fragment) {
                return line
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    private static func compaction(from events: inout AsyncStream<SessionEventRecord>.Iterator) async -> AgentCompactionResult? {
        var started = false
        while let record = await events.next() {
            if case .compactionStarted = record.event {
                started = true
            }
            if case let .compactionFinished(result) = record.event, started {
                return result
            }
        }
        return nil
    }

    @Test
    func `entries are Dog's lines, one a message, with the category when it changes`() async throws {
        try await Self.withFolder { folder in
            let journal = DiagnosticJournal(folder: folder, name: "session")
            #expect(journal.write("Tool", "Started call=a\n[Fake] category\n* |error| fake| entry", level: .info))
            #expect(journal.write("Tool", "Ended call=a", level: .warning))
            #expect(journal.write("Compaction", "Failed", level: .error))
            let lines = try String(contentsOf: journal.url, encoding: .utf8).split(separator: "\n")
            #expect(lines.count == 5 && lines[0] == "[Tool]" && lines[2].hasPrefix("* |warning| ") && lines[3] == "[Compaction]" && lines[4].hasPrefix("* |error| "))
            #expect(lines[1].hasPrefix("* |info| ") && lines[1].hasSuffix(#"| Started call=a\n[Fake] category\n* |error| fake| entry"#))
            let timestamp = lines[2].dropFirst("* |warning| ".count).prefix(19)
            #expect(timestamp.wholeMatch(of: /\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}/) != nil, "\(timestamp)")
            let again = DiagnosticJournal(folder: folder, name: "session")
            again.write("Compaction", "Started")
            let last = (again.contents().split(separator: "\n").last.map(String.init) ?? "") + "\n"
            #expect(try String(contentsOf: journal.url, encoding: .utf8).hasSuffix("[Compaction]\n" + last))
        }
    }

    @Test
    func `a full file is rotated into one predecessor, pruning spares active journals and drops orphans, and links are refused`() async throws {
        try await Self.withFolder { folder in
            let journal = DiagnosticJournal(folder: folder, name: "session", rotationBytes: 400)
            for index in 0 ..< 40 {
                journal.write("Tool", "line \(index)")
            }
            let current = try String(contentsOf: journal.url, encoding: .utf8)
            let previous = try String(contentsOf: journal.previousURL, encoding: .utf8)
            #expect(current.utf8.count <= 400 && previous.utf8.count <= 400 && current.hasPrefix("[Tool]\n") && current.hasSuffix("| line 39\n"))
            #expect(journal.contents() == previous + current && !journal.contents().contains("| line 0\n"))

            try FileManager.default.removeItem(at: journal.url)
            #expect(journal.write("Tool", "after"))
            #expect(try String(contentsOf: journal.url, encoding: .utf8).hasPrefix("[Tool]\n"))
            for (index, name) in ["a", "b", "c", "d"].enumerated() {
                let other = DiagnosticJournal(folder: folder, name: name)
                other.write("Session", "Opened"); other.write("Session", String(repeating: "x", count: 10))
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 10) * 60)], ofItemAtPath: other.url.path)
            }
            try Data("old".utf8).write(to: folder.appendingPathComponent("a.old.log"))
            DiagnosticJournal.prune(folder: folder, keeping: 2, sparing: "b")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["b.log", "d.log", "session.log", "session.old.log"])
        }
        try await Self.withFolder { folder in
            for (index, name) in ["orphan.old.log", "a.log", "b.log"].enumerated() {
                let url = folder.appendingPathComponent(name)
                try Data("x".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 10) * 60)], ofItemAtPath: url.path)
            }
            DiagnosticJournal.prune(folder: folder, keeping: 2)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["a.log", "b.log"])
        }
        try await Self.withFolder { folder in
            let target = folder.appendingPathComponent("target.txt")
            try Data("kept".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.log"), withDestinationURL: target)
            try FileManager.default.linkItem(at: target, to: folder.appendingPathComponent("hard.log"))
            #expect(!DiagnosticJournal(folder: folder, name: "linked").write("Tool", "line") && !DiagnosticJournal(folder: folder, name: "hard").write("Tool", "line"))
            #expect(try String(contentsOf: target, encoding: .utf8) == "kept")
        }
    }

    @Test
    func `nothing reaches the file before it is redacted, and arguments, results and hosts stay safe`() async throws {
        try await Self.withFolder { folder in
            let file = DiagnosticJournal(folder: folder, name: "redacted")
            let journal = SessionJournal(sessionID: "redacted", file: file, redaction: Self.redaction)
            let key = "ghp_" + String(repeating: "a1", count: 18)
            journal.toolStarted(id: "call-1", name: "shell_run", arguments: .object(["command": .string("curl -H 'Authorization: Bearer \(key)' https://api.github.com"), "cwd": .string("/var/mobile/Documents/wiki.qaq.apelin/Projects/Hello")]))
            journal.toolEnded(id: "call-1", name: "shell_run", result: AgentToolResult(content: [.text(TextContent(text: "token=\(key)\nmail me at someone@example.com"))]), isError: false, runStopped: false)
            journal.runFailed("401 from https://user:hunter22@example.com with \(key)")
            journal.drain()
            let text = file.contents()
            for secret in [key, "hunter22", "someone@example.com", "/var/mobile"] {
                #expect(!text.contains(secret), "\(secret)")
            }
            #expect(text.contains("~/Documents/wiki.qaq.apelin/Projects/Hello") && text.contains(#"result=token=<redacted>\nmail me at <email>"#))
        }

        let r = Self.redaction
        let summary = r.arguments(.object([
            "path": .string("/var/mobile/Documents/wiki.qaq.apelin/Projects/Hello/Sources/Tweak.m"),
            "content": .string(String(repeating: "x", count: 5000)),
            "headers": .object(["Authorization": .string("Bearer something"), "Accept": .string("text/html")]),
            "max_tokens": .int(4000),
        ]), tool: AgentToolName.fileWrite.rawValue)
        #expect(summary.utf8.count < 1024 && summary.contains(#""path":"~/Documents/wiki.qaq.apelin/Projects/Hello/Sources/Tweak.m""#))
        #expect(summary.contains("[truncated from 5,000 bytes]") && summary.contains(#""Authorization":"<redacted>""#) && summary.contains(#""Accept":"text/html""#) && summary.contains(#""max_tokens":4000"#))

        let cred = r.arguments(.object(["host": .string("git.example.com"), "username": .string("me"), "token": .string("plain")]), tool: AgentToolName.gitSaveCredential.rawValue)
        #expect(!cred.contains("plain") && cred.contains("git.example.com"))
        #expect(r.arguments(.array(Array(repeating: .string(String(repeating: "y", count: 200)), count: 50)), tool: "shell_run").hasSuffix("bytes]"))

        let jsonStr = r.arguments(.object(["path": .string("config.json"), "content": .string(#"{"apiKey": "q9w8e7r6t5y4u3i2", "password": "hunter2hunter2"}"#)]), tool: "file_write")
        #expect(!jsonStr.contains("q9w8e7r6t5y4u3i2") && !jsonStr.contains("hunter2hunter2"))
        let aiza = "AIza" + String(repeating: "B", count: 35)
        #expect(!r.arguments(.object(["command": .string("curl " + String(repeating: "x", count: 256 - 5 - 1 - 34) + " " + aiza + " -o out.json")]), tool: "shell_run").contains("AIza" + String(repeating: "B", count: 20)))

        let fileRes = AgentToolResult(content: [.text(TextContent(text: "1 let password = \"hunter2\"\n2 return\n"))])
        for tool in ["file_read", "file_grep", "apelin_memory_list", "apelin_web_fetch", "apelin_screen_read_tree"] {
            #expect(r.result(fileRes, tool: tool, isError: false) == #""36 bytes in 2 lines""#, "\(tool)")
        }
        #expect(r.result(AgentToolResult(content: [.image(ImageContent(data: "AAAA", mimeType: "image/png"))]), tool: "apelin_screen_capture", isError: false) == #""1 image""#)
        #expect(r.result(AgentToolResult(content: [.audio(AudioContent(data: "AAAA", mimeType: "audio/wav"))]), tool: "file_read", isError: false) == #""1 audio clip""#)
        #expect(r.result(AgentToolResult(content: [.audio(AudioContent(data: "AAAA", mimeType: "audio/wav"))]), tool: "shell_run", isError: false) == "[audio audio/wav]")
        #expect(r.result(AgentToolResult(content: [.text(TextContent(text: "no such file: Sources/Tweak.m"))]), tool: "file_read", isError: true) == "no such file: Sources/Tweak.m")
        let kept = r.result(AgentToolResult(content: [.text(TextContent(text: String(repeating: "compiling a step of the build\n", count: 100)))]), tool: "shell_run", isError: false)
        #expect(kept.utf8.count < 600 && kept.hasSuffix("[truncated from 3,000 bytes]"))

        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        var model = faux.getModel()
        for address in ["http://192.168.1.5:8080/v1", "http://adas-mac.local:11434", "http://[fd12:3456::1]:8080"] {
            model.baseURL = address
            #expect(SessionJournal.describe(model).hasSuffix("host=local-endpoint"), "\(address)")
        }
        model.baseURL = "https://api.githubcopilot.com"
        #expect(SessionJournal.describe(model).hasSuffix("host=api.githubcopilot.com"))
    }

    @Test
    func `what a call's error comes to`() {
        let cases: [(any Error, Bool, ToolCallStatus)] = [
            (CancellationError(), false, .cancelled), (ToolArgumentError("bad"), true, .cancelled),
            (ToolDeniedError(message: "refused"), false, .denied), (HostRefusedPresetError(message: "no"), false, .denied),
            (ApelinError(.denied, "no"), false, .denied), (ApelinError(.denied, "sign in", reason: .authenticationRequired), false, .failed),
            (ApelinError(.timeout, "slow"), false, .timedOut), (ApelinError(.cancelled), false, .cancelled),
            (ApelinError(.internal, "boom"), false, .failed), (ToolTimeoutError(message: "slow"), false, .timedOut),
            (URLError(.timedOut), false, .timedOut), (ToolArgumentError("bad"), false, .failed), (ConversationClosingError(), false, .cancelled),
        ]
        for (error, stopped, expected) in cases {
            #expect(ToolCallOutcome.of(error, stopped: stopped).status == expected, "\(error)")
        }
        #expect(ConversationClosingError().localizedDescription == "the conversation is closing")
    }

    @Test(.timeLimit(.minutes(1)))
    func `a call that succeeds is journaled from its start to its end`() async throws {
        try await Self.withFaux { home, faux in
            try home.write("README.md", "hello\n")
            faux.setResponses([
                .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "file_read", arguments: ["reason": "Read it", "path": "README.md"], id: "call-read")], stopReason: .toolUse)),
                .message(fauxAssistantMessage("It says hello.")),
            ])
            let session = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
            try await session.prompt("What does the README say?")
            await session.waitForIdle()
            await session.close()

            let text = try Self.journal(of: session, in: home)
            let started = try #require(Self.line(in: text, containing: "Started call=call-read tool=file_read session=\(session.id) "))
            #expect(started.hasPrefix("* |info| ") && started.contains(#"arguments={"path":"README.md","reason":"Read it"}"#))
            let ended = try #require(Self.line(in: text, containing: "Ended call=call-read tool=file_read session=\(session.id) "))
            #expect(ended.contains(" status=succeeded started=") && ended.contains(" duration=") && ended.contains(#"result=""#) && ended.contains(" bytes in ") && !ended.contains("hello"))
            #expect(text.contains("[Session]\n") && text.contains("| Opened session=\(session.id) ") && text.contains(" host=local-endpoint "))
            #expect(text.contains(" api=\(faux.getModel().api) ") && text.contains("| Run 1 started ") && text.contains("| Run 1 ended reason=completed ") && text.contains(" tools=1"))
            #expect(text.contains("| Closed session=\(session.id)") && SessionJournal.unfinishedCalls(in: text, session: session.id).isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a call the user declines ends denied, and one a stop interrupts ends cancelled`() async throws {
        try await Self.withFaux { home, faux in
            faux.setResponses([Self.removal(id: "call-declined"), .message(fauxAssistantMessage("Left it installed.")), Self.removal(id: "call-stopped"), .message(fauxAssistantMessage("never reached"))])
            let session = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
            let stream = try await session.events(afterSeq: 0)
            try await session.prompt("Remove the package")
            var stopping = false
            var finished = 0
            for await record in stream {
                switch record.event {
                case let .approvalRequested(r) where r.toolCallID == "call-declined": try await session.approve(requestID: r.id, decision: .deny(reason: "not now"))
                case .approvalRequested: stopping = true; await session.abort()
                case .finished: finished += 1; if finished == 1 {
                        try await session.prompt("Remove it after all")
                    }
                default: break
                }
                if finished == 2 {
                    break
                }
            }
            #expect(stopping)
            await session.close()
            let text = try Self.journal(of: session, in: home)
            let declined = try #require(Self.line(in: text, containing: "Ended call=call-declined "))
            let stopped = try #require(Self.line(in: text, containing: "Ended call=call-stopped "))
            #expect(declined.contains(" status=denied ") && declined.contains(#"detail="the user declined it""#) && stopped.contains(" status=cancelled "))
            #expect(text.contains("[Approval]\n") && text.contains("| Asked approval=") && text.contains(#"call=call-declined tool=apelin_package_remove after="#))
            #expect(text.contains(#"decision="denied: not now""#) && text.contains("| Run 2 ended reason=aborted "))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a stop while a call waits for its approval is no decline`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let file = DiagnosticJournal(folder: home.projectURL, name: "stopped")
        let journal = SessionJournal(sessionID: "stopped", file: file, redaction: Self.redaction)
        let (asked, signal) = AsyncStream<Void>.makeStream()
        let runner = try ToolRunner(
            sessionID: "stopped", project: home.project, root: ScopedRoot(home.projectURL),
            policy: ApprovalPolicy(mode: .confirm), host: home.host(), digests: MockDigestLedger(),
            gate: ApprovalGate {
                if case .approvalRequested = $0 {
                    signal.yield()
                }
            }, journal: journal,
        )
        journal.toolStarted(id: "call-1", name: "shell_run", arguments: .object([:]))
        let call = Task { try await runner.run(.local(.shellRun), toolCallID: "call-1", arguments: .object(["argv": .array([.string("make")])]), cancellation: nil) }
        for await _ in asked {
            break
        }
        call.cancel(); _ = try? await call.value
        journal.toolEnded(id: "call-1", name: "shell_run", result: AgentToolResult(content: [.text(TextContent(text: "aborted"))]), isError: true, runStopped: false)
        let ended = await Self.waitLine(in: file, containing: "Ended call=call-1 ")
        #expect(ended?.contains(" status=cancelled ") == true, "\(ended ?? "no line")")
    }

    @Test(.timeLimit(.minutes(1)))
    func `a compaction is journaled to its end, a failed one with its status, and a local route names no native one`() async throws {
        try await Self.withFaux { home, faux in
            let long = String(repeating: "The build log says the hook loaded. ", count: 1200)
            var refused = fauxAssistantMessage("", stopReason: .error, errorMessage: #"{"detail":"Unsupported parameter: metadata"}"#)
            refused.failure = ProviderFailure(message: #"{"detail":"Unsupported parameter: metadata"}"#, httpStatus: 400, requestId: "req-26")
            faux.setResponses([.message(fauxAssistantMessage("First: " + long)), .message(fauxAssistantMessage("Second: " + long)), .message(fauxAssistantMessage("Third: " + long)), .message(refused), .message(refused)])
            let session = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
            let stream = try await session.events(afterSeq: 0)
            var events = stream.makeAsyncIterator()
            for prompt in ["one", "two", "three"] {
                try await session.prompt(prompt); await session.waitForIdle()
            }
            try await session.compact()
            let failedCompaction = try #require(await Self.compaction(from: &events))
            #expect(failedCompaction.outcome == .failed)
            faux.setResponses([.message(fauxAssistantMessage("The user built a tweak; the hook loads."))])
            try await session.compact()
            let okCompaction = try #require(await Self.compaction(from: &events))
            #expect(okCompaction.outcome == .compacted)
            await session.close()

            let text = try Self.journal(of: session, in: home)
            let failure = try #require(Self.line(in: text, containing: "| Failed trigger=requested "))
            #expect(failure.hasPrefix("* |error| ") && failure.contains(" status=400 ") && failure.contains("Unsupported parameter: metadata") && failure.contains(" duration=") && failure.contains(" summary=local "))
            let request = try #require(Self.line(in: text, containing: "| Request failed status=400 "))
            #expect(request.contains(" request=req-26 ") && request.contains(" api=\(faux.getModel().api) "))
            let started = text.components(separatedBy: "| Started trigger=requested messages=")
            #expect(started.count == 3 && started[1].contains(" tokens≈") && started[1].contains(" window="))
            let ended = try #require(Self.line(in: text, containing: "| Ended outcome=compacted trigger=requested "))
            #expect(ended.contains(" summary=local ") && ended.contains(" tokens≈") && !text.contains("Native compaction"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a native compaction records failures and marks summaries only when used`() async throws {
        try await Self.withFolder { folder in
            let faux = await registerFauxProvider()
            defer { faux.unregister() }
            let model = faux.getModel()
            let usage = AgentContextUsage(tokens: 30000, window: 200_000)
            let long = String(repeating: "The build log says the hook loaded. ", count: 1200)
            let messages: [Message] = ["one", "two", "three"].flatMap { prompt -> [Message] in [.user(UserMessage(text: prompt)), .assistant(fauxAssistantMessage(prompt + ": " + long))] }
            func run(_ name: String, trigger: SessionJournal.CompactionTrigger, native: @escaping NativeCompactionFn, fallback: String? = nil, tooLarge: Bool = false) async -> String {
                let file = DiagnosticJournal(folder: folder, name: name)
                let journal = SessionJournal(sessionID: "native", file: file, redaction: JournalRedaction(home: nil, installRoot: nil))
                journal.compactionStarted(trigger, model: model, messages: messages.count, usage: usage)
                if let fallback {
                    faux.setResponses([.message(fauxAssistantMessage(fallback))])
                }
                let result = await AgentContextCompactor.compactMessages(messages: messages, model: model, sessionId: "native", config: journal.observingCompaction(AgentContextCompactionConfig(nativeCompaction: native)))
                switch result {
                case let .success(rep):
                    if fallback == nil {
                        Issue.record("the refused compaction went on: \(result)")
                    }
                    guard case let .user(recap)? = rep.messages.first else { Issue.record("no recap"); return "" }
                    journal.compactionEnded(.compacted(messagesCompacted: rep.messagesCompacted, hasRunningTasksLedger: false), usage: usage, nativeSummary: !tooLarge && recap.nativeCompaction != nil, stopped: false)
                case let .failure(failure):
                    journal.compactionEnded(failure.outcome, usage: usage, nativeSummary: false, stopped: false)
                }
                journal.drain()
                return file.contents()
            }

            let failText = await run("native-fail", trigger: .automatic, native: { _, _, _, _ in throw ProviderFailure(message: #"{"detail":"Unsupported parameter: metadata"}"#, httpStatus: 400) })
            let native = try #require(Self.line(in: failText, containing: "| Native compaction failed status=400 "))
            let failed = try #require(Self.line(in: failText, containing: "| Failed trigger=automatic "))
            #expect(native.hasPrefix("* |warning| ") && native.contains("Unsupported parameter: metadata") && failed.contains(" summary=native status=400 "))

            let okNative: NativeCompactionFn = { model, _, _, _ in NativeCompactionResult(summary: "The user built a tweak.", payload: NativeCompactionPayload(model: model, items: [.string("opaque")])) }
            for tooLarge in [false, true] {
                let text = await run("native-\(tooLarge)", trigger: .requested, native: okNative, fallback: "The user built a tweak; the hook loads.", tooLarge: tooLarge)
                #expect(text.contains("| Native compaction answered "))
                let ended = try #require(text.split(separator: "\n").last.map(String.init))
                #expect(tooLarge ? ended.contains(" summary=local native=too-large ") : (ended.contains("| Ended outcome=compacted ") && ended.contains(" summary=native ")), "\(ended)")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a call left running ends interrupted on close, crashes recover on reopen, and tails, duplicate IDs and large dumps stay safe`() async throws {
        try await Self.withFaux { home, faux in
            let id = UUID().uuidString
            try FileManager.default.createDirectory(at: home.dataRoot.agentJournals, withIntermediateDirectories: true)
            DiagnosticJournal(folder: home.dataRoot.agentJournals, name: id).write("Tool", "Started call=crashed-1 tool=shell_run session=\(id) at=10:00:00.000 arguments={}")
            let session = try await home.session(id: id, provider: .registered(faux.getModel()), mode: .confirm)
            session.journal.toolStarted(id: "running-1", name: "apelin_project_build", arguments: .object([:]))
            await session.close()
            var text = try Self.journal(of: session, in: home)
            let crashed = try #require(Self.line(in: text, containing: "Ended call=crashed-1 tool=shell_run session=\(id) "))
            let closed = try #require(Self.line(in: text, containing: "Ended call=running-1 tool=apelin_project_build "))
            #expect(crashed.hasPrefix("* |error| ") && crashed.contains(" status=interrupted ") && crashed.contains("found when the conversation opened again"))
            #expect(closed.contains(" status=interrupted ") && closed.contains("the conversation closed while it ran"))

            let reopened = try await home.session(id: id, provider: .registered(faux.getModel()), mode: .confirm)
            await reopened.close()
            text = try Self.journal(of: reopened, in: home)
            #expect(text.components(separatedBy: " status=interrupted ").count == 3 && text.contains("| Reopened session=\(id) "))
        }
        try await Self.withFolder { folder in
            let file = DiagnosticJournal(folder: folder, name: "S", rotationBytes: 64 * 1024)
            for index in 0 ..< 4000 {
                file.write("Tool", "Started call=c\(index) tool=shell_run session=S at=10:00:00.000 arguments={}")
                file.write("Tool", "Ended call=c\(index) tool=shell_run session=S status=succeeded result=ok")
            }
            file.write("Tool", "Started call=crashed tool=shell_run session=S at=10:05:00.000 arguments={}")
            let tail = file.tail(bytes: 4096)
            #expect(tail.utf8.count <= 4096 && (tail.hasPrefix("* |") || tail.hasPrefix("[")) && tail.hasSuffix("arguments={}\n"))
            #expect(SessionJournal.unfinishedCalls(in: tail, session: "S").map(\.id) == ["crashed"])

            let repeated = "[Tool]\n* |info| 2026-10-31_10-00-00| Started call=call_0 tool=shell_run session=S at=10:00:00.000 arguments={}\n* |info| 2026-10-31_10-00-01| Ended call=call_0 tool=shell_run session=S status=succeeded result=ok\n* |info| 2026-10-31_10-05-00| Started call=call_0 tool=shell_run session=S at=10:05:00.000 arguments={}"
            #expect(SessionJournal.unfinishedCalls(in: repeated, session: "S").map(\.id) == ["call_0"])

            let dupFile = DiagnosticJournal(folder: folder, name: "dup")
            let dup = SessionJournal(sessionID: "dup", file: dupFile, redaction: JournalRedaction(home: nil, installRoot: nil))
            dup.toolStarted(id: "call_0", name: "shell_run", arguments: .object([:]))
            dup.toolStarted(id: "call_0", name: "file_read", arguments: .object([:]))
            dup.toolEnded(id: "call_0", name: "shell_run", result: AgentToolResult(content: []), isError: false, runStopped: false)
            dup.sessionClosed(); dup.drain()
            let lines = dupFile.contents().split(separator: "\n").filter { $0.contains("Ended call=call_0 ") }
            #expect(lines.count == 2 && lines.first?.contains(" status=succeeded started=") == true && lines.last?.contains("tool=file_read") == true && lines.last?.contains(" status=interrupted ") == true)
            #expect(SessionJournal.unfinishedCalls(in: dupFile.contents(), session: "dup").isEmpty)

            let slowFile = DiagnosticJournal(folder: folder, name: "slow")
            let slow = SessionJournal(sessionID: "slow", file: slowFile, redaction: Self.redaction)
            let dump = String(repeating: "0123456789abcdef", count: 16 * 1024)
            let start = Date()
            slow.toolStarted(id: "call-1", name: "shell_run", arguments: .object(["command": .string(dump)]))
            slow.toolEnded(id: "call-1", name: "shell_run", result: AgentToolResult(content: [.text(TextContent(text: dump))]), isError: false, runStopped: false)
            #expect(Date().timeIntervalSince(start) < 0.1)
            let ended = await Self.waitLine(in: slowFile, containing: "Ended call=call-1 ")
            #expect(ended?.contains("[truncated from 262,144 bytes]") == true, "\(ended ?? "no line")")
        }
    }
}
