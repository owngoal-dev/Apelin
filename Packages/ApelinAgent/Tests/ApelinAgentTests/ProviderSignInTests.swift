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

        let relayed = await ProviderModels.automaticLimits(.openAICompatible, credentials: Self.key(extras: ["baseUrl": .string("https://relay.example/v1"), "defaultModel": .string("relay-model")]), models: ["relay-model", "other"])
        let dsLimits = await ProviderModels.automaticLimits(.openAICompatible, credentials: Self.key(extras: ["baseUrl": .string("https://api.deepseek.com"), "defaultModel": .string("deepseek-v4-pro")]), models: ["deepseek-v4-pro"])
        let claudeLimits = await ProviderModels.automaticLimits(.anthropic, credentials: Self.key(), models: ["unknown-claude"])
        #expect(relayed["relay-model"] == AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000) && relayed["other"] == AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000))
        #expect(dsLimits["deepseek-v4-pro"] == AgentModelLimits(contextWindow: 1_000_000, maxOutputTokens: OutputTokenPolicy.openAIMaximumOutputTokens))
        #expect(claudeLimits["unknown-claude"] == AgentModelLimits(contextWindow: 200_000, maxOutputTokens: 128_000))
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
}

private actor ImageRequestCapture: HTTPClient {
    struct Request: Sendable { var url: URL; var headers: [String: String]; var body: Data? }
    var request: Request?
    func stream(url: URL, method: String, headers: [String: String], body: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        #expect(method == "POST"); request = Request(url: url, headers: headers, body: body)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["content-type": "text/event-stream"]))
        let reply = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"OK\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        return (response, AsyncThrowingStream { $0.yield(Data(reply.utf8)); $0.finish() })
    }
}
