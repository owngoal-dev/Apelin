@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Network
import Testing

@Suite("Provider models, key verification, and DeepSeek", .serialized, .timeLimit(.minutes(1)))
struct ProviderSignInTests {
    private static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
    private static func key(_ access: String = "key", extras: [String: KWWKAI.JSONValue] = [:]) -> OAuthCredentials {
        OAuthCredentials(access: access, refresh: "", expires: .max, extras: extras)
    }

    private static func resolve(_ cfg: ProviderConfiguration, _ storeID: String, _ creds: OAuthCredentials) async throws -> ResolvedProvider {
        try await ProviderResolver.resolve(cfg, credentials: DeliveredCredentialSource([storeID: creds]))
    }

    @Test
    func `provider models, discovery URLs, service tiers, host guards, limits, and API-key classification`() async throws {
        for (provider, plan) in [(AgentProvider.openCodeGo, OpenCodePlan.go), (.openCodeZen, .zen)] {
            #expect(ProviderModels.list(provider, credentials: Self.key()).contains(plan.defaultModel))
            let req = try #require(ProviderModels.modelRequest(provider, credentials: Self.key()))
            #expect(req.url?.absoluteString == plan.rootURL + "/v1/models" && req.value(forHTTPHeaderField: "Authorization") == "Bearer key")
            #expect(ProviderModels.modelRequest(provider, credentials: Self.key(extras: ["baseUrl": .string("https://example.com/v1")]))?.url?.absoluteString == plan.rootURL + "/v1/models")
            #expect(try AgentWorker.provider(.init(provider: provider)) == .stored(storeID: plan.id, model: nil))
        }

        let fwKey = Self.key("fw_test")
        let fwModels = ProviderModels.list(.fireworksNexus, credentials: fwKey)
        #expect(fwModels.contains(FireworksNexus.defaultModelId) && fwModels.count > 1 && fwModels.allSatisfy { !$0.hasSuffix("-spot") })
        #expect(ProviderModels.reasoningEfforts(.fireworksNexus, credentials: fwKey)[FireworksNexus.defaultModelId]?.contains(.high) == true)
        #expect(ProviderModels.modelRequest(.fireworksNexus, credentials: fwKey) == nil)
        #expect(try await ProviderModels.fetch(.fireworksNexus, credentials: fwKey) == fwModels)
        #expect(try AgentWorker.provider(.init(provider: .fireworksNexus)) == .stored(storeID: FireworksNexus.providerId, model: nil))
        let fwResolved = try await Self.resolve(.stored(storeID: FireworksNexus.providerId, model: nil), FireworksNexus.providerId, fwKey)
        #expect(fwResolved.model == FireworksNexus.auto && fwResolved.model.provider == FireworksNexus.providerId)
        #expect(try await fwResolved.authResolver?(fwResolved.model, nil)?.token == "fw_test")
        let fwLimits = await ProviderModels.automaticLimits(.fireworksNexus, credentials: fwKey, models: [FireworksNexus.defaultModelId])
        #expect(fwLimits[FireworksNexus.defaultModelId] == AgentModelLimits(contextWindow: FireworksNexus.auto.contextWindow, maxOutputTokens: FireworksNexus.auto.maxTokens, images: true))

        let dsKey = Self.key(), dsReq = try #require(ProviderModels.modelRequest(.deepSeek, credentials: dsKey))
        #expect(ProviderModels.list(.deepSeek, credentials: dsKey) == ["deepseek-flash", "deepseek-v4-pro"] && ProviderModels.reasoningEfforts(.deepSeek, credentials: dsKey)["deepseek-flash"]?.contains(.high) == true)
        #expect(dsReq.url?.absoluteString == "https://api.deepseek.com/models" && dsReq.value(forHTTPHeaderField: "Authorization") == "Bearer key")
        #expect(try AgentWorker.provider(.init(provider: .deepSeek)) == .stored(storeID: CredentialProviderID.deepSeek, model: nil))

        let dsAnthropic = Self.key("secret", extras: ["baseUrl": .string("https://api.deepseek.com/anthropic")])
        let efforts = ProviderModels.reasoningEfforts(.anthropic, credentials: dsAnthropic), discReq = try #require(ProviderModels.modelRequest(.anthropic, credentials: dsAnthropic))
        #expect(ProviderModels.list(.anthropic, credentials: dsAnthropic) == ["deepseek-flash", "deepseek-v4-pro"] && efforts["deepseek-v4-pro"]?.contains(.high) == true && efforts["custom-unknown"] == nil)
        #expect(discReq.url?.absoluteString == "https://api.deepseek.com/models" && discReq.value(forHTTPHeaderField: "Authorization") == "Bearer secret" && discReq.url?.query == nil)
        #expect(!ProviderModels.isDeepSeek(Self.key(extras: ["baseUrl": .string("https://api.deepseek.com.example.org/anthropic")])))

        let tiers = ProviderModels.serviceTiers(.openAICodex, credentials: Self.key("test")), oauth = OAuthCredentials(access: "session", refresh: "refresh", expires: 123_456)
        #expect(tiers["gpt-6.1-sol"] == [.priority, .ultrafast] && tiers["gpt-6-sol"] == [.priority] && ProviderModels.serviceTiers(.anthropic, credentials: dsAnthropic).isEmpty)
        #expect(ProviderModels.list(.openAICompatible, credentials: Self.key(extras: ["baseUrl": .string("https://example.invalid/v1"), "defaultModel": .string("custom-model")])) == ["custom-model"])
        #expect(!ProviderModels.usesAPIKey(.githubCopilot, credentials: oauth) && ProviderModels.usesAPIKey(.anthropic, credentials: oauth))

        for (base, expected) in [
            ("https://relay.example/v1/responses", "https://relay.example/v1/models"),
            ("https://relay.example/v1/responses/", "https://relay.example/v1/models"),
            ("https://relay.example/responses", "https://relay.example/v1/models"),
            ("https://relay.example/api/paas/v4/responses", "https://relay.example/api/paas/v4/models"),
            ("https://relay.example/my-responses", "https://relay.example/my-responses/models"),
            ("https://relay.example/v1", "https://relay.example/v1/models"),
            ("https://relay.example", "https://relay.example/v1/models"),
        ] {
            let req = try #require(ProviderModels.modelRequest(.openAICompatible, credentials: Self.key(extras: ["baseUrl": .string(base)])))
            #expect(req.url?.absoluteString == expected, "\(base)")
        }

        let relayed = await ProviderModels.automaticLimits(.openAICompatible, credentials: Self.key(extras: ["baseUrl": .string("https://relay.example/v1"), "defaultModel": .string("relay-model")]), models: ["relay-model", "other"])
        let dsLimits = await ProviderModels.automaticLimits(.openAICompatible, credentials: Self.key(extras: ["baseUrl": .string("https://api.deepseek.com"), "defaultModel": .string("deepseek-v4-pro")]), models: ["deepseek-v4-pro"])
        let claudeLimits = await ProviderModels.automaticLimits(.anthropic, credentials: Self.key(), models: ["unknown-claude"])
        #expect(relayed["relay-model"] == AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000, images: true) && relayed["other"] == relayed["relay-model"])
        #expect(dsLimits["deepseek-v4-pro"] == AgentModelLimits(contextWindow: 1_000_000, maxOutputTokens: OutputTokenPolicy.openAIMaximumOutputTokens, images: false))
        #expect(claudeLimits["unknown-claude"] == AgentModelLimits(contextWindow: 200_000, maxOutputTokens: 128_000, images: true))
    }

    @Test
    func `a browser sign-in lists its models with their limits, and live levels where the account has its own list`() async {
        let oauth = OAuthCredentials(access: "session", refresh: "refresh", expires: 0)
        let bundled = await ProviderModels.signInListing(.anthropicOAuth, credentials: oauth) { _, _ in nil }
        #expect(!bundled.models.isEmpty && bundled.models == ProviderModels.list(.anthropicOAuth, credentials: oauth) && bundled.reasoningEfforts == nil)
        #expect(bundled.models.allSatisfy { bundled.limits?[$0]?.images != nil && bundled.limits?[$0]?.contextWindow != nil })

        let live = await ProviderModels.signInListing(.workBuddyAI, credentials: oauth) { _, _ in [Self.liveReasoner, Self.liveReasoner, Self.livePlain] }
        #expect(live.models == ["deep-model", "minimax-m3"])
        #expect(live.reasoningEfforts == ["deep-model": [.off, .low, .high, .max], "minimax-m3": []])
        #expect(live.limits?["deep-model"]?.images == true && live.limits?["minimax-m3"]?.images == false)
    }

    private static let liveReasoner = Model(
        id: "deep-model", api: "openai-completions", provider: "workbuddy-ai", reasoning: true, input: [.text, .image],
        thinkingLevelMap: ["off": "none", "minimal": nil, "low": "low", "medium": nil, "high": "high", "xhigh": nil, "max": "max"],
    )
    private static let livePlain = Model(id: "minimax-m3", api: "openai-completions", provider: "workbuddy-ai")

    @Test
    func `a WorkBuddy session keeps the level its live list offers, and the bundled row when the list cannot be read`() async throws {
        let storeID = AgentProvider.workBuddyAI.storeID, credentials = DeliveredCredentialSource([storeID: Self.key("session")])
        let configuration = ProviderConfiguration.stored(storeID: storeID, model: "deep-model")
        let reads = LockedBox(0)
        let roster = WorkBuddyRoster { _, _ in
            reads.withValue { $0 += 1 }
            return [Self.liveReasoner]
        }
        for _ in 0 ..< 2 {
            let model = try await ProviderResolver.resolve(configuration, credentials: credentials, roster: roster).model
            #expect(clampThinkingLevel(model, .high) == .high && model.input.contains(.image))
        }
        #expect(reads.withValue { $0 } == 1 && roster.kept(for: storeID) == [Self.liveReasoner])

        let unread = WorkBuddyRoster { _, _ in throw URLError(.timedOut) }
        let bundled = try await ProviderResolver.resolve(configuration, credentials: credentials, roster: unread).model
        #expect(bundled.id == "deep-model" && clampThinkingLevel(bundled, .high) == .off && unread.kept(for: storeID) == nil)
    }

    @Test(arguments: [AgentProvider.openAICompatible, .openAICompatibleEndpoint(2), .deepSeek])
    func `key verification sends authenticated chat completion and rejects errors or empty answers without leaking secrets`(provider: AgentProvider) async throws {
        let answer = "data: {\"id\":\"test\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"OK\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        let empty = "data: {\"id\":\"test\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        for (status, body, succeeds) in [(200, answer, true), (200, empty, false), (401, "{\"error\":{\"message\":\"candidate-secret\"}}", false)] {
            let params = NWParameters.tcp; params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = try NWListener(using: params); defer { server.cancel() }
            let (ports, ready) = AsyncStream<UInt16>.makeStream()
            server.stateUpdateHandler = { state in
                switch state {
                case .ready: if let p = server.port {
                        ready.yield(p.rawValue)
                    }; ready.finish()
                case .waiting, .failed, .cancelled: ready.finish()
                default: break
                }
            }
            server.newConnectionHandler = { conn in conn.start(queue: DispatchQueue(label: "verify-conn")); Self.respond(conn, status: status, body: body) }
            server.start(queue: DispatchQueue(label: "verify-listener"))
            let port = try #require(await ports.first { _ in true })
            let creds = Self.key("candidate-secret", extras: ["baseUrl": .string("http://127.0.0.1:\(port)/v1"), "defaultModel": .string("verification-model")])
            if succeeds {
                try await ProviderKeyVerification.verify(provider, creds)
            } else {
                do { try await ProviderKeyVerification.verify(provider, creds); Issue.record("verification accepted error/empty") }
                catch let error as ApelinError { #expect(error.code == .unavailable && !error.message.contains("candidate-secret")) }
            }
        }
    }

    private static func respond(_ conn: NWConnection, status: Int, body: String, received: Data = Data()) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, ended, error in
            let req = received + (data ?? Data())
            let sep = req.range(of: Data("\r\n\r\n".utf8))
            let header = sep.map { String(decoding: req[..<$0.lowerBound], as: UTF8.self) } ?? ""
            let len = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard let sep, req.count - sep.upperBound >= len else {
                if ended || error != nil {
                    conn.cancel()
                } else {
                    respond(conn, status: status, body: body, received: req)
                }
                return
            }
            #expect(header.hasPrefix("POST /v1/chat/completions HTTP/1.1") && header.lowercased().contains("authorization: bearer candidate-secret"))
            let payload = try? JSONSerialization.jsonObject(with: Data(req[sep.upperBound...])) as? [String: Any]
            #expect(payload?["model"] as? String == "verification-model" && payload?["stream"] as? Bool == true)
            let resp = "HTTP/1.1 \(status) Test\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    @Test
    func `DeepSeek isolates credentials, maps Flash and Pro capabilities, and leaves unknown or unrelated endpoints plain`() async throws {
        let source = DeliveredCredentialSource([CredentialProviderID.openAICompatible: Self.key("other-key")]), config = ProviderConfiguration.stored(storeID: CredentialProviderID.deepSeek, model: nil)
        await #expect(throws: ProviderResolutionError.missingCredentials(CredentialProviderID.deepSeek)) { _ = try await ProviderResolver.resolve(config, credentials: source) }
        let dsKey = Self.key("deepseek-key"); await source.store(dsKey, for: CredentialProviderID.deepSeek)
        let resolved = try await ProviderResolver.resolve(config, credentials: source)
        #expect(resolved.credentials == dsKey && resolved.model == ModelsCatalog.model(provider: "deepseek", id: "deepseek-flash") && resolved.model.input.contains(.image) && resolved.model.reasoning && resolved.model.compat?.thinkingFormat == "deepseek")

        let flashMap = ModelsCatalog.model(provider: "deepseek", id: "deepseek-flash")?.thinkingLevelMap
        for id in ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp"] {
            let base = "https://api.deepseek.com/v1", flash = try await Self.resolve(.openAICompatible(model: id), CredentialProviderID.openAICompatible, Self.key(extras: ["baseUrl": .string(base)]))
            #expect(flash.model.id == id && flash.model.provider == "openai-compatible" && flash.model.baseURL == base && flash.model.input == [.text, .image] && flash.model.thinkingLevelMap == flashMap)
        }
        let pro = try await Self.resolve(.openAICompatible(model: "deepseek-v4-pro"), CredentialProviderID.openAICompatible, Self.key(extras: ["baseUrl": .string("https://api.deepseek.com")]))
        #expect(pro.model.input == [.text] && pro.model.compat?.thinkingFormat == "deepseek" && pro.model.baseURL == "https://api.deepseek.com")
        let unknown = try await Self.resolve(.stored(storeID: CredentialProviderID.deepSeek, model: "unknown-model"), CredentialProviderID.deepSeek, Self.key())
        #expect(unknown.model.input == [.text] && !unknown.model.reasoning && unknown.model.compat == nil && unknown.model.thinkingLevelMap == nil)

        for (base, id) in [("https://api.deepseek.com", "unknown-model"), ("https://api.deepseek.com.example.org/v1", "deepseek-flash"), ("https://example.org/v1", "deepseek-flash")] {
            for imageInput in [nil as Bool?, false] {
                var extras: [String: KWWKAI.JSONValue] = ["baseUrl": .string(base)]
                if let imageInput {
                    extras["imageInput"] = .bool(imageInput)
                }
                let got = try await Self.resolve(.openAICompatible(model: id), CredentialProviderID.openAICompatible, Self.key(extras: extras))
                #expect(got.model.input == (imageInput == false ? [.text] : [.text, .image]) && !got.model.reasoning && got.model.compat?.thinkingFormat == nil && got.model.thinkingLevelMap == nil && got.model.baseURL == base)
            }
        }
    }

    @Test(arguments: [CredentialProviderID.deepSeek, CredentialProviderID.openAICompatible])
    func `DeepSeek user and tool images reach Chat Completions after resolution`(storeID: String) async throws {
        let resolved = try await Self.resolve(.stored(storeID: storeID, model: "deepseek-flash"), storeID, Self.key(extras: ["baseUrl": .string("https://api.deepseek.com")]))
        let image = ImageContent(data: Self.png, mimeType: "image/png")
        let context = Context(messages: [
            .user(UserMessage(content: [.text(TextContent(text: "Read these screenshots.")), .image(image), .image(image)])),
            .assistant(fauxAssistantMessage(blocks: [fauxToolCall(name: "capture", arguments: [:], id: "capture-1")], stopReason: .toolUse)),
            .toolResult(ToolResultMessage(toolCallId: "capture-1", toolName: "capture", content: [.image(image)])),
            .user(UserMessage(text: "Compare them.")),
        ])
        let client = ImageRequestCapture(), auth = try #require(try await resolved.authResolver?(resolved.model, nil))
        let stream = OpenAICompletionsProvider(client: client, defaultAPIKey: "another-account-key").stream(model: resolved.model, context: context, options: StreamOptions(maxTokens: 32, resolvedAuth: auth, verbose: false))
        for await _ in stream {}
        let stop = await stream.result().stopReason, req = try #require(await client.request), data = try #require(req.body), root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let images = try (#require(root["messages"] as? [[String: Any]])).flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "image_url" }
        #expect(stop == .stop && req.url.absoluteString == "https://api.deepseek.com/v1/chat/completions" && req.headers["Authorization"] == "Bearer key")
        #expect(images.count == 3 && images.allSatisfy { ($0["image_url"] as? [String: String])?["url"] == "data:image/png;base64," + Self.png })
        #expect(!String(decoding: data, as: UTF8.self).contains("image omitted") && root["model"] as? String == "deepseek-flash")
    }

    @Test
    func `Responses URL builder handles bare host, versioned paths, and explicit responses endpoints`() throws {
        let fallback = try #require(URL(string: "https://api.openai.com"))
        let cases: [(String, String)] = [
            ("", "https://api.openai.com/v1/responses"),
            ("https://api.openai.com", "https://api.openai.com/v1/responses"),
            ("https://api.openai.com/", "https://api.openai.com/v1/responses"),
            ("https://api.openai.com/v1", "https://api.openai.com/v1/responses"),
            ("https://api.openai.com/v1/", "https://api.openai.com/v1/responses"),
            ("https://open.bigmodel.cn/api/paas/v4", "https://open.bigmodel.cn/api/paas/v4/responses"),
            ("https://open.bigmodel.cn/api/paas/v4/", "https://open.bigmodel.cn/api/paas/v4/responses"),
            ("https://relay.example.com/proxy", "https://relay.example.com/proxy/v1/responses"),
            ("https://relay.example.com/v1/responses", "https://relay.example.com/v1/responses"),
            ("https://relay.example.com/v1/responses/", "https://relay.example.com/v1/responses"),
            ("https://relay.example.com/responses", "https://relay.example.com/responses"),
            ("https://relay.example.com/my-responses", "https://relay.example.com/my-responses/v1/responses"),
        ]
        for (base, expected) in cases {
            #expect(ProviderRegistration.responsesURL(baseURL: base, fallback: fallback).absoluteString == expected, "\(base)")
        }
    }

    @Test(arguments: [AgentProvider.openAICompatible, .openAICompatibleEndpoint(2)])
    func `Responses API key verification posts to v1 responses and rejects errors or empty answers without leaking secrets`(provider: AgentProvider) async throws {
        let answer = """
        data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}

        data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}

        data: {"type":"response.content_part.added","output_index":0,"content_index":0,"part":{"type":"output_text","text":""}}

        data: {"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"OK"}

        data: {"type":"response.content_part.done","output_index":0,"content_index":0,"part":{"type":"output_text","text":"OK"}}

        data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message"}}

        data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":5,"output_tokens":1}}}

        """
        let empty = """
        data: {"type":"response.created","response":{"id":"resp_2","status":"in_progress"}}

        data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","usage":{"input_tokens":5,"output_tokens":0}}}

        """
        for (status, body, succeeds) in [(200, answer, true), (200, empty, false), (401, "{\"error\":{\"message\":\"candidate-secret\"}}", false)] {
            let params = NWParameters.tcp; params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = try NWListener(using: params); defer { server.cancel() }
            let (ports, ready) = AsyncStream<UInt16>.makeStream()
            server.stateUpdateHandler = { state in
                switch state {
                case .ready: if let p = server.port {
                        ready.yield(p.rawValue)
                    }; ready.finish()
                case .waiting, .failed, .cancelled: ready.finish()
                default: break
                }
            }
            server.newConnectionHandler = { conn in conn.start(queue: DispatchQueue(label: "verify-responses-conn")); Self.respondResponses(conn, status: status, body: body) }
            server.start(queue: DispatchQueue(label: "verify-responses-listener"))
            let port = try #require(await ports.first { _ in true })
            let creds = Self.key("candidate-secret", extras: [
                "baseUrl": .string("http://127.0.0.1:\(port)/v1"),
                "defaultModel": .string("verification-model"),
                "apiFormat": .string(AgentOpenAICompatibleAPI.responses.rawValue),
            ])
            if succeeds {
                try await ProviderKeyVerification.verify(provider, creds)
            } else {
                do { try await ProviderKeyVerification.verify(provider, creds); Issue.record("verification accepted error/empty") }
                catch let error as ApelinError { #expect(error.code == .unavailable && !error.message.contains("candidate-secret")) }
            }
        }
    }

    private static func respondResponses(_ conn: NWConnection, status: Int, body: String, received: Data = Data()) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, ended, error in
            let req = received + (data ?? Data())
            let sep = req.range(of: Data("\r\n\r\n".utf8))
            let header = sep.map { String(decoding: req[..<$0.lowerBound], as: UTF8.self) } ?? ""
            let len = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard let sep, req.count - sep.upperBound >= len else {
                if ended || error != nil {
                    conn.cancel()
                } else {
                    respondResponses(conn, status: status, body: body, received: req)
                }
                return
            }
            #expect(header.hasPrefix("POST /v1/responses HTTP/1.1") && header.lowercased().contains("authorization: bearer candidate-secret"))
            let payload = try? JSONSerialization.jsonObject(with: Data(req[sep.upperBound...])) as? [String: Any]
            #expect(payload?["model"] as? String == "verification-model" && payload?["stream"] as? Bool == true && payload?["input"] != nil)
            let resp = "HTTP/1.1 \(status) Test\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    @Test
    func `Responses API supports multi-turn tool calls, disables WebSocket, and isolates concurrent Completions and Responses endpoints`() async throws {
        let completionsStoreID = CredentialProviderID.openAICompatible
        let responsesStoreID = CredentialProviderID.openAICompatibleEndpoint(2)
        let source = DeliveredCredentialSource([
            completionsStoreID: Self.key("completions-secret", extras: [
                "baseUrl": .string("https://completions.example/v1"),
                "defaultModel": .string("chat-model"),
            ]),
            responsesStoreID: Self.key("responses-secret", extras: [
                "baseUrl": .string("https://responses.example/api/paas/v4"),
                "defaultModel": .string("resp-model"),
                "apiFormat": .string(AgentOpenAICompatibleAPI.responses.rawValue),
                "reasoning": .bool(true),
                "contextWindow": .int(200_000),
                "maxTokens": .int(64000),
            ]),
        ])
        let manager = OAuthManager(source: source)
        let completions = try #require(try await ProviderRegistration.resolve(storeID: completionsStoreID, manager: manager))
        let responses = try #require(try await ProviderRegistration.resolve(storeID: responsesStoreID, manager: manager))

        #expect(completions.model.api == "openai-completions" && completions.model.provider == CredentialProviderID.openAICompatible)
        #expect(responses.model.api == "openai-responses" && responses.model.provider == CredentialProviderID.openAICompatible)
        #expect(responses.model.reasoning && responses.model.contextWindow == 200_000 && responses.model.maxTokens == 64000 && responses.model.input == [.text, .image])

        let completionsToken = try await completions.authResolver?(completions.model, nil)?.token
        let responsesToken = try await responses.authResolver?(responses.model, nil)?.token
        #expect(completionsToken == "completions-secret" && responsesToken == "responses-secret")

        let registeredCompletions = await APIRegistry.shared.provider(scope: CredentialProviderID.openAICompatible, api: "openai-completions")
        let registeredResponses = try #require(await APIRegistry.shared.provider(scope: CredentialProviderID.openAICompatible, api: "openai-responses") as? OpenAIResponsesProvider)
        #expect(registeredCompletions != nil && registeredResponses.webSocketClient == nil)

        // Verify multi-turn tool call + tool result + follow-up encoding over OpenAIResponsesProvider.
        let responsesSSE = """
        data: {"type":"response.created","response":{"id":"resp_t","status":"in_progress"}}

        data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_t","role":"assistant","content":[]}}

        data: {"type":"response.content_part.added","output_index":0,"content_index":0,"part":{"type":"output_text","text":""}}

        data: {"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"Done"}

        data: {"type":"response.content_part.done","output_index":0,"content_index":0,"part":{"type":"output_text","text":"Done"}}

        data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message"}}

        data: {"type":"response.completed","response":{"id":"resp_t","status":"completed","usage":{"input_tokens":10,"output_tokens":2}}}

        """
        let client = ImageRequestCapture(reply: responsesSSE)
        let provider = OpenAIResponsesProvider(
            api: "openai-responses",
            client: client,
            webSocketClient: nil,
            defaultAPIKey: "wrong-key",
            urlBuilder: { model, _, fallback in
                ProviderRegistration.responsesURL(baseURL: model.baseURL, fallback: fallback)
            },
        )
        let assistant = AssistantMessage(
            content: [.toolCall(ToolCall(id: "call_1", name: "calc", arguments: .object(["a": .int(1)])))],
            api: "openai-responses",
            provider: CredentialProviderID.openAICompatible,
            model: responses.model.id,
            stopReason: .toolUse,
        )
        let context = Context(messages: [
            .user(UserMessage(text: "Compute 1 + 1.")),
            .assistant(assistant),
            .toolResult(ToolResultMessage(toolCallId: "call_1", toolName: "calc", content: [.text(TextContent(text: "2"))])),
            .user(UserMessage(text: "Confirm the result.")),
        ])
        let auth = try #require(try await responses.authResolver?(responses.model, nil))
        let stream = provider.stream(model: responses.model, context: context, options: StreamOptions(maxTokens: 32, resolvedAuth: auth, verbose: false))
        for await _ in stream {}
        let result = await stream.result()
        let req = try #require(await client.request), data = try #require(req.body)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let input = try #require(root["input"] as? [[String: Any]])
        #expect(result.stopReason == .stop && req.url.absoluteString == "https://responses.example/api/paas/v4/responses" && req.headers["Authorization"] == "Bearer responses-secret")
        #expect(root["model"] as? String == "resp-model")
        #expect(input.contains { $0["type"] as? String == "function_call" && $0["call_id"] as? String == "call_1" })
        #expect(input.contains { $0["type"] as? String == "function_call_output" && $0["call_id"] as? String == "call_1" })
    }
}

private actor ImageRequestCapture: HTTPClient {
    struct Request: Sendable { var url: URL; var headers: [String: String]; var body: Data? }
    let reply: String
    var request: Request?
    init(reply: String = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"OK\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n") {
        self.reply = reply
    }

    func stream(url: URL, method: String, headers: [String: String], body: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        #expect(method == "POST"); request = Request(url: url, headers: headers, body: body)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["content-type": "text/event-stream"]))
        return (response, AsyncThrowingStream { $0.yield(Data(reply.utf8)); $0.finish() })
    }
}
