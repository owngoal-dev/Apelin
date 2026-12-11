import Foundation
import KWWKAI
import Network

/// Loopback HTTP provider answering each request with its next scripted reply (repeating the last).
final class StandInProvider: @unchecked Sendable {
    enum Ending: Sendable { case close, hold }

    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body: String
        var ending: Ending = .close
        var delay: Double = 0
        static let silence = Reply(status: 0, body: "", ending: .hold)

        static func error(_ status: Int, _ body: String, headers: [String: String] = [:]) -> Reply {
            var reply = Reply(status: status, body: body)
            reply.headers.merge(headers) { _, new in new }
            return reply
        }

        static func stream(_ events: [String], ending: Ending = .close) -> Reply {
            Reply(status: 200, headers: ["Content-Type": "text/event-stream", "Cache-Control": "no-cache"], body: events.joined(), ending: ending)
        }

        static func completion(_ text: String) -> Reply {
            stream([chunk(text) + #"},"finish_reason":"stop"}]}"# + "\n\n", "data: [DONE]\n\n"])
        }

        static func partialCompletion(_ text: String, ending: Ending) -> Reply {
            stream([chunk(text) + "}}]}\n\n"], ending: ending)
        }

        private static func chunk(_ text: String) -> String {
            #"data: {"id":"x","choices":[{"index":0,"delta":{"content":"# + "\"\(text)\""
        }

        func after(_ seconds: Double) -> Reply {
            var r = self; r.delay = seconds; return r
        }
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var replies: [Reply]
    private var answered = 0
    private var open: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init?(_ replies: [Reply]) async {
        precondition(!replies.isEmpty)
        self.replies = replies
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        let (ports, ready) = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: if let p = listener.port {
                    ready.yield(p.rawValue)
                }; ready.finish()
            case .waiting, .failed, .cancelled: ready.finish()
            default: break
            }
        }
        var iterator = ports.makeAsyncIterator()
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: DispatchQueue(label: "stand-in-provider"))
        guard let port = await iterator.next() else { listener.cancel(); return nil }
        self.port = port
    }

    deinit { stop() }
    var baseURL: String {
        "http://127.0.0.1:\(port)"
    }

    var requests: Int {
        lock.withLock { answered }
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ defer { self.open = [] }; return self.open }) {
            connection.cancel()
        }
    }

    func model(api: String = "openai-completions") async -> Model {
        let scope = "stand-in-\(UUID().uuidString.prefix(8))"
        let provider: any APIProvider = switch api {
        case "anthropic-messages": AnthropicProvider(defaultAPIKey: "test-key")
        case "openai-responses": OpenAIResponsesProvider(webSocketClient: nil, defaultAPIKey: "test-key")
        case "google-generative-ai": GoogleGeminiProvider(defaultAPIKey: "test-key")
        default: OpenAICompletionsProvider(defaultAPIKey: "test-key")
        }
        await APIRegistry.shared.register(provider, scope: scope)
        return Model(id: "stand-in", api: api, provider: scope, baseURL: api == "openai-completions" ? baseURL + "/v1" : baseURL)
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { open.append(connection) }
        connection.start(queue: DispatchQueue(label: "stand-in-provider-connection"))
        read(connection, received: Data())
    }

    private func read(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, ended, error in
            guard let self else { return }
            let request = received + (data ?? Data())
            let more = {
                if ended || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection, received: request)
                }
            }
            guard let sep = request.range(of: Data("\r\n\r\n".utf8)) else { more(); return }
            let header = String(decoding: request[..<sep.lowerBound], as: UTF8.self)
            let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard request.count - sep.upperBound >= length else { more(); return }
            respond(connection)
        }
    }

    private func respond(_ connection: NWConnection) {
        let reply = lock.withLock { answered += 1; return replies.count > 1 ? replies.removeFirst() : replies[0] }
        guard reply.status != 0 else { return }
        if reply.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { Self.send(reply, on: connection) }
        } else {
            Self.send(reply, on: connection)
        }
    }

    private static func send(_ reply: Reply, on connection: NWConnection) {
        var head = "HTTP/1.1 \(reply.status) Stand-In\r\n"
        for (name, value) in reply.headers.sorted(by: { $0.key < $1.key }) {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        connection.send(content: Data((head + reply.body).utf8), completion: .contentProcessed { _ in
            if reply.ending == .close {
                connection.cancel()
            }
        })
    }
}
