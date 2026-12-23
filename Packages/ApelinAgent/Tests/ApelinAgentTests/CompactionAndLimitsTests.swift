@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("Compaction, fallback, and context limits")
struct CompactionAndLimitsTests {
    private static let longReply = String(repeating: "The build log says the hook loaded. ", count: 1200)
    private static let noSummary = ProviderFailure(message: "Anthropic compaction returned no summary")

    @Test(.timeLimit(.minutes(1)))
    func `manual compaction summarizes long chats, skips short ones, and refuses during an active run`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        faux.setResponses(Self.longTurns() + [
            .message(fauxAssistantMessage("The user built a tweak; the hook loads.")),
            .message(fauxAssistantMessage("Carrying on from the summary.")),
        ])
        let longSession = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
        var longEvents = try await longSession.events(afterSeq: 0).makeAsyncIterator()
        try await Self.send(longSession, ["one", "two", "three"])
        let beforeLong = try await longSession.log.readTranscript().count
        try await longSession.compact()
        let result = try #require(await Self.nextCompaction(from: &longEvents))
        let afterLong = try await longSession.log.readTranscript().count
        #expect(result.outcome == .compacted && (result.messagesCompacted ?? 0) > 0 && afterLong < beforeLong && result.summary == "The user built a tweak; the hook loads.")
        let logged = try await longSession.log.records(afterSeq: 0).compactMap {
            if case let .compactionFinished(r) = $0.event {
                r
            } else {
                nil
            }
        }
        #expect(logged == [result])

        try await Self.send(longSession, ["four"])
        let last = try await longSession.log.readTranscript().last
        guard case let .assistant(reply)? = last else { Issue.record("no reply after compacting: \(String(describing: last))"); return }
        #expect(reply.content == [fauxText("Carrying on from the summary.")])
        await longSession.close()

        faux.setResponses([.message(fauxAssistantMessage("Hello."))])
        let shortSession = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
        var shortEvents = try await shortSession.events(afterSeq: 0).makeAsyncIterator()
        try await Self.send(shortSession, ["hi"])
        let beforeShort = try await shortSession.log.readTranscript()
        try await shortSession.compact()
        let shortResult = try #require(await Self.nextCompaction(from: &shortEvents))
        let afterShort = try await shortSession.log.readTranscript()
        #expect(shortResult == AgentCompactionResult(outcome: .tooShort) && afterShort == beforeShort)
        await shortSession.close()

        faux.setResponses([
            .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_package_remove", arguments: ["reason": "Remove it", "installation_id": "inst-1"])], stopReason: .toolUse)),
            .message(fauxAssistantMessage("never reached")),
        ])
        let busy = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
        let busyStream = try await busy.events(afterSeq: 0)
        try await busy.prompt("remove it")
        for await record in busyStream {
            guard case .approvalRequested = record.event else { continue }
            await #expect(throws: ApelinError.self) { try await busy.compact() }
            await busy.abort()
            break
        }
        await busy.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `native compaction falls back on empty summary, keeps refusals, and parses recap markup`() async {
        let cases: [(any Error, Bool)] = [
            (Self.noSummary, true),
            (ProviderFailure(message: "Invalid Anthropic compaction completion: expected compaction stop reason", rawStopReason: "end_turn"), true),
            (ProviderFailure(message: "invalid x-api-key", httpStatus: 401), false),
            (ProviderFailure(message: "Overloaded", httpStatus: 529), false),
            (ProviderFailure(message: "The Internet connection appears to be offline.", transportDomain: NSURLErrorDomain, transportCode: NSURLErrorNotConnectedToInternet), false),
            (ProviderFailure(message: "Invalid Anthropic compaction completion: expected compaction stop reason", rawStopReason: "refusal"), false),
            (CancellationError(), false),
        ]
        for (error, expected) in cases {
            #expect(NativeCompactionFallback.returnedNoSummary(error) == expected)
        }

        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        let messages: [Message] = ["one", "two", "three"].flatMap { [.user(UserMessage(text: $0)), .assistant(fauxAssistantMessage($0 + ": " + Self.longReply))] }
        let empty: NativeCompactionFn = { _, _, _, _ in throw Self.noSummary }
        for (label, native) in [("kwwk alone", empty), ("the wrapper", NativeCompactionFallback.compact(empty))] {
            faux.setResponses([.message(fauxAssistantMessage("The user built a tweak; the hook loads."))])
            let compacted = await AgentContextCompactor.compactMessages(messages: messages, model: model, sessionId: "fallback", config: AgentContextCompactionConfig(nativeCompaction: native))
            guard case let .success(replacement) = compacted else { Issue.record("\(label): \(compacted)"); continue }
            #expect(replacement.messagesCompacted > 0 && CompactionRecap.summary(of: replacement.messages) == "The user built a tweak; the hook loads.")
        }

        let refused: NativeCompactionFn = { _, _, _, _ in throw ProviderFailure(message: "invalid x-api-key", httpStatus: 401) }
        let stillRefused = await AgentContextCompactor.compactMessages(messages: messages, model: model, sessionId: "fallback", config: AgentContextCompactionConfig(nativeCompaction: NativeCompactionFallback.compact(refused)))
        guard case let .failure(.failed(refusal)) = stillRefused else { Issue.record("refused request summarized: \(stillRefused)"); return }
        #expect(refusal.contains("invalid x-api-key"))

        let recap = "<previous-session-summary><kwwk-compaction version=\"2\">\n<history>Hooked &lt;SpringBoard&gt; &amp; logged &quot;loaded&quot;; it&apos;s &amp;lt;fine&amp;gt;.</history>\n<current-turn-prefix>Building the release.</current-turn-prefix>\n<file-operations><read path=\"Sources/Tweak.m\" /></file-operations></kwwk-compaction></previous-session-summary>"
        #expect(CompactionRecap.summary(of: [.user(UserMessage(text: recap, source: .compaction)), .user(UserMessage(text: "Carry on"))]) == "Hooked <SpringBoard> & logged \"loaded\"; it's &lt;fine&gt;.\n\nBuilding the release.")
        #expect(CompactionRecap.summary(of: [.user(UserMessage(text: " Plain recap ", source: .compaction))]) == "Plain recap")
        #expect(CompactionRecap.summary(of: [.user(UserMessage(text: recap))]) == nil && CompactionRecap.summary(of: []) == nil)
    }

    @Test
    func `model limits policy, sanitization, and context note thresholds`() {
        let relay = Model(id: "relay-model", api: "openai-completions", provider: "openai-compatible", baseURL: "https://relay.example/v1", contextWindow: 131_072, maxTokens: 32000)
        let limited = AgentModelLimits(contextWindow: 20000, maxOutputTokens: 4096).applied(to: relay)
        #expect(limited.contextWindow == 20000 && limited.maxTokens == 4096 && OutputTokenPolicy.automaticLimit(for: limited) == 4096)
        let windowOnly = AgentModelLimits(contextWindow: 64000).applied(to: relay)
        #expect(windowOnly.contextWindow == 64000 && windowOnly.maxTokens == 16000 && windowOnly.compat?.omitsAutomaticOutputLimit == nil)
        #expect(AgentModelLimits(contextWindow: 1_000_000).applied(to: relay).maxTokens == 32000 && AgentModelLimits().applied(to: relay) == relay)

        let deepSeek = Model(id: "deepseek-v4-pro", api: "openai-completions", provider: "openai-compatible", baseURL: "https://api.deepseek.com", contextWindow: 1_000_000, maxTokens: 384_000)
        #expect(OutputTokenPolicy.automaticLimit(for: deepSeek) == OutputTokenPolicy.openAIMaximumOutputTokens)
        #expect(OutputTokenPolicy.automaticLimit(for: AgentModelLimits(contextWindow: 65000).applied(to: deepSeek)) == 16250)
        #expect(OutputTokenPolicy.automaticLimit(for: AgentModelLimits(contextWindow: 65000, maxOutputTokens: 30000).applied(to: deepSeek)) == 30000)

        let openRouter = Model(id: "some/model", api: "openai-completions", provider: "openrouter", baseURL: "https://openrouter.ai/api/v1", contextWindow: 131_072, maxTokens: 32000)
        #expect(OutputTokenPolicy.automaticLimit(for: openRouter) == nil && OutputTokenPolicy.automaticLimit(for: AgentModelLimits(maxOutputTokens: 8000).applied(to: openRouter)) == 8000)

        let anthropic = Model(id: "m", api: "anthropic-messages", provider: "anthropic", contextWindow: 200_000, maxTokens: 128_000)
        let openAI = Model(id: "m", api: "openai-completions", provider: "openai", contextWindow: 400_000, maxTokens: 128_000)
        #expect(AgentModelLimits.automatic(of: anthropic) == AgentModelLimits(contextWindow: 200_000, maxOutputTokens: 128_000, images: false))
        #expect(AgentModelLimits.automatic(of: openAI).maxOutputTokens == OutputTokenPolicy.openAIMaximumOutputTokens)
        #expect(AgentModelLimits(contextWindow: 10).sanitized == nil && AgentModelLimits(maxOutputTokens: 0).sanitized == nil)
        #expect(AgentModelLimits(contextWindow: 20000, maxOutputTokens: 30000).sanitized == AgentModelLimits(contextWindow: 20000))

        var note = ContextNote()
        for (pct, fires) in [(30, false), (49, false), (51, true), (55, false), (60, true), (69, false), (72, true), (74, false), (80, false)] {
            #expect(note.note(percent: pct) == (fires ? ContextNote.text(percent: pct) : nil))
        }
        var reset = ContextNote()
        #expect(reset.note(percent: 65) != nil)
        #expect(reset.note(percent: 20) == nil)
        #expect(reset.told == 0)
        #expect(reset.note(percent: 52) != nil)
        var leap = ContextNote()
        for (pct, expected) in [(40, nil), (73, ContextNote.text(percent: 73)), (74, nil), (61, nil)] {
            #expect(leap.note(percent: pct) == expected)
        }
        #expect(leap.told == 60)
        #expect(leap.note(percent: 70) == ContextNote.text(percent: 70))

        let text = ContextNote.text(percent: 52)
        #expect(text.contains("<context-usage>The context is 52% full.") && text.contains("apelin_conversation_compact") && text.contains("at 75% Apelin compacts it automatically"))
        let output: [ToolResultBlock] = [.text(TextContent(text: "listed 3 files"))]
        #expect(ContextNote.removing(text, from: output + [.text(TextContent(text: text))]) == output && ContextNote.removing(text, from: output) == output)
    }

    @Test
    func `model limits reasoning overrides model reasoning, completions compat, and title reasoning`() {
        var existingCompat = ModelCompat()
        existingCompat.supportsStore = false
        let relay = Model(
            id: "custom-reasoner",
            api: "openai-completions",
            provider: "openai-compatible",
            baseURL: "https://api.together.xyz/v1",
            reasoning: false,
            compat: existingCompat,
        )
        let enabled = AgentModelLimits(reasoning: true).applied(to: relay)
        #expect(enabled.reasoning == true)
        #expect(enabled.compat?.supportsReasoningEffort == true)
        #expect(enabled.compat?.supportsStore == false)

        var pinnedOffCompat = ModelCompat()
        pinnedOffCompat.supportsReasoningEffort = false
        let pinnedOff = Model(id: "grok-custom", api: "openai-completions", provider: "xai", baseURL: "https://api.x.ai/v1", reasoning: false, compat: pinnedOffCompat)
        let pinnedEnabled = AgentModelLimits(reasoning: true).applied(to: pinnedOff)
        #expect(pinnedEnabled.reasoning == true)
        #expect(pinnedEnabled.compat?.supportsReasoningEffort == false)

        let responses = Model(id: "custom-responses", api: "openai-responses", provider: "openai-compatible", baseURL: "https://relay.example/v1", reasoning: false)
        let responsesEnabled = AgentModelLimits(reasoning: true).applied(to: responses)
        #expect(responsesEnabled.reasoning == true)
        #expect(responsesEnabled.compat == nil)

        let catalogReasoning = Model(
            id: "gpt-5.4",
            api: "openai-responses",
            provider: "openai",
            reasoning: true,
            thinkingLevelMap: ["off": "none", "minimal": nil, "low": "low", "high": "high"],
        )
        let disabled = AgentModelLimits(reasoning: false).applied(to: catalogReasoning)
        #expect(disabled.reasoning == false)
        #expect(disabled.compat == nil)

        let noLevels = Dictionary(uniqueKeysWithValues: ModelThinkingLevel.allCases.map { ($0.rawValue, String?.none) })
        let gate = Model(id: "gate-model", api: "trae", provider: "trae", reasoning: true, thinkingLevelMap: noLevels)
        #expect(clampThinkingLevel(gate, .high) == .off)
        let gateEnabled = AgentModelLimits(reasoning: true).applied(to: gate)
        #expect(clampThinkingLevel(gateEnabled, .high) == .high && clampThinkingLevel(gateEnabled, .low) == .low)
        #expect(AgentModelLimits(contextWindow: 64000).applied(to: gate).thinkingLevelMap == noLevels)
        #expect(AgentModelLimits(reasoning: true).applied(to: catalogReasoning).thinkingLevelMap == catalogReasoning.thinkingLevelMap)

        #expect(AgentSession.titleReasoning(for: relay) == nil)
        #expect(AgentSession.titleReasoning(for: enabled) == .low)
        #expect(AgentSession.titleReasoning(for: catalogReasoning) == .minimal)
        #expect(AgentSession.titleReasoning(for: disabled) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func `image input follows the model until it is overridden, for messages and tool results alike`() async throws {
        let seeing = Model(id: "m", api: "openai-completions", provider: "openai", input: [.text, .image])
        let blind = Model(id: "m", api: "openai-completions", provider: "openai", input: [.text])
        #expect(AgentModelLimits(images: false).applied(to: seeing).input == [.text] && AgentModelLimits(images: true).applied(to: seeing) == seeing)
        #expect(AgentModelLimits(images: true).applied(to: blind).input == [.text, .image] && AgentModelLimits(images: false).applied(to: blind) == blind)
        #expect(AgentModelLimits(reasoning: true).applied(to: seeing).input == seeing.input)
        #expect(AgentModelLimits.automatic(of: seeing).images == true && AgentModelLimits.automatic(of: blind).images == false)

        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let sent = LockedBox<[(images: Int, sees: Bool)]>([])
        let step = FauxResponseStep.factory { context, _, _, model in
            sent.withValue { $0.append((Self.images(in: context.messages), model.input.contains(.image))) }
            return fauxAssistantMessage("Done.")
        }
        faux.setResponses([step, step, step])
        var model = faux.getModel()
        model.input = [.text, .image]
        let provider = ProviderConfiguration.registered(model), credentials = DeliveredCredentialSource()
        let session = try await home.session(provider: provider, modelLimits: AgentModelLimits(images: false), credentials: credentials)
        let png = try #require(Data(base64Encoded: Self.png))
        try await session.prompt("Look", messageID: UUID(), files: [PromptFile(name: "dot.png", mimeType: "image/png", data: png)])
        await session.waitForIdle()
        try await session.configure(provider: provider, thinking: .off, credentials: credentials)
        try await Self.send(session, ["Look again"])
        try await session.configure(provider: provider, thinking: .off, modelLimits: AgentModelLimits(images: false), credentials: credentials)
        try await Self.send(session, ["And now"])
        let requests = sent.withValue { $0 }
        #expect(requests.map(\.images) == [0, 1, 0] && requests.map(\.sees) == [false, true, false])
        await session.close()

        let image = ImageContent(data: Self.png, mimeType: "image/png")
        let result = ToolResultMessage(toolCallId: "c", toolName: "image_view", content: [.image(image)], isError: false)
        let relay = NetworkRecovery.stream(path: NetworkPath { true }) { _ in }
        faux.setResponses([step, step])
        for input in [[InputModality.text], [.text, .image]] {
            model.input = input
            for try await _ in try await relay(model, Context(messages: [.toolResult(result)]), nil) {}
        }
        #expect(sent.withValue { $0 }.suffix(2).map(\.images) == [0, 1])
    }

    private static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="

    private static func images(in messages: [Message]) -> Int {
        messages.flatMap { message -> [ImageContent] in
            switch message {
            case let .user(user):
                user.content.compactMap { block in
                    guard case let .image(image) = block else { return nil }
                    return image
                }
            case let .toolResult(result):
                result.content.compactMap { block in
                    guard case let .image(image) = block else { return nil }
                    return image
                }
            default: []
            }
        }.count
    }

    @Test(.timeLimit(.minutes(1)))
    func `session applies live model limits and attaches hidden context-usage notes to tool results`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.write("README.md", "hello")
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let seen = LockedBox<[Model]>([])
        let recordStep = FauxResponseStep.factory { _, _, _, model in
            seen.withValue { $0.append(model) }
            return fauxAssistantMessage("Done.")
        }
        faux.setResponses([recordStep, recordStep, recordStep])
        let provider = ProviderConfiguration.registered(faux.getModel())
        let credentials = DeliveredCredentialSource()
        let session = try await home.session(provider: provider, mode: .relaxed, modelLimits: AgentModelLimits(contextWindow: 50000, maxOutputTokens: 2048), credentials: credentials)
        let (threshold, window) = await (session.automaticCompactionThreshold, session.requestUsage.window)
        #expect(threshold == 0.75 && AgentContextBudget.automaticCompaction == 0.75 && window == 50000)

        try await Self.send(session, ["One"])
        try await session.configure(provider: provider, thinking: .off, modelLimits: AgentModelLimits(contextWindow: 90000), credentials: credentials)
        try await Self.send(session, ["Two"])
        try await session.configure(provider: provider, thinking: .off, credentials: credentials)
        try await Self.send(session, ["Three"])
        let models = seen.withValue { $0 }
        #expect(models.map(\.contextWindow) == [50000, 90000, 128_000] && models.map(\.maxTokens) == [2048, 16384, 16384])
        await session.close()

        faux.setResponses([
            .message(fauxAssistantMessage("First: " + Self.longReply)),
            .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "file_list", arguments: ["reason": "Look at the project"])], stopReason: .toolUse)),
            .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "file_list", arguments: ["reason": "Look again"])], stopReason: .toolUse)),
            .message(fauxAssistantMessage("Listed.")),
        ])
        let noteSession = try await home.session(provider: provider, mode: .confirm)
        try await Self.send(noteSession, ["one"])
        let used = await noteSession.requestUsage.tokens
        try await noteSession.configure(provider: provider, thinking: .off, modelLimits: AgentModelLimits(contextWindow: used * 100 / 54), credentials: credentials)
        try await Self.send(noteSession, ["list the files"])

        let results = try await noteSession.log.readTranscript().compactMap {
            if case let .toolResult(r) = $0 {
                r
            } else {
                nil
            }
        }
        let notes = results.map { r in r.content.contains {
            if case let .text(t) = $0 {
                t.text.contains("<context-usage>The context is 5")
            } else {
                false
            }
        } }
        let shown = try await noteSession.log.records(afterSeq: 0).compactMap {
            if case let .toolCallFinished(r) = $0.event {
                r.output
            } else {
                nil
            }
        }
        let allHidden = shown.allSatisfy { !$0.contains("context-usage") }
        #expect(results.count == 2 && notes == [true, false] && shown.count == 2 && allHidden)
        await noteSession.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `apelin_conversation_compact runs when half full and refuses when short or mostly free`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let compactCall = FauxResponseStep.message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_conversation_compact", arguments: ["reason": "Save space"])], stopReason: .toolUse))

        faux.setResponses(Self.longTurns() + [
            compactCall,
            .message(fauxAssistantMessage("The user built a tweak; the hook loads.")),
            .message(fauxAssistantMessage("Carrying on from the summary.")),
        ])
        let provider = ProviderConfiguration.registered(faux.getModel())
        let session = try await home.session(provider: provider, mode: .confirm)
        try await Self.send(session, ["one", "two", "three"])
        let used = await session.requestUsage.tokens
        try await session.configure(provider: provider, thinking: .off, modelLimits: AgentModelLimits(contextWindow: used * 2), credentials: DeliveredCredentialSource())
        let before = try await session.log.readTranscript().count
        try await Self.send(session, ["four"])

        let events = try await session.log.records(afterSeq: 0).map(\.event)
        let answer = events.compactMap {
            if case let .toolCallFinished(r) = $0, r.name == "apelin_conversation_compact" {
                r.output
            } else {
                nil
            }
        }
        let hasStarted = events.contains {
            if case .compactionStarted = $0 {
                true
            } else {
                false
            }
        }
        let finished = events.compactMap {
            if case let .compactionFinished(r) = $0 {
                r
            } else {
                nil
            }
        }
        #expect(answer.count == 1 && answer[0].hasPrefix("Apelin compacts this conversation before your next step"))
        #expect(hasStarted && finished.count == 1 && finished.first?.outcome == .compacted && finished.first?.summary == "The user built a tweak; the hook loads.")
        let transcript = try await session.log.readTranscript()
        #expect(transcript.count < before + 4)
        guard case let .assistant(reply)? = transcript.last else { Issue.record("no reply after tool compaction"); return }
        #expect(reply.content == [fauxText("Carrying on from the summary.")])
        await session.close()
        let journal = try String(contentsOf: home.dataRoot.url.appendingPathComponent("Journal/Agent/\(session.id).log"), encoding: .utf8)
        #expect(journal.contains("| Started trigger=tool ") && journal.contains("| Ended outcome=compacted trigger=tool "))

        faux.setResponses([compactCall, .message(fauxAssistantMessage("Fine.")), .message(fauxAssistantMessage("Hello.")), compactCall, .message(fauxAssistantMessage("Fine again."))])
        let refused = try await home.session(provider: provider, mode: .confirm, modelLimits: AgentModelLimits(contextWindow: 5_000_000))
        try await Self.send(refused, ["compact now", "hi", "compact now"])
        let refusedEvents = try await refused.log.records(afterSeq: 0).map(\.event)
        let answers = refusedEvents.compactMap { event -> (String, Bool)? in
            if case let .toolCallFinished(r) = event, r.name == "apelin_conversation_compact" {
                (r.output, r.isError)
            } else {
                nil
            }
        }
        let allErrors = answers.allSatisfy(\.1)
        let anyStarted = refusedEvents.contains {
            if case .compactionStarted = $0 {
                true
            } else {
                false
            }
        }
        #expect(answers.count == 2 && allErrors && !anyStarted)
        #expect(answers.first?.0.contains("too short to summarize") == true)
        #expect(answers.last?.0.contains("% full") == true && answers.last?.0.contains("Not compacted") == true)
        await refused.close()
    }

    private static func longTurns() -> [FauxResponseStep] {
        ["First", "Second", "Third"].map { .message(fauxAssistantMessage("\($0): " + longReply)) }
    }

    private static func send(_ session: AgentSession, _ prompts: [String]) async throws {
        for prompt in prompts {
            try await session.prompt(prompt, messageID: UUID())
            await session.waitForIdle()
        }
    }

    private static func nextCompaction(from events: inout AsyncStream<SessionEventRecord>.Iterator) async -> AgentCompactionResult? {
        var started = false
        while let record = await events.next() {
            switch record.event {
            case .compactionStarted: started = true
            case let .compactionFinished(result) where started: return result
            default: continue
            }
        }
        return nil
    }
}
