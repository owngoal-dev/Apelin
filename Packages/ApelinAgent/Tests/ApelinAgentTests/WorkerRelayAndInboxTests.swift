@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("Worker event relay, notices, approvals, and sign-in errors")
struct WorkerRelayTests {
    final class Emitted: @unchecked Sendable {
        private let box = LockedBox<[(String, ApelinCore.JSONValue?)]>([])
        func append(_ kind: String, _ payload: ApelinCore.JSONValue?) {
            box.withValue { $0.append((kind, payload)) }
        }

        var kinds: [String] {
            box.withValue { $0.map(\.0) }
        }

        var tokens: [Double] {
            box.withValue { $0.filter { $0.0 == "received" }.compactMap { $0.1?["tokens"]?.doubleValue } }
        }

        func payloads(of kind: String) -> [ApelinCore.JSONValue?] {
            box.withValue { $0.filter { $0.0 == kind }.map(\.1) }
        }
    }

    @Test
    func `relay forwards discard/reconnect, network/error reasons, notices, and coalesces received counts`() async {
        let e1 = Emitted(), r1 = EventRelay { e1.append($0, $1) }
        for event in [AgentSessionEvent.messageStarted, .textDelta("Partial"), .messageDiscarded, .reconnecting, .messageStarted] {
            await r1.relay(event)
        }
        #expect(e1.kinds == ["messageStarted", "text", "messageDiscarded", "reconnecting", "messageStarted"] && e1.payloads(of: "messageDiscarded") == [nil] && e1.payloads(of: "reconnecting") == [nil])

        let e2 = Emitted(), r2 = EventRelay { e2.append($0, $1) }
        await r2.relay(.waitingForNetwork)
        await r2.relay(.error(message: "The Internet connection appears to be offline.", reason: .offline))
        await r2.relay(.error(message: "A skill has a problem."))
        #expect(e2.kinds == ["waitingForNetwork", "error", "error"] && e2.payloads(of: "waitingForNetwork") == [nil])
        #expect(e2.payloads(of: "error") == [.object(["message": .string("The Internet connection appears to be offline."), "reason": .string("offline")]), .object(["message": .string("A skill has a problem.")])])

        let e3 = Emitted(), r3 = EventRelay { e3.append($0, $1) }
        for event in [AgentSessionEvent.messageStarted, .textDelta("Reading"), .received(tokens: 2), .textDelta(" it."), .received(tokens: 3), .toolCallPreparing] {
            await r3.relay(event)
        }
        #expect(e3.kinds.suffix(2) == ["received", "toolCallPreparing"] && e3.tokens.last == 3 && e3.tokens.count <= 2)
        let sent = e3.tokens.count
        await r3.relay(.messageFinished(text: "Reading it.")); #expect(e3.tokens.count == sent)
        await r3.relay(.received(tokens: 40)); await r3.relay(.finished(reason: .completed))
        #expect(e3.kinds.suffix(2) == ["received", "finished"] && e3.tokens.last == 40 && e3.tokens.count == sent + 1)

        var waiting = 0
        let titled = EventRelay.events(for: .notice(title: "Build failed", body: "A header is missing."), waiting: &waiting)
        #expect(titled.count == 1 && titled[0].0 == AgentNoticeRules.eventKind && titled[0].0 == "notice" && titled[0].1 == .object(["title": .string("Build failed"), "body": .string("A header is missing.")]))
        #expect(EventRelay.events(for: .notice(title: nil, body: "Unlock the phone."), waiting: &waiting)[0].1 == .object(["body": .string("Unlock the phone.")]) && waiting == 0)
    }

    @Test
    func `relay masks credentials, tracks approval state, and emits shell, root, and packageRemoval wire payloads`() throws {
        var waiting = 0
        for name in ["apelin_git_save_credential", "git_save_credential"] {
            let call = ToolCallRecord(id: "c", name: name, arguments: #"{"host":"github.com","token":"ghp_secret","username":"octocat"}"#)
            let args = EventRelay.events(for: .toolCallStarted(call), waiting: &waiting).first?.1?["arguments"]?.stringValue ?? ""
            #expect(!args.contains("ghp_secret") && args.contains("octocat"), "\(name)")
        }

        func req(_ detail: ApprovalDetail, id: String = "a", tool: String = "shell_run", cwd: String = "Sources", reason: String = "asks", scope: Bool = true) -> ApprovalRequest {
            ApprovalRequest(id: id, toolCallID: "c", tool: tool, arguments: "{}", workingDirectory: cwd, projectID: "p", fingerprint: "f", reason: reason, detail: detail, allowsSessionScope: scope)
        }
        let asked = EventRelay.events(for: .approvalRequested(req(.command(.argv(["make"])), id: "approval-1", cwd: ".")), waiting: &waiting)
        #expect(asked.map(\.0) == ["approvalRequested", "state"] && asked[0].1?["approvalID"]?.stringValue == "approval-1" && asked[0].1?["tool"]?.stringValue == "shell_run" && asked[1].1?["state"]?.stringValue == "waitingForApproval")
        let resolved = EventRelay.events(for: .approvalResolved(requestID: "approval-1", decision: .approve(.once)), waiting: &waiting)
        #expect(resolved.map(\.0) == ["approvalResolved", "state"] && resolved[1].1?["state"]?.stringValue == "running")

        let argv = EventRelay.approvalPayload(req(.command(.argv(["make", "-j2"]))))
        #expect(argv["workingDirectory"]?.stringValue == "Sources" && argv["detail"]?["command"] == .object(["argv": .object(["_0": .array([.string("make"), .string("-j2")])])]))
        #expect(EventRelay.approvalPayload(req(.command(.shell("make | tail")), cwd: "."))["detail"]?["command"] == .object(["shell": .object(["_0": .string("make | tail")])]))
        #expect(EventRelay.approvalPayload(req(.command(.script(interpreter: "python3", source: "print(1)")), cwd: "."))["detail"]?["command"] == .object(["script": .object(["interpreter": .string("python3"), "source": .string("print(1)")])]))
        #expect(HostClient.spec(.shell("make | tail")) == RunCodeSpec.script(interpreter: "sh", source: "make | tail"))

        let rootPayload = EventRelay.approvalPayload(req(.rootCommand(.argv(["irisin-cli", "install", "--yes", "mobilesubstrate"])), reason: "root", scope: false))
        #expect(rootPayload["detail"]?[RunCodeApproval.rootCommandDetail] == .object(["argv": .object(["_0": .array([.string("irisin-cli"), .string("install"), .string("--yes"), .string("mobilesubstrate")])])]))
        #expect(rootPayload["detail"]?["command"] == nil && rootPayload["allowsSessionScope"] == .bool(false))

        let verdict = try ApprovalPolicy(mode: .confirm).evaluate(InvocationFacts(tool: .local(.packageRemove), detail: .packageRemoval(installationID: "inst-1")), root: ScopedRoot(URL(fileURLWithPath: NSTemporaryDirectory())))
        guard case let .ask(reason, detail) = verdict else { Issue.record("package removal must ask under Confirm, got \(verdict)"); return }
        let pkgPayload = EventRelay.approvalPayload(req(detail, tool: "apelin_package_remove", cwd: ".", reason: reason, scope: false))
        #expect(pkgPayload["tool"]?.stringValue == "apelin_package_remove" && pkgPayload["detail"] == .object(["packageRemoval": .object(["installationID": .string("inst-1")])]))
    }

    @Test
    func `worker maps providers, classifies sign-in errors, and scopes fallback digest to build description`() throws {
        for (req, expected): (AgentOpenRequest, ProviderConfiguration) in [
            (.init(projectName: "Hello"), .githubCopilot(model: "claude-sonnet-5.5")),
            (.init(provider: .anthropic, model: "m"), .anthropic(model: "m", oauth: false)),
            (.init(provider: .openAICompatibleEndpoint(2), model: "m"), .stored(storeID: "openai-compatible.2", model: "m")),
            (.init(provider: .kimiCoding), .stored(storeID: "kimi-coding", model: nil)),
            (.init(provider: .kimiCodingGlobal), .stored(storeID: "kimi-coding-ai", model: nil)),
            (.init(provider: .openAICodex, model: "gpt-5"), .stored(storeID: "openai-codex", model: "gpt-5")),
            (.init(provider: .google, model: ""), .stored(storeID: "google-api-key", model: nil)),
        ] {
            #expect(try AgentWorker.provider(req) == expected)
        }
        for bad in [AgentOpenRequest(provider: .openAICompatible), AgentOpenRequest(provider: .openAICompatibleEndpoint(2))] {
            #expect(throws: (any Error).self) { try AgentWorker.provider(bad) }
        }

        let missing = AgentWorker.signInError(.missingCredentials("github-copilot"), inboxRejected: ["a.json: not JSON"])
        let offline = AgentWorker.signInError(.unresolved(message: "offline", reason: .offline)), refused = AgentWorker.signInError(.unresolved(message: "invalid_grant", reason: nil))
        #expect(missing.code == .denied && missing.reason == nil && missing.message.contains("github-copilot") && missing.message.contains("a.json: not JSON"))
        #expect(offline.code == .unavailable && offline.reason == .offline && offline.message == "offline")
        #expect(refused.code == .internal && refused.reason == nil && refused.message == "invalid_grant")

        let project = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("apelin-digest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: project) }
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let manifest = project.appendingPathComponent("apelin-project.json")
        try #"{"products": [1], "build": {"steps": []}, "package": {"id": "a"}}"#.write(to: manifest, atomically: true, encoding: .utf8)
        let first = try HostDigestLedger.digest(of: .build, projectURL: project)
        try #"{"package": {"id": "b"}, "build": {"steps": []}, "products": [1]}"#.write(to: manifest, atomically: true, encoding: .utf8)
        let secondBuild = try HostDigestLedger.digest(of: .build, projectURL: project), packaging = try HostDigestLedger.digest(of: .packaging, projectURL: project)
        #expect(secondBuild == first && packaging != first)
    }
}

@Suite("Credential inbox: read once, O_NOFOLLOW, size cap, and secret non-leakage")
struct CredentialInboxTests {
    private let root: URL, directory: URL, inbox: CredentialInbox

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("apelin-inbox-\(UUID().uuidString)", isDirectory: true)
        directory = root.appendingPathComponent("credentials", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        inbox = CredentialInbox(directory: directory)
    }

    private func write(_ name: String, _ text: String) throws {
        try text.write(to: directory.appendingPathComponent(name), atomically: false, encoding: .utf8)
    }

    private var remaining: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    @Test
    func `imports single-provider files and auth.json maps, removing consumed files`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("github-copilot.json", #"{"access": "tid=secret", "refresh": "gho_secret", "expires": 1}"#)
        let store1 = DeliveredCredentialSource(), single = await inbox.importAll(into: store1), copilot = await store1.credentials(for: "github-copilot")
        #expect(single.stored == ["github-copilot"] && single.rejected.isEmpty && single.available == ["github-copilot"] && copilot?.refresh == "gho_secret" && remaining.isEmpty)

        try write("auth.json", #"{"github-copilot": {"access": "a", "refresh": "r", "expires": 1}, "anthropic-api-key": {"access": "k", "refresh": "", "expires": 9007199254740991, "extras": {}}}"#)
        let multi = await inbox.importAll(into: DeliveredCredentialSource())
        #expect(multi.stored == ["anthropic-api-key", "github-copilot"] && remaining.isEmpty)
    }

    @Test
    func `rejects and unlinks bad JSON, symlinks without following, and oversized files without leaking secrets`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("github-copilot.json", #"{"token": "gho_leaked"}"#)
        try write("auth.json", #"{"someone-else": {"access": "a", "refresh": "r", "expires": 1}}"#)
        let store = DeliveredCredentialSource(), bad = await inbox.importAll(into: store), ids = await store.providerIds()
        #expect(bad.stored.isEmpty && bad.rejected.count == 2 && !bad.rejected.joined().contains("gho_leaked") && bad.rejected.contains { $0.contains("someone-else") } && remaining.isEmpty && ids.isEmpty)

        let target = root.appendingPathComponent("elsewhere.json")
        try #"{"access": "a", "refresh": "r", "expires": 1}"#.write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("github-copilot.json"), withDestinationURL: target)
        let link = await inbox.importAll(into: store)
        #expect(link.stored.isEmpty && link.rejected.first?.contains("not a regular file") == true && remaining.isEmpty && FileManager.default.fileExists(atPath: target.path))

        try write("github-copilot.json", String(repeating: " ", count: CredentialInbox.maximumFileBytes + 1))
        let huge = await inbox.importAll(into: store), absent = await CredentialInbox(directory: directory.appendingPathComponent("absent")).importAll(into: store)
        #expect(huge.rejected.first?.contains("64 KiB") == true && remaining.isEmpty && absent == .init())
        #expect(CredentialInbox(home: "/var/mobile").directory.path == "/var/mobile/Documents/wiki.qaq.apelin/console/inbox/credentials")
    }
}
