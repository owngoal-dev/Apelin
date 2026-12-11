import Foundation
import KWWKAI

/// `apelin_web_fetch`: fetches one public http/https page as mobile with an ephemeral, cookieless session.
/// Refuses non-public hosts (`PublicHost`) on both the initial URL and every manual redirect hop.
struct WebFetch: Sendable {
    static let pageBytes = 32 * 1024
    static let maximumBodyBytes = 5 * 1024 * 1024
    static let maximumRedirects = 5
    static let timeoutSeconds = 30
    static let shared = WebFetch()

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = TimeInterval(Self.timeoutSeconds)
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Apelin",
            "Accept": "text/html, application/xhtml+xml, text/plain, text/markdown, application/json, application/xml;q=0.9, */*;q=0.5",
        ]
        session = URLSession(configuration: configuration, delegate: RedirectHold(), delegateQueue: nil)
    }

    func fetch(_ arguments: JSONValue) async throws -> WebPage {
        let url = try Self.target(arguments.requireString("url"))
        let offset = max(0, arguments.argInt("offset") ?? 0)
        let session = session
        do { return try await Deadline.within(.seconds(Self.timeoutSeconds)) { try await Self.load(url, offset: offset, session: session) } }
        catch is Deadline.Exceeded { throw ToolTimeoutError(message: "\(url.absoluteString) did not answer within \(Self.timeoutSeconds) seconds") }
    }

    static func target(_ address: String) throws -> URL {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address) else { throw ToolArgumentError("url does not read as an address: \(address)") }
        if let refusal = refusal(url) {
            throw ToolArgumentError("not fetched: \(refusal); apelin_web_fetch reads public http and https pages")
        }
        return withoutFragment(url)
    }

    private static func withoutFragment(_ url: URL) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false); c?.fragment = nil; return c?.url ?? url
    }

    private static func refusal(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return "\(url.absoluteString) is not an http or https address"
        }
        guard url.user == nil, url.password == nil else { return "the address carries a user name or password" }
        guard let host = url.host, !host.isEmpty else { return "\(url.absoluteString) names no host" }
        return PublicHost.refusal(host)
    }

    private static func load(_ start: URL, offset: Int, session: URLSession) async throws -> WebPage {
        var url = start
        for _ in 0 ... maximumRedirects {
            let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
            guard let response = response as? HTTPURLResponse else {
                bytes.task.cancel(); throw ToolDeniedError(message: "\(url.absoluteString) did not answer over HTTP")
            }
            guard (300 ... 399).contains(response.statusCode), response.statusCode != 304,
                  let location = response.value(forHTTPHeaderField: "Location")
            else { return try await read(bytes, response: response, url: url, offset: offset) }
            bytes.task.cancel()
            guard let next = URL(string: location, relativeTo: url)?.absoluteURL else {
                throw ToolDeniedError(message: "not followed: \(url.absoluteString) redirects to \(location), which does not read as an address")
            }
            if let refusal = refusal(next) {
                throw ToolDeniedError(message: "not followed: \(url.absoluteString) redirects to \(next.absoluteString), but \(refusal)")
            }
            url = withoutFragment(next)
        }
        throw ToolDeniedError(message: "not followed: \(start.absoluteString) redirects more than \(maximumRedirects) times")
    }

    private static func read(_ bytes: URLSession.AsyncBytes, response: HTTPURLResponse, url: URL, offset: Int) async throws -> WebPage {
        defer { bytes.task.cancel() }
        let header = response.value(forHTTPHeaderField: "Content-Type")
        let type = header.flatMap(mediaType)
        guard let kind = kind(of: type) else {
            let size = response.expectedContentLength >= 0
                ? ByteCountFormatter.string(fromByteCount: response.expectedContentLength, countStyle: .file) : "of unknown size"
            throw ToolDeniedError(message: "not read: \(url.absoluteString) is \(type ?? ""), \(size); apelin_web_fetch reads text, HTML, JSON and XML")
        }
        var body: [UInt8] = [], truncated = false
        body.reserveCapacity(Int(min(Int64(maximumBodyBytes), max(0, response.expectedContentLength))))
        for try await byte in bytes {
            guard body.count < maximumBodyBytes else { truncated = true; break }
            body.append(byte)
        }
        if kind == .unknown, body.prefix(8192).contains(0) {
            throw ToolDeniedError(message: "not read: \(url.absoluteString) is \(type ?? "of no stated type") and its body is not text")
        }
        let html = kind == .html
        let text = decode(body, charset: header.flatMap(charset), html: html)
        let page = html ? HTMLText(text, url: url) : nil
        return try slice(text: page?.text ?? text, offset: offset, url: url.absoluteString, status: response.statusCode, contentType: type, title: page?.title, truncated: truncated)
    }

    private static func slice(text: String, offset: Int, url: String, status: Int, contentType: String?, title: String?, truncated: Bool) throws -> WebPage {
        let utf8 = Array(text.utf8)
        guard offset == 0 || offset < utf8.count else {
            throw ToolArgumentError("offset \(offset) is past the end of the page's text, which is \(utf8.count) bytes")
        }
        var start = offset
        while start < utf8.count, utf8[start] & 0xC0 == 0x80 {
            start += 1
        }
        var end = min(start + pageBytes, utf8.count)
        if end < utf8.count {
            while end > start, utf8[end] & 0xC0 == 0x80 {
                end -= 1
            }
            if let newline = utf8[max(start, end - pageBytes / 8) ..< end].lastIndex(of: 0x0A) {
                end = newline + 1
            }
        }
        return WebPage(
            url: url, status: status, contentType: contentType, title: title,
            text: String(decoding: utf8[start ..< end], as: UTF8.self),
            offset: start, nextOffset: end < utf8.count ? end : nil,
            remainingBytes: utf8.count - end, truncated: truncated,
        )
    }

    private enum Kind { case html, text, unknown }
    private static let textTypes: Set = [
        "application/json", "application/xml", "application/javascript", "application/ecmascript",
        "application/x-javascript", "application/yaml", "application/x-yaml", "application/toml",
        "application/x-sh", "application/x-ndjson", "application/sql", "application/graphql",
    ]

    private static func kind(of type: String?) -> Kind? {
        guard let type, type != "application/octet-stream" else { return .unknown }
        if type == "text/html" || type == "application/xhtml+xml" {
            return .html
        }
        return (type.hasPrefix("text/") || type.hasSuffix("+json") || type.hasSuffix("+xml") || textTypes.contains(type)) ? .text : nil
    }

    private static func mediaType(_ header: String) -> String? {
        let type = header.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return type.isEmpty ? nil : type
    }

    static func charset(_ contentType: String) -> String? {
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { continue }
            let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            return value.isEmpty ? nil : value
        }
        return nil
    }

    static func decode(_ body: [UInt8], charset: String?, html: Bool) -> String {
        if let name = charset ?? (html ? HTMLText.declaredCharset(body) : nil),
           let encoding = encoding(named: name), encoding != .utf8,
           let text = String(bytes: body, encoding: encoding)
        {
            return text
        }
        var text = String(decoding: body, as: UTF8.self)
        if text.unicodeScalars.first == "\u{FEFF}" {
            text.unicodeScalars.removeFirst()
        }
        return text
    }

    private static func encoding(named name: String) -> String.Encoding? {
        let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        return encoding == kCFStringEncodingInvalidId ? nil : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
    }
}

/// Refuses automatic redirects so `WebFetch.load` checks each hop against `PublicHost`.
private final class RedirectHold: NSObject, URLSessionTaskDelegate, Sendable {
    @objc dynamic func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? {
        nil
    }
}

struct WebPage: Sendable, Hashable {
    var url: String
    var status: Int
    var contentType: String?
    var title: String?
    var text: String
    var offset: Int
    var nextOffset: Int?
    var remainingBytes: Int
    var truncated: Bool

    var answer: String {
        var lines = ["\(url) (HTTP \(status)\(contentType.map { ", \($0)" } ?? ""))"]
        if let title, !title.isEmpty {
            lines.append("Title: \(title)")
        }
        lines += ["", text.isEmpty && offset == 0 ? "(no text: a page that script draws has none here)" : text]
        if let nextOffset {
            lines.append("… \(remainingBytes) more bytes of text; continue with offset \(nextOffset)")
        }
        if truncated {
            lines.append("… the page is longer than \(WebFetch.maximumBodyBytes / (1024 * 1024)) MB and was cut there")
        }
        return lines.joined(separator: "\n")
    }
}

/// SSRF host filter for `apelin_web_fetch`: refuses local names and non-public IPv4/IPv6 literals
/// (including `inet_aton` forms like `127.1`/`2130706433` and IPv4-mapped/compatible/NAT64 IPv6).
enum PublicHost {
    static func refusal(_ host: String) -> String? {
        var name = host.lowercased()
        if name.hasSuffix(".") {
            name.removeLast()
        }
        if let address = ipv4(name) {
            return ipv4Refusal(address).map { "\(host) is \($0)" }
        }
        if let address = ipv6(name) {
            return ipv6Refusal(address).map { "\(host) is \($0)" }
        }
        if name == "localhost" || name.hasSuffix(".localhost") {
            return "\(host) is this device"
        }
        if !name.contains(".") || localSuffixes.contains(where: name.hasSuffix) {
            return "\(host) is a name on the local network"
        }
        return nil
    }

    private static let localSuffixes = [".local", ".internal", ".home.arpa"]
    private static let refusedIPv4: [(network: UInt32, bits: UInt32, what: String)] = [
        (0x0000_0000, 8, "this network's address"), (0x0A00_0000, 8, "a private network address"),
        (0x6440_0000, 10, "a shared (CGNAT) address"), (0x7F00_0000, 8, "this device (loopback)"),
        (0xA9FE_0000, 16, "a link-local address"), (0xAC10_0000, 12, "a private network address"),
        (0xC0A8_0000, 16, "a private network address"), (0xE000_0000, 4, "a multicast address"),
        (0xF000_0000, 4, "a reserved address"),
    ]

    private static func ipv4Refusal(_ address: UInt32) -> String? {
        refusedIPv4.first { address >> (32 - $0.bits) == $0.network >> (32 - $0.bits) }?.what
    }

    private static func ipv6Refusal(_ bytes: [UInt8]) -> String? {
        if bytes[0 ..< 15].allSatisfy({ $0 == 0 }), bytes[15] <= 1 {
            return bytes[15] == 1 ? "this device (loopback)" : "an unspecified address"
        }
        // ::a.b.c.d, ::ffff:a.b.c.d, and NAT64 64:ff9b::a.b.c.d embed an IPv4 address.
        let compatible = bytes[0 ..< 12].allSatisfy { $0 == 0 }
        let mapped = bytes[0 ..< 10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        let translated = bytes[0 ..< 12].elementsEqual([0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0])
        if compatible || mapped || translated {
            return ipv4Refusal(bytes[12 ..< 16].reduce(0) { $0 << 8 | UInt32($1) })
        }
        if bytes[0] == 0xFF {
            return "a multicast address"
        }
        if bytes[0] & 0xFE == 0xFC {
            return "a private network address"
        } // fc00::/7
        if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 {
            return "a link-local address"
        } // fe80::/10
        if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0xC0 {
            return "a site-local address"
        } // fec0::/10
        return nil
    }

    private static func ipv4(_ name: String) -> UInt32? {
        var address = in_addr()
        return inet_aton(name, &address) == 1 ? UInt32(bigEndian: address.s_addr) : nil
    }

    private static func ipv6(_ name: String) -> [UInt8]? {
        let literal = name.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        var address = in6_addr()
        return inet_pton(AF_INET6, literal, &address) == 1 ? withUnsafeBytes(of: address) { Array($0) } : nil
    }
}
