import Foundation

func require(_ condition: Bool, _ message: String = "", line: Int = #line) {
    guard condition else {
        FileHandle.standardError.write(Data("error: line \(line)\(message.isEmpty ? "" : ": \(message)")\n".utf8))
        exit(1)
    }
}

func expect<E: Error & Equatable>(_ expected: E, line: Int = #line, _ body: () async throws -> Void) async {
    do {
        try await body()
        require(false, "expected \(expected)", line: line)
    } catch let error as E {
        require(error == expected, "expected \(expected), got \(error)", line: line)
    } catch {
        require(false, "expected \(expected), got \(error)", line: line)
    }
}

struct Scratch {
    let root: URL
    func url(_ relative: String) -> URL {
        root.appendingPathComponent(relative)
    }

    func write(_ relative: String, _ text: String) throws {
        let target = url(relative)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: target)
    }

    func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    func visible(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
}

func withScratch(_ prefix: String, _ body: (Scratch) async throws -> Void) async throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try await body(Scratch(root: root))
}

/// Scripted GitHub stub shared by device-flow (FIFO queue) and skill-scanner (URL map) tests.
final class FakeGitHub: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(Int, String)]
    private var routes: [String: (status: Int, body: Data, headers: [String: String])] = [:]
    private(set) var requests: [URLRequest] = []
    private(set) var waits: [TimeInterval] = []

    init(_ scripted: [(Int, String)] = []) {
        queue = scripted
    }

    var asked: [String] {
        lock.withLock { requests.compactMap { $0.url?.absoluteString } }
    }

    var api: [String] {
        asked.filter { $0.hasPrefix("https://api.github.com/") }
    }

    func answer(_ url: String, _ body: Any, status: Int = 200, headers: [String: String] = [:]) {
        let data = (body as? String).map { Data($0.utf8) } ?? (try! JSONSerialization.data(withJSONObject: body))
        lock.withLock { routes[url] = (status, data, headers) }
    }

    func form(_ index: Int) -> [String: String] {
        let body = String(decoding: requests[index].httpBody ?? Data(), as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: body.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        })
    }

    var flow: GitHubDeviceFlow {
        GitHubDeviceFlow(
            exchange: { request in
                let (status, body) = self.lock.withLock {
                    self.requests.append(request)
                    precondition(!self.queue.isEmpty, "asked more than the script answers: \(request)")
                    return self.queue.removeFirst()
                }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            },
            wait: { seconds in self.lock.withLock { self.waits.append(seconds) } },
        )
    }

    var scanner: GitHubSkillScanner {
        GitHubSkillScanner { request in
            let url = request.url!.absoluteString
            let reply = self.lock.withLock { self.requests.append(request); return self.routes[url] }
            guard let reply else { require(false, "unscripted URL: \(url)"); fatalError() }
            if url.hasPrefix("https://api.github.com/") {
                require(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json", "API media type")
                require(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2026-03-10", "API version")
            }
            require(request.value(forHTTPHeaderField: "Authorization") == nil, "nothing is signed in")
            return (reply.body, HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!)
        }
    }
}
