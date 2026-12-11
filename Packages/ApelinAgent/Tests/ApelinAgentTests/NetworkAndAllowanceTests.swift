@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

private func drainRun(_ session: AgentSession, sending: () async throws -> Void) async throws -> [AgentSessionEvent] {
    let stream = try await session.events(afterSeq: 0)
    try await sending()
    var events: [AgentSessionEvent] = []
    for await record in stream {
        events.append(record.event)
        if case .finished = record.event {
            break
        }
    }
    await session.waitForIdle()
    return events
}

@Suite("A model request the network failed")
struct NetworkRecoveryTests {
    private struct Attempt: Sendable {
        var events: [AssistantMessageEvent]
        var final: AssistantMessage
    }

    private struct Route: Sendable {
        let box = LockedBox(0)
        let missing: Int
        var checks: Int {
            box.withValue { $0 }
        }

        var path: NetworkPath {
            let box = box
            let missing = missing
            return NetworkPath { box.withValue { $0 += 1; return $0 > missing } }
        }
    }

    private static let model = Model(id: "test-1", api: "test", provider: "test")
    private static let quick = NetworkRecovery.Patience(pathWait: 5000, pathPoll: 10, secureConnectionPause: 10, secureConnectionRetries: 2)

    private static func message(_ content: [AssistantBlock], stopReason: StopReason = .stop) -> AssistantMessage {
        AssistantMessage(content: content, api: "test", provider: "test", model: model.id, stopReason: stopReason)
    }

    private static func failure(_ code: Int, after text: String? = nil) -> Attempt {
        var events: [AssistantMessageEvent] = [.start(partial: message([]))]
        var content: [AssistantBlock] = []
        if let text {
            content = [.text(TextContent(text: text))]
            events.append(.textDelta(contentIndex: 0, delta: text, partial: message(content)))
        }
        var failed = message(content, stopReason: .error)
        failed.errorMessage = "Error Domain=NSURLErrorDomain Code=\(code)"
        failed.failure = ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: code)
        events.append(.error(reason: .error, error: failed))
        return Attempt(events: events, final: failed)
    }

    private static func reply(_ text: String) -> Attempt {
        let done = message([.text(TextContent(text: text))])
        return Attempt(events: [.start(partial: message([])), .textDelta(contentIndex: 0, delta: text, partial: done), .done(reason: .stop, message: done)], final: done)
    }

    private static func run(
        _ attempts: [Attempt],
        path: NetworkPath = NetworkPath { true },
        patience: NetworkRecovery.Patience = quick,
        cancellation: CancellationHandle? = nil,
    ) async throws -> (events: [String], final: AssistantMessage, calls: Int, waits: [NetworkRecovery.Wait]) {
        let state = LockedBox((attempts, 0))
        let waits = LockedBox<[NetworkRecovery.Wait]>([])
        let inner: StreamFn = { _, _, _ in
            let attempt = state.withValue { box -> Attempt in box.1 += 1; return box.0.removeFirst() }
            let (stream, out) = AssistantMessageStream.makeStream()
            for event in attempt.events {
                out.push(event)
            }
            out.end(attempt.final)
            return stream
        }
        let stream = NetworkRecovery.stream(path: path, patience: patience, inner: inner) { wait in waits.withValue { $0.append(wait) } }
        let response = try await stream(model, Context(), StreamOptions(cancellation: cancellation))
        var events: [String] = []
        for await event in response {
            events.append(event.type)
        }
        return await (events, response.result(), state.withValue { $0.1 }, waits.withValue { $0 })
    }

    private static func fauxFailure(_ code: Int, text: String? = nil) -> FauxResponseStep {
        var failed = fauxAssistantMessage(blocks: text.map { [fauxText($0)] } ?? [], stopReason: .error, errorMessage: "Error Domain=NSURLErrorDomain Code=\(code)")
        failed.failure = ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: code)
        return .message(failed)
    }

    private static func fauxRun(
        _ responses: [FauxResponseStep],
        network: NetworkPath = NetworkPath { true },
        prompt: String = "Hi",
        setup: (TemporaryHome) throws -> Void = { _ in },
    ) async throws -> (events: [AgentSessionEvent], calls: Int) {
        let home = try TemporaryHome()
        defer { home.remove() }
        try setup(home)
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(responses)
        let session = try await home.session(provider: .registered(faux.getModel()), network: network)
        let events = try await drainRun(session) { try await session.prompt(prompt) }
        await session.close()
        return (events, faux.state.callCount)
    }

    private static func isError(_ event: AgentSessionEvent) -> Bool {
        if case .error = event {
            true
        } else {
            false
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `handshake retries succeed once and give up after two retries`() async throws {
        let ok = try await Self.run([Self.failure(NSURLErrorSecureConnectionFailed), Self.reply("Hello.")])
        #expect(ok.final.stopReason == .stop && ok.final.content == [.text(TextContent(text: "Hello."))])
        #expect(ok.events == ["start", "start", "text_delta", "done"] && ok.calls == 2 && ok.waits == [.handshake])

        let exhaust = try await Self.run(Array(repeating: Self.failure(NSURLErrorSecureConnectionFailed), count: 3))
        #expect(exhaust.final.stopReason == .error && exhaust.final.failure?.transportCode == NSURLErrorSecureConnectionFailed)
        #expect(exhaust.events.last == "error" && exhaust.calls == 3 && exhaust.waits.count == 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [NSURLErrorNotConnectedToInternet, NSURLErrorBadServerResponse])
    func `an offline request is handed to kwwk once the route is back, not asked again here`(code: Int) async throws {
        let route = Route(missing: 5)
        let res = try await Self.run([Self.failure(code)], path: route.path)
        #expect(res.final.failure?.transportCode == code && res.events == ["start", "error"] && route.checks > 5 && res.calls == 1 && res.waits == [.route])
    }

    @Test(.timeLimit(.minutes(1)))
    func `existing route, bounded wait, post-start failure, and cancellation behave as expected`() async throws {
        let online = try await Self.run([Self.failure(NSURLErrorNotConnectedToInternet)])
        #expect(online.final.failure?.transportCode == NSURLErrorNotConnectedToInternet && online.waits.isEmpty)

        var short = Self.quick
        short.pathWait = 200
        let started = Date()
        let timedOut = try await Self.run([Self.failure(NSURLErrorNetworkConnectionLost)], path: NetworkPath { false }, patience: short)
        #expect(Date().timeIntervalSince(started) >= 0.2 && timedOut.final.failure?.transportCode == NSURLErrorNetworkConnectionLost && timedOut.waits.count == 1)

        let partial = try await Self.run([Self.failure(NSURLErrorSecureConnectionFailed, after: "Partial"), Self.reply("Again")], path: NetworkPath { false })
        #expect(partial.final.failure?.transportCode == NSURLErrorSecureConnectionFailed && partial.events == ["start", "text_delta", "error"] && partial.calls == 1 && partial.waits.isEmpty)

        let cancellation = CancellationHandle()
        var long = Self.quick
        long.pathWait = 60000
        let stop = Task { try await Task.sleep(for: .milliseconds(100)); cancellation.cancel() }
        let stopped = try await Self.run([Self.failure(NSURLErrorNotConnectedToInternet)], path: NetworkPath { false }, patience: long, cancellation: cancellation)
        _ = try await stop.value
        #expect(stopped.final.stopReason == .aborted && stopped.events == ["start", "error"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [NSURLErrorServerCertificateUntrusted, NSURLErrorBadURL])
    func `a certificate that will not do, and any other failure, passes straight through`(code: Int) async throws {
        let res = try await Self.run([Self.failure(code)], path: NetworkPath { false })
        #expect(res.final.failure?.transportCode == code && res.calls == 1 && res.waits.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `a request retried after a call runs it once and says it is reconnecting`() async throws {
        let (events, _) = try await Self.fauxRun([
            .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "file_read", arguments: ["reason": "Read the readme", "path": "README.md"])], stopReason: .toolUse)),
            Self.fauxFailure(NSURLErrorNotConnectedToInternet), Self.fauxFailure(NSURLErrorNotConnectedToInternet),
            .message(fauxAssistantMessage("It says hello.")),
        ], prompt: "What does the readme say?") { try $0.write("README.md", "Hello\n") }
        #expect(events.count(where: {
            if case .toolCallStarted = $0 {
                true
            } else {
                false
            }
        }) == 1)
        #expect(events.count(where: { $0 == .reconnecting }) == 2 && !events.contains(where: Self.isError) && events.last == .finished(reason: .completed))
    }

    @Test(.timeLimit(.minutes(1)))
    func `session waits for missing route, fails 401 immediately, recovers TLS handshake, and discards partial stream`() async throws {
        let (offline, _) = try await Self.fauxRun([Self.fauxFailure(NSURLErrorNotConnectedToInternet), .message(fauxAssistantMessage("Back online."))], network: Route(missing: 2).path)
        let waiting = try #require(offline.firstIndex(of: .waitingForNetwork))
        let asked = try #require(offline.firstIndex(of: .reconnecting))
        #expect(waiting < asked && offline.count(where: { $0 == .waitingForNetwork }) == 1 && offline.contains(.messageFinished(text: "Back online.")) && !offline.contains(where: Self.isError) && offline.last == .finished(reason: .completed))

        var refused = fauxAssistantMessage(blocks: [], stopReason: .error, errorMessage: "Invalid API key.")
        refused.failure = ProviderFailure(message: "Invalid API key.", httpStatus: 401)
        let (auth, authCalls) = try await Self.fauxRun([.message(refused)])
        #expect(authCalls == 1 && auth.contains(.error(message: "Invalid API key.", reason: .authentication)) && !auth.contains(.reconnecting) && !auth.contains(.waitingForNetwork) && auth.last == .finished(reason: .failed))

        let (tls, tlsCalls) = try await Self.fauxRun([Self.fauxFailure(NSURLErrorSecureConnectionFailed), .message(fauxAssistantMessage("Hello."))])
        #expect(tlsCalls == 2 && tls.contains(.reconnecting) && tls.contains(.messageFinished(text: "Hello.")) && !tls.contains(where: Self.isError) && tls.last == .finished(reason: .completed))

        let (cut, _) = try await Self.fauxRun([Self.fauxFailure(NSURLErrorNetworkConnectionLost, text: "Partial ans"), .message(fauxAssistantMessage("Full answer."))])
        let starts = cut.indices.filter { cut[$0] == .messageStarted }
        let discarded = try #require(cut.firstIndex(of: .messageDiscarded))
        let partial = cut[starts[0] ..< discarded].compactMap {
            if case let .textDelta(text) = $0 {
                text
            } else {
                nil
            }
        }
        #expect(starts.count == 2 && starts[0] < discarded && discarded < starts[1] && partial.joined() == "Partial ans" && cut[discarded...].contains(.reconnecting))
        #expect(cut.filter {
            if case .messageFinished = $0 {
                true
            } else {
                false
            }
        } == [.messageFinished(text: "Full answer.")] && cut.last == .finished(reason: .completed))
    }
}

@Suite("A spent allowance ends the turn at once", .serialized)
struct SpentAllowanceTests {
    struct Shape: Sendable, CustomTestStringConvertible {
        var name: String
        var api: String
        var reply: StandInProvider.Reply
        var testDescription: String {
            name
        }

        init(_ name: String, api: String = "openai-completions", _ reply: StandInProvider.Reply) {
            self.name = name; self.api = api; self.reply = reply
        }
    }

    static let copilotAllowance = StandInProvider.Reply.error(
        429,
        #"{"error":{"message":"You have exceeded your premium request allowance. We have automatically switched you to GPT-4.1 which is included with your plan.","code":"quota_exceeded"}}"#,
    )

    static let waitedOut: [Shape] = [
        Shape("GitHub Copilot 429 quota_exceeded", copilotAllowance),
        Shape("GitHub Copilot 429 monthly limit", api: "anthropic-messages", .error(429, #"{"error":{"message":"You've reached your monthly chat messages limit. Upgrade to Copilot Pro (30-day free trial) or wait for your limit to reset.","code":"quota_exceeded"}}"#)),
        Shape("BigModel 429 1308", .error(429, #"{"error":{"code":"1308","message":"已达到 5 小时的使用上限。您的限额将在 2026-11-21 18:21:32 重置。"}}"#)),
        Shape("Z.ai 429 1310", .error(429, #"{"error":{"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-11-28 18:21:32"}}"#)),
        Shape("Z.ai 429 1309", .error(429, #"{"error":{"code":"1309","message":"Your GLM Coding Plan package has expired and is temporarily unavailable."}}"#)),
        Shape("OpenRouter 429 free models per day", .error(429, #"{"error":{"message":"Rate limit exceeded: free-models-per-day. Add 10 credits to unlock 1000 free model requests per day","code":429}}"#)),
    ]

    static let spent: [Shape] = [
        Shape("OpenAI 429 insufficient_quota", .error(429, #"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","param":null,"code":"insufficient_quota"}}"#)),
        Shape("OpenAI Responses 429 insufficient_quota", api: "openai-responses", .error(429, #"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","param":null,"code":"insufficient_quota"}}"#)),
        Shape("DeepSeek 402", .error(402, #"{"error":{"message":"Insufficient Balance","type":"unknown_error","param":null,"code":"invalid_request_error"}}"#)),
        Shape("Anthropic 400 credit", api: "anthropic-messages", .error(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits."}}"#)),
        Shape("Anthropic 429 credit", api: "anthropic-messages", .error(429, #"{"type":"error","error":{"type":"rate_limit_error","message":"Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits."}}"#)),
        Shape("Claude subscription window", api: "anthropic-messages", .error(429, #"{"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed your account's rate limit. Please try again later."}}"#, headers: ["anthropic-ratelimit-unified-status": "rejected", "anthropic-ratelimit-unified-reset": "1900000000"])),
        Shape("GitHub Copilot 402", .error(402, #"{"error":{"message":"You have no quota left.","code":"quota_exceeded"}}"#)),
        Shape("Gemini 429 RESOURCE_EXHAUSTED, billing", api: "google-generative-ai", .error(429, #"{"error":{"code":429,"message":"You exceeded your current quota, please check your plan and billing details.","status":"RESOURCE_EXHAUSTED"}}"#)),
        Shape("OpenRouter 402", .error(402, #"{"error":{"message":"Insufficient credits. Add more using https://openrouter.ai/settings/credits","code":402}}"#)),
        Shape("Moonshot 429 exceeded_current_quota_error", .error(429, #"{"error":{"message":"Your account is suspended due to insufficient balance, please recharge your account","type":"exceeded_current_quota_error"}}"#)),
        Shape("Kimi For Coding 403", api: "anthropic-messages", .error(403, #"{"error":{"type":"permission_error","message":"You've reached your 5-hour usage limit. Quota will reset at 2026-11-21 20:00."}}"#)),
        Shape("BigModel 429 1113", .error(429, #"{"error":{"code":"1113","message":"余额不足或无可用资源包,请充值。"}}"#)),
        Shape("Codex 429 usage_limit_reached", api: "openai-responses", .error(429, #"{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached","resets_in_seconds":7200}}"#)),
        Shape("OpenRouter 402 in the stream", .stream([#"data: {"id":"x","choices":[{"index":0,"delta":{"content":"Hello "}}]}"# + "\n\n", #"data: {"error":{"code":402,"message":"Insufficient credits. Add more using https://openrouter.ai/settings/credits"}}"# + "\n\n"])),
    ]

    static let bursts: [Shape] = [
        Shape("Anthropic tokens per minute", api: "anthropic-messages", .error(429, #"{"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed the rate limit for your organization of 50,000 input tokens per minute."}}"#, headers: ["retry-after": "20"])),
        Shape("GitHub Copilot rate_limited", .error(429, #"{"error":{"message":"Sorry, you have been rate-limited. Please wait a moment before trying again.","code":"rate_limited"}}"#)),
        Shape("Gemini resource exhausted", api: "google-generative-ai", .error(429, #"{"error":{"code":429,"message":"Resource has been exhausted (e.g. check quota).","status":"RESOURCE_EXHAUSTED"}}"#)),
        Shape("OpenRouter free models per minute", .error(429, #"{"error":{"message":"Rate limit exceeded: free-models-per-min.","code":429}}"#)),
        Shape("A Chinese per-minute cap", .error(429, #"{"error":{"code":"1302","message":"已达到每分钟使用上限，请稍后再试。"}}"#)),
        Shape("OpenAI requests per minute", .error(429, #"{"error":{"message":"Rate limit reached for gpt-5 in organization org-x on requests per min (RPM): Limit 500, Used 500. Please try again in 120ms.","type":"requests","code":"rate_limit_exceeded"}}"#)),
    ]

    private static func attempt(_ shape: Shape) async throws -> AssistantMessage {
        let server = try #require(await StandInProvider([shape.reply]))
        defer { server.stop() }
        let model = await server.model(api: shape.api)
        let stream = SpentAllowance.stream { try await KWWKAI.stream(model: $0, context: $1, options: $2) }
        let response = try await stream(model, Context(messages: [.user(UserMessage(text: "Hi"))]), nil)
        for await _ in response {}
        #expect(server.requests == 1)
        return await response.result()
    }

    private static func standInRun(
        _ replies: [StandInProvider.Reply],
        sending: ((AgentSession) async throws -> Void)? = nil,
        afterRun: ((StandInProvider) async throws -> Void)? = nil,
    ) async throws -> (events: [AgentSessionEvent], requests: Int) {
        let home = try TemporaryHome()
        defer { home.remove() }
        let server = try #require(await StandInProvider(replies))
        defer { server.stop() }
        let session = try await home.session(provider: .registered(server.model()))
        let events = try await drainRun(session) {
            if let sending {
                try await sending(session)
            } else {
                try await session.prompt("Hi")
            }
        }
        try await afterRun?(server)
        await session.close()
        return (events, server.requests)
    }

    @Test(arguments: waitedOut + spent)
    func `a spent allowance is the quota, and kwwk does not ask again`(shape: Shape) async throws {
        let final = try await Self.attempt(shape)
        let failure = try #require(final.providerFailure)
        #expect(final.stopReason == .error && !failure.isRetryable && FailureReason.of(failure, hasRoute: true) == .quota)
    }

    @Test(arguments: bursts)
    func `a limit that opens again soon stays kwwk's to wait out`(shape: Shape) async throws {
        let final = try await Self.attempt(shape)
        let failure = try #require(final.providerFailure)
        #expect(failure.isRetryable && FailureReason.of(failure, hasRoute: true) == .rateLimit)
    }

    @Test
    func `isSpent and native compaction fallback distinguish quota errors from other failures`() async throws {
        let cases: [(ProviderFailure, Bool)] = [
            (ProviderFailure(message: "Daily limit", httpStatus: 401), false),
            (ProviderFailure(message: "connection lost", transportDomain: NSURLErrorDomain, transportCode: -1005), false),
            (ProviderFailure(message: "quota_exceeded"), true),
        ]
        for (failure, expected) in cases {
            #expect(SpentAllowance.isSpent(failure) == expected)
        }

        let refused = ProviderFailure(message: "You have exceeded your premium request allowance.", httpStatus: 429, providerCode: "quota_exceeded")
        #expect(refused.isRetryable)
        let compact = NativeCompactionFallback.compact { _, _, _, _ in throw refused }
        do {
            _ = try await compact(Model(id: "m", api: "test", provider: "test"), Context(), "", nil)
            Issue.record("the compaction answered")
        } catch {
            let failure = ProviderFailure.capture(error)
            #expect(!failure.isRetryable && failure.httpStatus == 429 && failure.providerCode == "quota_exceeded")
        }
        let busy = ProviderFailure(message: "Too many requests per minute", httpStatus: 429)
        let passing = NativeCompactionFallback.compact { _, _, _, _ in throw busy }
        await #expect(throws: busy) { _ = try await passing(Model(id: "m", api: "test", provider: "test"), Context(), "", nil) }
    }

    @Test(.timeLimit(.minutes(1)))
    func `session stops on spent allowance, retries bursts, and drops messages queued behind spent allowance`() async throws {
        let started = Date()
        let (spentEvents, spentReqs) = try await Self.standInRun([Self.copilotAllowance])
        #expect(Date().timeIntervalSince(started) < 10 && spentReqs == 1 && !spentEvents.contains(.reconnecting))
        #expect(spentEvents.contains(.error(message: "You have exceeded your premium request allowance. We have automatically switched you to GPT-4.1 which is included with your plan.", reason: .quota)) && spentEvents.last == .finished(reason: .failed))

        let busy = StandInProvider.Reply.error(429, #"{"error":{"message":"Sorry, you have been rate-limited. Please wait a moment before trying again.","code":"rate_limited"}}"#, headers: ["retry-after": "0"])
        let (burstEvents, burstReqs) = try await Self.standInRun([busy, .completion("Hello.")])
        #expect(burstReqs == 2 && burstEvents.contains(.reconnecting) && burstEvents.contains(.messageFinished(text: "Hello.")) && burstEvents.last == .finished(reason: .completed))

        let queued = UUID()
        let (dropEvents, dropReqs) = try await Self.standInRun([Self.copilotAllowance.after(1)], sending: { session in
            try await session.prompt("Hi", messageID: UUID())
            try await Task.sleep(for: .milliseconds(300))
            try await session.prompt("And this", messageID: queued)
        }, afterRun: { _ in try await Task.sleep(for: .milliseconds(300)) })
        #expect(dropEvents.contains(.queuedMessagesDropped(ids: [queued])) && dropEvents.count(where: {
            if case .finished = $0 {
                true
            } else {
                false
            }
        }) == 1 && dropReqs == 1)
    }
}

@Suite("Why a model request failed, for the reader")
struct FailureReasonTests {
    @Test
    func `provider failures, transport codes, thrown errors and event JSON map to reader reasons`() throws {
        let routePairs: [(Int, ApelinError.Reason?, ApelinError.Reason?)] = [
            (NSURLErrorNotConnectedToInternet, .offline, .offline), (NSURLErrorDataNotAllowed, .offline, .offline),
            (NSURLErrorInternationalRoamingOff, .offline, .offline), (NSURLErrorCannotFindHost, .network, .offline),
            (NSURLErrorCannotConnectToHost, .network, .offline), (NSURLErrorNetworkConnectionLost, .network, .offline),
            (NSURLErrorTimedOut, .timeout, .offline),
        ]
        for (code, withRoute, noRoute) in routePairs {
            let f = ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: code)
            #expect(FailureReason.of(f, hasRoute: true) == withRoute && FailureReason.of(f, hasRoute: false) == noRoute, "\(code)")
        }
        let singles: [(ProviderFailure, ApelinError.Reason?)] = [
            (ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: NSURLErrorSecureConnectionFailed), .network),
            (ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: NSURLErrorServerCertificateUntrusted), nil),
            (ProviderFailure(message: "Request was aborted", transportDomain: NSURLErrorDomain, transportCode: -999), nil),
            (ProviderFailure(message: "refused", httpStatus: 401), .authentication), (ProviderFailure(message: "refused", httpStatus: 402), .quota),
            (ProviderFailure(message: "refused", httpStatus: 429), .rateLimit), (ProviderFailure(message: "refused", httpStatus: 503), .server),
            (ProviderFailure(message: "prompt is too long: 250000 tokens > 200000 maximum", httpStatus: 400), .contextOverflow),
            (ProviderFailure(message: "model not found", httpStatus: 404), nil),
            (ProviderFailure(message: "context is too large and compaction failed", httpStatus: 503), .server),
            (ProviderFailure(message: "context is too large and compaction failed: compaction left 51590 tokens, above the recovery target of 39000"), .contextOverflow),
            (ProviderFailure(message: "context is too large and could not be compacted"), .contextOverflow),
            (ProviderFailure(message: "context requires approximately 70000 input tokens, exceeding the usable 60000-token input budget even after compaction"), .contextOverflow),
        ]
        for (failure, expected) in singles {
            #expect(FailureReason.of(failure, hasRoute: true) == expected, "\(failure)")
        }
        #expect(FailureReason.of(URLError(.notConnectedToInternet), hasRoute: true) == .offline && FailureReason.of(URLError(.cannotFindHost), hasRoute: true) == .network && FailureReason.of(CocoaError(.fileNoSuchFile), hasRoute: true) == nil)

        #expect(try JSONDecoder().decode(AgentSessionEvent.self, from: Data(#"{"error":{"message":"The provider stopped"}}"#.utf8)) == .error(message: "The provider stopped"))
        #expect(try !String(decoding: JSONEncoder().encode(AgentSessionEvent.error(message: "x")), as: UTF8.self).contains("reason"))
        let named = try JSONEncoder().encode(AgentSessionEvent.error(message: "x", reason: .offline))
        #expect(try JSONDecoder().decode(AgentSessionEvent.self, from: named) == .error(message: "x", reason: .offline))
        #expect(try JSONDecoder().decode(AgentSessionEvent.self, from: Data(#"{"error":{"message":"x","reason":"eclipse"}}"#.utf8)) == .error(message: "x", reason: ApelinError.Reason(rawValue: "eclipse")))
    }

    @Test(.timeLimit(.minutes(1)))
    func `deadlines return or rethrow in time, stop waiting past the limit, and honour cancellation`() async throws {
        #expect(try await Deadline.within(.seconds(5)) { 7 } == 7)
        await #expect(throws: URLError.self) { _ = try await Deadline.within(.seconds(5)) { throw URLError(.cannotFindHost) } }

        let gate = Gate()
        await #expect(throws: Deadline.Exceeded.self) {
            _ = try await Deadline.within(.milliseconds(100)) { await gate.wait(); await gate.markEnded(); return 1 }
        }
        #expect(await !gate.ended)
        await gate.open()

        let waiting = Task { try await Deadline.within(.seconds(30)) { try await Task.sleep(for: .seconds(30)); return 1 } }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
    }

    private actor Gate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var ended = false
        func wait() async {
            await withCheckedContinuation {
                if isOpen {
                    $0.resume()
                } else {
                    waiter = $0
                }
            }
        }

        func open() {
            isOpen = true; waiter?.resume(); waiter = nil
        }

        func markEnded() {
            ended = true
        }
    }
}
