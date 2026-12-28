@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

final class SignInRecorder: @unchecked Sendable {
    struct Event: Equatable { var kind: String; var payload: ApelinCore.JSONValue? }
    private let box = LockedBox<(events: [Event], ended: (TaskState, String?)?)>(([], nil))
    var reporter: SignInReporter {
        SignInReporter(
            emit: { [self] _, k, p in box.withValue { $0.events.append(Event(kind: k, payload: p)) } },
            finish: { [self] _, s, m in box.withValue { $0.ended = (s, m) } },
        )
    }

    var events: [Event] {
        box.withValue(\.events)
    }

    var state: TaskState? {
        box.withValue { $0.ended?.0 }
    }

    var message: String? {
        box.withValue { $0.ended?.1 }
    }

    var transcript: String {
        box.withValue { s in (s.events.map { e in "\(e.kind) \((e.payload.flatMap { try? JSONCoding.encode($0) }.flatMap { String(data: $0, encoding: .utf8) }) ?? "")" } + [s.ended?.1 ?? ""]).joined(separator: "\n") }
    }

    func waitFor(_ cond: @escaping (SignInRecorder) -> Bool) async throws {
        for _ in 0 ..< 500 {
            if cond(self) {
                return
            }; try await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("timed out waiting; events \(events.map(\.kind)), state \(String(describing: state))")
    }

    func waitDone() async throws {
        try await waitFor { $0.state != nil }
    }
}

final class SilentListener: OAuthLoopbackListener, @unchecked Sendable {
    let redirectURI: String
    private let box = LockedBox<(waiter: CheckedContinuation<[String: String], Error>?, stopped: Bool)>((nil, false))
    init(host: String, port: UInt16, path: String) {
        redirectURI = "http://\(host):\(port)\(path)"
    }

    func listen() async throws {}
    func stop() {
        box.withValue { $0.stopped = true }
    }

    func waitForCallback() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                if box.withValue({
                    s in if Task.isCancelled {
                        return true
                    }; s.waiter = c; return false })
                {
                    c.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            box.withValue { s -> CheckedContinuation<[String: String], Error>? in defer { s.waiter = nil }; return s.waiter }?.resume(throwing: CancellationError())
        }
    }
}

actor RemovalRefusedOnce: CredentialSource {
    private var entries: [String: OAuthCredentials]
    private(set) var removals = 0
    init(_ entries: [String: OAuthCredentials]) {
        self.entries = entries
    }

    func providerIds() -> [String] {
        entries.keys.sorted()
    }

    func credentials(for providerId: String) -> OAuthCredentials? {
        entries[providerId]
    }

    func store(_ credentials: OAuthCredentials, for providerID: String) {
        entries[providerID] = credentials
    }

    func remove(_ providerID: String) throws {
        removals += 1; guard removals > 1 else { throw POSIXError(.EIO) }; entries.removeValue(forKey: providerID)
    }
}

@Suite("Sign-in: kwwk's flows in apelin-agent, nothing secret on the wire", .timeLimit(.minutes(1)))
struct AccountDeskTests {
    static let silent: OAuthLoopbackFactory = { SilentListener(host: $0, port: $1, path: $2) }
    static let issued = OAuthCredentials(access: "tok-access-SECRET", refresh: "tok-refresh-SECRET", expires: 4_102_444_800_000)
    static let neverCalled: SignInLogin = { _, _, _ in Issue.record("an API-key sign-in ran a kwwk flow"); throw CancellationError() }
    static let openAICompatibleFields: ApelinCore.JSONValue = .array([
        fieldJSON("apiKey", secure: true),
        fieldJSON("baseUrl", placeholder: "https://…"),
        fieldJSON("defaultModel"),
        fieldJSON("apiFormat", required: false, defaultValue: AgentOpenAICompatibleAPI.chatCompletions.rawValue),
    ])

    static func creds(_ access: String, extras: [String: KWWKAI.JSONValue] = [:]) -> OAuthCredentials {
        OAuthCredentials(access: access, refresh: "", expires: .max, extras: extras)
    }

    static func makeDesk(
        store: any CredentialSource = DeliveredCredentialSource(), login: @escaping SignInLogin = neverCalled,
        listener: @escaping OAuthLoopbackFactory = silent, timeoutSeconds: Double = Double(AgentSignInRequest.timeoutSeconds),
        verifyKey: @escaping @Sendable (AgentProvider, OAuthCredentials, String?) async throws -> Void = { _, _, _ in },
    ) -> AccountDesk {
        AccountDesk(store: store, login: login, listener: listener, timeoutSeconds: timeoutSeconds, verifyKey: verifyKey)
    }

    static func start(_ desk: AccountDesk, _ provider: AgentProvider, method: AgentSignInMethod? = nil, id: String, waitEvent: Bool = true) async throws -> SignInRecorder {
        let rec = SignInRecorder()
        try await desk.start(AgentSignInRequest(provider: provider, method: method), taskID: TaskID(id), reporter: rec.reporter)
        if waitEvent {
            try await rec.waitFor { !$0.events.isEmpty }
        }
        return rec
    }

    static func respond(_ desk: AccountDesk, _ id: String, _ fields: [AgentSignInField: String], verify: Bool? = nil) async throws {
        try await desk.respond(AgentSignInRespondRequest(taskID: TaskID(id), fields: fields, verifyModel: verify))
    }

    static func finish(_ desk: AccountDesk, _ id: String, _ fields: [AgentSignInField: String], rec: SignInRecorder, verify: Bool? = nil) async throws {
        try await respond(desk, id, fields, verify: verify); try await rec.waitDone()
    }

    static func fieldJSON(_ key: String, required: Bool = true, secure: Bool = false, placeholder: String? = nil, defaultValue: String? = nil) -> ApelinCore.JSONValue {
        var obj: [String: ApelinCore.JSONValue] = ["key": .string(key), "required": .bool(required), "secure": .bool(secure)]
        if let placeholder {
            obj["placeholder"] = .string(placeholder)
        }; if let defaultValue {
            obj["defaultValue"] = .string(defaultValue)
        }
        return .object(obj)
    }

    static func deviceFlow(_ approval: AsyncStream<Void>) -> SignInLogin {
        { provider, callbacks, _ in
            #expect(provider == .githubCopilot)
            let code = OAuthLogin.DeviceCode(code: "ABCD-1234", verificationURL: URL(string: "https://github.com/login/device")!, pageHoldsCode: false)
            await callbacks.onDeviceCode?(code)
            return try await callbacks.browser!.run(code.verificationURL) { for await _ in approval {
                return issued
            }; throw CancellationError() }
        }
    }

    static let browserFlow: SignInLogin = { provider, callbacks, _ in
        #expect(provider == .anthropicOAuth)
        let listener = try callbacks.loopback("localhost", 53692, "/callback")
        try await listener.listen(); defer { listener.stop() }
        let page = URL(string: "https://claude.ai/oauth/authorize?state=s1&redirect_uri=\(listener.redirectURI)")!
        let params = try await callbacks.browser!.run(page) { try await listener.waitForCallback() }
        guard params["state"] == "s1", params["code"] == "c1" else { throw OAuthError.invalidResponse("anthropic OAuth state mismatch") }
        return issued
    }

    @Test
    func `device flow, browser paste fallback, and PasteableLoopback validation`() async throws {
        let (approval, approve) = AsyncStream<Void>.makeStream()
        let dStore = DeliveredCredentialSource(), dDesk = Self.makeDesk(store: dStore, login: Self.deviceFlow(approval))
        let dRec = try await Self.start(dDesk, .githubCopilot, id: "t1")
        #expect(dRec.events == [SignInRecorder.Event(kind: "deviceCode", payload: .object(["code": .string("ABCD-1234"), "verificationURL": .string("https://github.com/login/device"), "pageHoldsCode": .bool(false)]))])
        await #expect(throws: ApelinError.self) { try await Self.respond(dDesk, "t1", [.apiKey: "x"]) }
        approve.yield(); try await dRec.waitDone()
        let dStored = await dStore.credentials(for: "github-copilot"), listed = await dDesk.list().accounts
        #expect(dRec.state == .succeeded && dStored == Self.issued && !dRec.transcript.contains("SECRET"))
        #expect(listed.map(\.provider) == AgentProvider.signInOrder && listed.filter(\.signedIn).map(\.provider) == [.githubCopilot] && listed.first { $0.provider == .githubCopilot }?.models?.isEmpty == false)

        let bStore = DeliveredCredentialSource(), bDesk = Self.makeDesk(store: bStore, login: Self.browserFlow)
        let bRec = try await Self.start(bDesk, .anthropicOAuth, id: "t2")
        #expect(bRec.events.map(\.kind) == ["authorize"] && bRec.events[0].payload?["acceptsCallbackURL"] == .bool(true) && bRec.events[0].payload?["url"]?.stringValue?.hasPrefix("https://claude.ai/oauth/authorize") == true)
        for bad: [AgentSignInField: String] in [[.callbackURL: "hello"], [.apiKey: "k"]] {
            await #expect(throws: ApelinError.self) { try await Self.respond(bDesk, "t2", bad) }
        }
        #expect(bRec.state == nil)
        try await Self.finish(bDesk, "t2", [.callbackURL: "http://localhost:53692/callback?code=c1&state=s1"], rec: bRec)
        let bStored = await bStore.credentials(for: "anthropic")
        #expect(bRec.state == .succeeded && bStored == Self.issued && !bRec.transcript.contains("SECRET") && !bRec.transcript.contains("c1&"))

        #expect(try PasteableLoopback.parameters(of: "http://localhost:1455/auth/callback?code=c1&state=s1")["code"] == "c1")
        #expect(try PasteableLoopback.parameters(of: "http://127.0.0.1:9/authorize?authCodeInfo=%7B%22AuthCode%22%3A%22a1%22%7D") == ["authCodeInfo": #"{"AuthCode":"a1"}"#])
        #expect(try PasteableLoopback.parameters(of: "http://localhost:1/callback?error=access_denied")["error"] == "access_denied")
        for address in ["http://127.0.0.1:9/authorize", "http://127.0.0.1:9/authorize?authCodeInfo=", "hello"] {
            #expect(throws: ApelinError.self) { try PasteableLoopback.parameters(of: address) }
        }
    }

    @Test(arguments: [
        (AgentProvider.trae, "127.0.0.1:0/authorize", "www.trae.cn", "auth_callback_url"),
        (AgentProvider.raccoon, "127.0.0.1:0/auth/callback", "xiaohuanxiong.com", "redirect"),
    ])
    func `Trae CN and Raccoon bind any loopback port and reject non-redirect pastes`(provider: AgentProvider, asked: String, host: String, redirectParameter: String) async throws {
        let opened = SignInRecorder()
        let desk = Self.makeDesk(login: KWWKSignIn.login, listener: { h, p, path in
            opened.reporter.emit(TaskID("listener"), "\(h):\(p)\(path)", nil); return SilentListener(host: h, port: p, path: path)
        })
        #expect(provider.signInMethods == [.browser])
        let rec = try await Self.start(desk, provider, id: "p1")
        #expect(opened.events.map(\.kind) == [asked] && rec.events.map(\.kind) == ["authorize"] && rec.events[0].payload?["acceptsCallbackURL"] == .bool(true))
        let page = try #require(rec.events[0].payload?["url"]?.stringValue.flatMap(URLComponents.init(string:)))
        #expect(page.host == host && page.queryItems?.first { $0.name == redirectParameter }?.value == "http://\(asked)")
        await #expect(throws: ApelinError.self) { try await Self.respond(desk, "p1", [.callbackURL: "http://\(asked)?refreshToken=not-a-code"]) }
        let cancelled = await desk.cancel(TaskID("p1"))
        #expect(rec.state == nil && cancelled)
        try await rec.waitDone(); #expect(rec.state == .cancelled)
    }

    @Test
    func `OpenAI-compatible form validates fields without leaking secrets, trims key, and signs out cleanly`() async throws {
        let store = DeliveredCredentialSource(), desk = Self.makeDesk(store: store)
        let rec = try await Self.start(desk, .openAICompatible, id: "t3")
        #expect(rec.events.map(\.kind) == ["input"] && rec.events[0].payload?["fields"] == Self.openAICompatibleFields)
        let refusals: [[AgentSignInField: String]] = [
            [.apiKey: "sk-SECRET", .baseURL: "https://example.invalid"],
            [.apiKey: "sk-SECRET", .baseURL: "ftp://example.invalid", .defaultModel: "m"],
            [.apiKey: "sk-SECRET", .baseURL: "https://user:pw@example.invalid", .defaultModel: "m"],
            [.apiKey: "sk SECRET", .baseURL: "https://example.invalid", .defaultModel: "m"],
            [.apiKey: "sk-SECRET", .baseURL: "https://example.invalid", .defaultModel: "m", .callbackURL: "x"],
            [.apiKey: "sk-SECRET", .baseURL: "https://example.invalid", .defaultModel: "m", .apiFormat: "invalid-SECRET"],
            [.apiKey: "sk-SECRET", .baseURL: "https://example.invalid", .defaultModel: "m", .apiFormat: "chat_completions"],
        ]
        for values in refusals {
            do { try await Self.respond(desk, "t3", values); Issue.record("accepted \(values.keys.map(\.rawValue))") }
            catch let error as ApelinError { #expect(error.code == .badRequest && !error.message.contains("SECRET")) }
        }
        #expect(rec.state == nil)
        try await Self.finish(desk, "t3", [.apiKey: " sk-SECRET\n", .baseURL: "https://llm.example.invalid/v1", .defaultModel: "test-model"], rec: rec)
        let stored = try #require(await store.credentials(for: "openai-compatible"))
        #expect(rec.state == .succeeded && stored.access == "sk-SECRET" && stored.refresh.isEmpty && stored.expires == .max && !rec.transcript.contains("SECRET"))
        #expect(stored.extras["baseUrl"] == .string("https://llm.example.invalid/v1") && stored.extras["defaultModel"] == .string("test-model") && stored.extras["apiFormat"] == nil)
        #expect(try await desk.apiConfiguration(for: .openAICompatible).values["apiFormat"] == AgentOpenAICompatibleAPI.chatCompletions.rawValue)
        let account = await desk.list().accounts.first { $0.provider == .openAICompatible }
        #expect(account?.signedIn == true && account?.account == "llm.example.invalid" && account?.models == ["test-model"])
        await #expect(throws: ApelinError.self) { try await Self.respond(desk, "t3", [.apiKey: "again"]) }
        try await desk.signOut(.openAICompatible)
        let afterCreds = await store.credentials(for: "openai-compatible"), afterAccounts = await desk.list().accounts
        #expect(afterCreds == nil && afterAccounts.allSatisfy { !$0.signedIn })
        try await desk.signOut(.openAICompatible)
    }

    @Test
    func `OpenAI-compatible API format persists Responses selection, defaults when omitted, and rejects unknown values`() async throws {
        let store = DeliveredCredentialSource(), desk = Self.makeDesk(store: store)
        let rec1 = try await Self.start(desk, .openAICompatible, id: "fmt-1")
        try await Self.finish(desk, "fmt-1", [
            .apiKey: "sk-resp-SECRET",
            .baseURL: "https://resp.example.invalid/v1",
            .defaultModel: "gpt-5",
            .apiFormat: AgentOpenAICompatibleAPI.responses.rawValue,
        ], rec: rec1)
        let saved1 = try #require(await store.credentials(for: CredentialProviderID.openAICompatible))
        #expect(rec1.state == .succeeded && !rec1.transcript.contains("SECRET") && saved1.extras["apiFormat"] == .string("responses"))
        #expect(try await desk.apiConfiguration(for: .openAICompatible).values["apiFormat"] == "responses")

        // Editing back to Chat Completions updates the stored format.
        let rec2 = try await Self.start(desk, .openAICompatible, id: "fmt-2")
        try await Self.finish(desk, "fmt-2", [
            .apiKey: "sk-resp-SECRET",
            .baseURL: "https://resp.example.invalid/v1",
            .defaultModel: "gpt-5",
            .apiFormat: AgentOpenAICompatibleAPI.chatCompletions.rawValue,
        ], rec: rec2)
        let saved2 = try #require(await store.credentials(for: CredentialProviderID.openAICompatible))
        #expect(rec2.state == .succeeded && saved2.extras["apiFormat"] == .string("chatCompletions"))
        #expect(try await desk.apiConfiguration(for: .openAICompatible).values["apiFormat"] == "chatCompletions")

        // Empty apiFormat is treated as omitted and defaults to chatCompletions on read.
        let rec3 = try await Self.start(desk, .openAICompatible, id: "fmt-3")
        try await Self.finish(desk, "fmt-3", [
            .apiKey: "sk-resp-SECRET",
            .baseURL: "https://resp.example.invalid/v1",
            .defaultModel: "gpt-5",
            .apiFormat: "   ",
        ], rec: rec3)
        let saved3 = try #require(await store.credentials(for: CredentialProviderID.openAICompatible))
        #expect(rec3.state == .succeeded && saved3.extras["apiFormat"] == nil)
        #expect(try await desk.apiConfiguration(for: .openAICompatible).values["apiFormat"] == "chatCompletions")

        // Legacy or corrupted stored apiFormat falls back to chatCompletions in apiConfiguration.
        await store.store(Self.creds("sk-legacy", extras: ["baseUrl": .string("https://legacy.example.invalid/v1"), "apiFormat": .string("unknown")]), for: CredentialProviderID.openAICompatible)
        #expect(try await desk.apiConfiguration(for: .openAICompatible).values["apiFormat"] == "chatCompletions")

        // Other API-key providers reject apiFormat.
        let antRec = try await Self.start(desk, .anthropic, id: "fmt-ant")
        await #expect(throws: ApelinError.self) { try await Self.respond(desk, "fmt-ant", [.apiKey: "sk-ant-1", .apiFormat: "responses"]) }
        #expect(await desk.cancel(TaskID("fmt-ant")))
        try await antRec.waitDone()
    }

    @Test
    func `API-key providers present their forms, store credentials without leaks, and sign out independently`() async throws {
        let rows: [(AgentProvider, String, String, [AgentSignInField: String], String?, String?, [AgentSignInField]?, ApelinCore.JSONValue?)] = [
            (.anthropic, "anthropic-api-key", "sk-ant-SECRET", [.apiKey: "sk-ant-SECRET", .baseURL: ""], "api.anthropic.com", nil, nil, .array([
                Self.fieldJSON("apiKey", secure: true, placeholder: "sk-ant-api03-…"), Self.fieldJSON("baseUrl", required: false, defaultValue: "https://api.anthropic.com"),
            ])),
            (.openAI, "openai-api-key", "key-SECRET", [.apiKey: "key-SECRET"], "api.openai.com", nil, nil, nil),
            (.google, "google-api-key", "key-SECRET", [.apiKey: "key-SECRET"], "generativelanguage.googleapis.com", nil, nil, nil),
            (.deepSeek, CredentialProviderID.deepSeek, "deepseek-SECRET", [.apiKey: "deepseek-SECRET"], "api.deepseek.com", "deepseek-flash", nil, nil),
            (.fireworksNexus, FireworksNexus.providerId, "fw_SECRET", [.apiKey: "fw_SECRET"], nil, FireworksNexus.defaultModelId, [.apiKey, .defaultModel], nil),
            (.openCodeGo, OpenCodePlan.go.id, "oc_sk_SECRET", [.apiKey: "oc_sk_SECRET"], nil, OpenCodePlan.go.defaultModel, [.apiKey, .defaultModel], nil),
            (.openCodeZen, OpenCodePlan.zen.id, "oc_sk_SECRET", [.apiKey: "oc_sk_SECRET"], nil, OpenCodePlan.zen.defaultModel, [.apiKey, .defaultModel], nil),
        ]
        let other = Self.creds("other-SECRET")
        for (provider, storeID, key, submit, defaultHost, defaultModel, expectedFields, exactForm) in rows {
            let store = DeliveredCredentialSource([CredentialProviderID.openAICompatible: other])
            let desk = Self.makeDesk(store: store, verifyKey: { v, c, _ in #expect(v == provider && c.access == key && c.extras.isEmpty) })
            let rec = try await Self.start(desk, provider, id: "key-\(storeID)")
            #expect(rec.events.first?.kind == "input" && provider.signInMethods == [.apiKey])
            if let exactForm {
                #expect(rec.events[0].payload?["fields"] == exactForm)
            } else if let defaultHost {
                guard case let .array(fields)? = rec.events.first?.payload?["fields"], fields.count == 2 else { Issue.record("\(provider) fields"); continue }
                #expect(fields[1]["key"] == .string("baseUrl") && fields[1]["defaultValue"] == .string("https://\(defaultHost)"))
            }
            if let expectedFields {
                #expect(provider.keyFields.map(\.field) == expectedFields)
            }
            try await Self.finish(desk, "key-\(storeID)", submit, rec: rec)
            let stored = try #require(await store.credentials(for: storeID)), account = try #require(await desk.list().accounts.first { $0.provider == provider })
            #expect(rec.state == .succeeded && stored.access == key && stored.extras.isEmpty && !rec.transcript.contains("SECRET") && account.signedIn && account.expiresAt == nil)
            if let defaultHost {
                #expect(account.account == defaultHost)
            }
            if let defaultModel {
                #expect(account.models?.contains(defaultModel) == true)
            }
            try await desk.signOut(provider)
            let removed = await store.credentials(for: storeID), kept = await store.credentials(for: CredentialProviderID.openAICompatible)
            #expect(removed == nil && kept == other)
        }
        #expect(AgentProvider.deepSeek.keyFields.first { $0.field == .baseURL }?.defaultValue == DeepSeekProvider.baseURL)
    }

    @Test
    func `key verification waits before saving, preserves previous key on failure, drops cancelled replies, and supports deferred probing`() async throws {
        func beginBlocked(_ id: String, checkProvider: Bool = false) async throws -> (DeliveredCredentialSource, AccountDesk, SignInRecorder, Task<Void, Error>, AsyncStream<Void>.Continuation) {
            let store = DeliveredCredentialSource(), (started, didStart) = AsyncStream<Void>.makeStream(), (reply, answer) = AsyncStream<Void>.makeStream()
            let desk = AccountDesk(store: store, verifyKey: { p, c, _ in
                if checkProvider {
                    #expect(p == .anthropic && c.access == "candidate")
                }
                didStart.yield(); for await _ in reply {
                    return
                }; throw CancellationError()
            })
            let rec = try await Self.start(desk, .anthropic, id: id)
            let resp = Task { try await Self.respond(desk, id, [.apiKey: "candidate"]) }
            for await _ in started {
                break
            }
            return (store, desk, rec, resp, answer)
        }
        let (store1, _, rec1, resp1, answer1) = try await beginBlocked("v-wait", checkProvider: true)
        let empty1 = await store1.providerIds().isEmpty
        #expect(empty1 && rec1.state == nil)
        answer1.yield(); try await resp1.value; try await rec1.waitDone()
        let saved1 = await store1.credentials(for: "anthropic-api-key")?.access
        #expect(rec1.state == .succeeded && saved1 == "candidate" && !rec1.transcript.contains("candidate"))

        let (store3, desk3, rec3, resp3, answer3) = try await beginBlocked("v-cancel")
        #expect(await desk3.cancel(TaskID("v-cancel")))
        answer3.yield(); await #expect(throws: CancellationError.self) { try await resp3.value }
        try await rec3.waitDone(); let empty3 = await store3.providerIds().isEmpty
        #expect(rec3.state == .cancelled && empty3)

        let old = Self.creds("previous"), store2 = DeliveredCredentialSource(["anthropic-api-key": old])
        let desk2 = AccountDesk(store: store2, verifyKey: {
            _, c, _ in if c.access == "rejected" {
                throw ApelinError(.unavailable, "Verification failed.")
            }
        })
        let rec2 = try await Self.start(desk2, .anthropic, id: "v-retry")
        await #expect(throws: ApelinError.self) { try await Self.respond(desk2, "v-retry", [.apiKey: "rejected"]) }
        let keptOld = await store2.credentials(for: "anthropic-api-key")
        #expect(rec2.state == nil && keptOld == old)
        try await Self.finish(desk2, "v-retry", [.apiKey: "accepted"], rec: rec2)
        let saved2 = await store2.credentials(for: "anthropic-api-key")?.access
        #expect(rec2.state == .succeeded && saved2 == "accepted")

        let desk4 = AccountDesk(store: DeliveredCredentialSource(), verifyKey: { _, _, _ in Issue.record("setup probed an unselected default model") })
        let rec4 = try await Self.start(desk4, .anthropic, id: "v-defer")
        try await Self.finish(desk4, "v-defer", [.apiKey: "candidate"], rec: rec4, verify: false)
        let isAPIKey = await desk4.list().accounts.first { $0.provider == .anthropic }?.isAPIKeyAccount
        #expect(rec4.state == .succeeded && isAPIKey == true)
    }

    @Test
    func `cancel, replacement, deadline timeout, lapses, API config editor, and model activation`() async throws {
        let (approval, _) = AsyncStream<Void>.makeStream()
        let store = DeliveredCredentialSource(), desk = Self.makeDesk(store: store, login: Self.deviceFlow(approval))
        let rec = try await Self.start(desk, .githubCopilot, id: "t5")
        let wrongCancel = await desk.cancel(TaskID("other")), rightCancel = await desk.cancel(TaskID("t5"))
        #expect(!wrongCancel && rightCancel); try await rec.waitDone()
        let empty = await store.providerIds().isEmpty
        #expect(rec.state == .cancelled && empty)

        let desk2 = Self.makeDesk(login: Self.browserFlow)
        let first = try await Self.start(desk2, .anthropicOAuth, id: "t6"), second = try await Self.start(desk2, .anthropicOAuth, id: "t7")
        #expect(first.state == .cancelled)
        await #expect(throws: ApelinError.self) { try await Self.respond(desk2, "t6", [.callbackURL: "http://localhost:53692/callback?code=c1&state=s1"]) }
        #expect(await desk2.cancel(TaskID("t7"))); try await second.waitDone(); #expect(second.state == .cancelled)

        let desk3 = Self.makeDesk(timeoutSeconds: 0.2)
        let rec3 = try await Self.start(desk3, .anthropic, id: "t8", waitEvent: false)
        try await rec3.waitDone()
        #expect(rec3.state == .failed && rec3.message?.contains("timed out") == true)
        #expect(AccountDesk.lapses(Self.issued) == nil && AccountDesk.lapses(Self.creds("k")) == nil && AccountDesk.lapses(OAuthCredentials(access: "k", refresh: "", expires: 1000)) == Date(timeIntervalSince1970: 1))

        let saved = Self.creds("test-saved-key", extras: ["baseUrl": .string("https://custom.example/v1"), "defaultModel": .string("saved-model")])
        let cfgDesk = AccountDesk(store: DeliveredCredentialSource(["anthropic-api-key": saved, "github-copilot": Self.issued]))
        #expect(try await cfgDesk.apiConfiguration(for: .anthropic).values == ["apiKey": "test-saved-key", "baseUrl": "https://custom.example/v1"])
        let listing = try await JSONCoding.encode(cfgDesk.list())
        #expect(!String(decoding: listing, as: UTF8.self).contains("test-saved-key"))
        await #expect(throws: ApelinError.self) { try await cfgDesk.apiConfiguration(for: .githubCopilot) }
        await #expect(throws: ApelinError.self) { try await cfgDesk.apiConfiguration(for: .openAI) }
        let defDesk = AccountDesk(store: DeliveredCredentialSource(["anthropic-api-key": Self.creds("test-default-key")]))
        #expect(try await defDesk.apiConfiguration(for: .anthropic).values["baseUrl"] == "https://api.anthropic.com")

        let secretCreds = Self.creds("SECRET"), actStore = DeliveredCredentialSource(["anthropic-api-key": secretCreds])
        let actDesk = AccountDesk(store: actStore, verifyKey: { p, v, m in
            #expect(p == .anthropic && v.access == "SECRET")
            if m == "denied-model" {
                throw ApelinError(.unavailable, "SECRET response")
            }
            #expect(m == "custom-model")
        })
        let actRec = SignInRecorder()
        try await actDesk.activateModels(AgentModelActivateRequest(provider: .anthropic, models: ["custom-model", "denied-model"]), taskID: TaskID("m1"), reporter: actRec.reporter)
        try await actRec.waitDone()
        let actKept = await actStore.credentials(for: "anthropic-api-key")
        #expect(actRec.state == .failed && actRec.events.map(\.kind) == ["modelVerified"] && actRec.message?.contains("denied-model") == true && !actRec.transcript.contains("SECRET") && actKept == secretCreds)

        let (started, signal) = AsyncStream<Void>.makeStream(), (replies, reply) = AsyncStream<Void>.makeStream()
        let actDesk2 = AccountDesk(store: DeliveredCredentialSource(["anthropic-api-key": Self.issued]), verifyKey: { _, _, _ in signal.yield(); for await _ in replies {
            return
        } })
        let actRec2 = SignInRecorder()
        try await actDesk2.activateModels(AgentModelActivateRequest(provider: .anthropic, models: ["custom"]), taskID: TaskID("m2"), reporter: actRec2.reporter)
        for await _ in started {
            break
        }
        #expect(await actDesk2.cancel(TaskID("m2"))); reply.yield(); try await actRec2.waitDone()
        #expect(actRec2.state == .cancelled && actRec2.events.isEmpty)
    }

    @Test
    func `multiple OpenAI-compatible endpoints list, sign in, configure, resolve, and sign out independently`() async throws {
        let firstID = CredentialProviderID.openAICompatible
        func listed(_ stored: [String]) -> [String] {
            AccountDesk.listed(.openAICompatible, stored: Set(stored)).map(\.rawValue)
        }
        #expect(listed([]) == ["openAICompatible"] && listed([firstID]) == ["openAICompatible", "openAICompatible.2"])
        #expect(listed([firstID, "openai-compatible.2", "openai-compatible.4"]) == ["openAICompatible", "openAICompatible.2", "openAICompatible.4", "openAICompatible.3"])
        #expect(listed(["openai-compatible.2"]) == ["openAICompatible.2", "openAICompatible"] && listed([firstID, "openai-compatible.02", "openai-compatible.1", "openai-compatible.x", "openai-codex"]) == ["openAICompatible", "openAICompatible.2"])
        #expect(AccountDesk.listed(.deepSeek, stored: [firstID]) == [.deepSeek] && AgentProvider.openAICompatibleEndpoint(7).storeID == "openai-compatible.7")
        #expect(CredentialProviderID.endpointNumber("openai-compatible.7") == 7 && CredentialProviderID.endpointNumber(firstID) == nil && CredentialInbox.isKnown("openai-compatible.7") && !CredentialInbox.isKnown("openai-compatible.100"))

        let first = Self.creds("sk-FIRST-SECRET", extras: ["baseUrl": .string("https://one.example.invalid/v1"), "defaultModel": .string("model-one")])
        let store = DeliveredCredentialSource([firstID: first]), desk = Self.makeDesk(store: store)
        func endpoints() async -> [AgentAccount] {
            await desk.list().accounts.filter { $0.provider.kind == .openAICompatible }
        }
        let second = AgentProvider.openAICompatibleEndpoint(2), offered = await endpoints()
        #expect(offered.map(\.provider) == [.openAICompatible, second] && offered.map(\.signedIn) == [true, false] && offered[1].method == .apiKey)

        let rec = try await Self.start(desk, second, id: "endpoint-2")
        #expect(rec.events[0].payload?["fields"] == Self.openAICompatibleFields)
        try await Self.finish(desk, "endpoint-2", [.apiKey: "sk-SECOND-SECRET", .baseURL: "https://two.example.invalid/v1", .defaultModel: "model-two"], rec: rec)
        let storedFirst = await store.credentials(for: "openai-compatible"), stored = try #require(await store.credentials(for: "openai-compatible.2"))
        #expect(rec.state == .succeeded && !rec.transcript.contains("SECRET") && storedFirst == first && stored.access == "sk-SECOND-SECRET" && stored.extras["baseUrl"] == .string("https://two.example.invalid/v1"))

        let both = await endpoints()
        #expect(both.map(\.provider) == [.openAICompatible, second, .openAICompatibleEndpoint(3)] && both.map(\.account) == ["one.example.invalid", "two.example.invalid", nil] && both.map(\.models) == [["model-one"], ["model-two"], nil])
        #expect(try await desk.apiConfiguration(for: second).values["baseUrl"] == "https://two.example.invalid/v1")
        #expect(try await desk.apiConfiguration(for: .openAICompatible).values["apiKey"] == "sk-FIRST-SECRET")

        let manager = OAuthManager(source: store)
        let one = try #require(try await ProviderRegistration.resolve(storeID: "openai-compatible", manager: manager))
        let two = try #require(try await ProviderRegistration.resolve(storeID: "openai-compatible.2", manager: manager, modelOverride: "model-b"))
        let tok2 = try await two.authResolver?(two.model, nil)?.token, tok1 = try await one.authResolver?(one.model, nil)?.token
        #expect(one.model.baseURL == "https://one.example.invalid/v1" && one.model.id == "model-one" && two.model.baseURL == "https://two.example.invalid/v1" && two.model.id == "model-b")
        #expect(one.model.api == two.model.api && one.model.provider == two.model.provider && tok2 == "sk-SECOND-SECRET" && tok1 == "sk-FIRST-SECRET")
        #expect(try await ProviderRegistration.resolve(storeID: "openai-compatible.3", manager: manager) == nil)

        try await desk.signOut(.openAICompatible)
        let left = await endpoints(), keptSecond = await store.credentials(for: "openai-compatible.2")
        #expect(keptSecond == stored && left.map(\.provider) == [second, .openAICompatible] && left.map(\.signedIn) == [true, false])
    }

    @Test
    func `retired sign-ins, provider catalog, key forms, and refreshers stay aligned with kwwk`() async {
        let retired = OAuthCredentials(access: "retired-SECRET", refresh: "retired-refresh-SECRET", expires: 4_102_444_800_000)
        let store = DeliveredCredentialSource(["antigravity": retired, "agy": retired, "github-copilot": Self.issued]), desk = Self.makeDesk(store: store)
        let listed = await desk.list().accounts, idsAfter = await store.providerIds()
        #expect(idsAfter == ["github-copilot"] && listed.map(\.provider) == AgentProvider.signInOrder && listed.filter(\.signedIn).map(\.provider) == [.githubCopilot])
        _ = await desk.list(); #expect(await store.credentials(for: "github-copilot") == Self.issued)

        let flaky = RemovalRefusedOnce(["antigravity": Self.issued, "agy": Self.issued]), flakyDesk = Self.makeDesk(store: flaky)
        _ = await flakyDesk.list(); #expect(await flaky.providerIds() == ["antigravity"])
        _ = await flakyDesk.list(); #expect(await flaky.providerIds().isEmpty)
        _ = await flakyDesk.list(); #expect(await flaky.removals == 3)

        let apelin = Set(AgentProvider.allCases.map(\.storeID)), kwwk = Set(providerDirectory.map(\.storeId)), subscriptions = Set(OAuthSubscriptions.providers.map(\.id))
        let kwwkAll = kwwk.union(subscriptions)
        for item in AgentProvider.retired {
            #expect(!apelin.contains(item.storeID) && CredentialProviderID.endpointNumber(item.storeID) == nil && !kwwkAll.contains(item.storeID) && !CredentialInbox.isKnown(item.storeID))
        }
        #expect(apelin == CredentialInbox.knownProviders && apelin.count == AgentProvider.allCases.count && Set(AgentProvider.signInOrder) == Set(AgentProvider.allCases) && AgentProvider.signInOrder.count == AgentProvider.allCases.count)
        #expect(Array(AgentProvider.signInOrder.prefix(4)) == [.openAICodex, .anthropicOAuth, .githubCopilot, .cursor])
        #expect(AgentProvider.signInOrder.filter { $0.signInMethod == .apiKey } == [.openAI, .deepSeek, .fireworksNexus, .openCodeGo, .openCodeZen, .google, .anthropic, .openAICompatible])
        #expect(kwwk.subtracting(apelin).isEmpty && apelin.subtracting(kwwk) == [CredentialProviderID.deepSeek])

        for sub in OAuthSubscriptions.providers {
            let p = AgentProvider.allCases.first { $0.storeID == sub.id }
            #expect(p != nil && p.map { $0.signInMethod != .apiKey } == true, "\(sub.id)")
        }
        for desc in providerDirectory where desc.formTitle != nil && !subscriptions.contains(desc.storeId) {
            #expect(AgentProvider.allCases.first { $0.storeID == desc.storeId }?.signInMethods.contains(.apiKey) == true, "\(desc.storeId)")
        }
        #expect(SignInKeyForms.all.map(\.provider) == [.anthropic, .openAI, .google, .deepSeek, .fireworksNexus, .openCodeGo, .openCodeZen, .openRouter, .openAICompatible])
        for form in SignInKeyForms.all {
            #expect(form.fields.first == KeyField(field: .apiKey, required: true, placeholder: form.fields.first?.placeholder) && form.fields.filter(\.secure).count == 1 && !form.fields.contains { $0.field == .callbackURL })
        }
        for p in AgentProvider.allCases where p.signInMethods.contains(.apiKey) {
            #expect(!p.keyFields.isEmpty, "\(p)")
        }
        let refresherIDs = Set(KimiIdentity.refreshers().map(\.id))
        #expect(refresherIDs.isSuperset(of: OAuthSubscriptions.refreshedIds) && refresherIDs.contains("devin"))
    }

    @Test(arguments: [AgentProvider.kimiCoding, .kimiCodingGlobal])
    func `Kimi device flow reuses stored deviceId and formats fresh ids`(site: AgentProvider) async throws {
        let seen = SignInRecorder(), deviceID = "0123456789abcdef0123456789abcdef"
        let login: SignInLogin = { provider, callbacks, options in
            #expect(provider == site)
            let identity = try #require(options.kimiIdentity)
            seen.reporter.emit(TaskID("seen"), identity.deviceId, nil)
            let code = OAuthLogin.DeviceCode(code: "KIMI-0001", verificationURL: URL(string: "https://www.kimi.com/code/authorize_device?user_code=KIMI-0001")!, pageHoldsCode: true)
            await callbacks.onDeviceCode?(code)
            return try await callbacks.browser!.run(code.verificationURL) { var c = Self.issued; c.extras[KimiIdentity.deviceIDExtra] = .string(identity.deviceId); return c }
        }
        let store = DeliveredCredentialSource([site.storeID: OAuthCredentials(access: "old-SECRET", refresh: "old-refresh-SECRET", expires: 1, extras: [KimiIdentity.deviceIDExtra: .string(deviceID)])])
        let desk = Self.makeDesk(store: store, login: login)
        let rec = try await Self.start(desk, site, id: "k1", waitEvent: false)
        try await rec.waitDone()
        let storedID = await store.credentials(for: site.storeID)?.extras[KimiIdentity.deviceIDExtra]
        #expect(rec.state == .succeeded && rec.events.map(\.kind) == ["deviceCode"] && rec.events[0].payload?["pageHoldsCode"] == .bool(true))
        #expect(seen.events.map(\.kind) == [deviceID] && storedID == .string(deviceID) && !rec.transcript.contains("SECRET"))
        let fresh = KimiIdentity.identity(recordedIn: nil).deviceId
        #expect(fresh.count == 32 && fresh.allSatisfy(\.isHexDigit) && fresh == fresh.lowercased())
    }

    @Test
    func `Cursor polled flow refuses paste and OpenRouter supports browser or API-key with apelinSignInMethod extra`() async throws {
        let (approval, approve) = AsyncStream<Void>.makeStream(), cursorStore = DeliveredCredentialSource()
        let cursorDesk = Self.makeDesk(store: cursorStore, login: { p, cb, opts in
            #expect(p == .cursor && opts == SignInOptions())
            return try await cb.browser!.run(URL(string: "https://cursor.com/loginDeepControl?uuid=u")!) { for await _ in approval {
                return Self.issued
            }; throw CancellationError() }
        })
        let cRec = try await Self.start(cursorDesk, .cursor, id: "c1")
        #expect(cRec.events == [SignInRecorder.Event(kind: "authorize", payload: .object(["url": .string("https://cursor.com/loginDeepControl?uuid=u"), "acceptsCallbackURL": .bool(false)]))])
        do { try await Self.respond(cursorDesk, "c1", [.callbackURL: "http://localhost:1/x?code=c"]); Issue.record("polled flow took paste") }
        catch let error as ApelinError { #expect(error.code == .conflict) }
        approve.yield(); try await cRec.waitDone()
        let cCreds = await cursorStore.credentials(for: "cursor"), cAcct = await cursorDesk.list().accounts.first { $0.provider == .cursor }
        #expect(cRec.state == .succeeded && cCreds == Self.issued && cAcct?.signedIn == true && cAcct?.method == .browser)

        let orStore = DeliveredCredentialSource(), orDesk = Self.makeDesk(store: orStore), listed = await orDesk.list().accounts
        let openRouter = listed.first { $0.provider == .openRouter }
        #expect(openRouter?.method == .browser && openRouter?.alternativeMethods == [.apiKey] && listed.filter { $0.alternativeMethods != nil }.map(\.provider) == [.openRouter])
        let o0 = SignInRecorder()
        await #expect(throws: ApelinError.self) { try await orDesk.start(AgentSignInRequest(provider: .openRouter, method: .deviceCode), taskID: TaskID("o0"), reporter: o0.reporter) }
        await #expect(throws: ApelinError.self) { try await orDesk.start(AgentSignInRequest(provider: .cursor, method: .apiKey), taskID: TaskID("o0"), reporter: o0.reporter) }
        #expect(o0.events.isEmpty && o0.state == nil)
        let o1 = try await Self.start(orDesk, .openRouter, method: .apiKey, id: "o1")
        #expect(o1.events[0].payload?["fields"] == .array([Self.fieldJSON("apiKey", secure: true, placeholder: "sk-or-v1-…"), Self.fieldJSON("defaultModel", required: false, placeholder: "anthropic/claude-sonnet-5")]))
        await #expect(throws: ApelinError.self) { try await Self.respond(orDesk, "o1", [.apiKey: "sk-or-SECRET", .baseURL: "https://x.invalid"]) }
        try await Self.finish(orDesk, "o1", [.apiKey: "sk-or-SECRET"], rec: o1)
        let stored = try #require(await orStore.credentials(for: "openrouter"))
        #expect(o1.state == .succeeded && stored.access == "sk-or-SECRET" && stored.extras["apelinSignInMethod"] == .string("apiKey") && !o1.transcript.contains("SECRET"))
    }
}
