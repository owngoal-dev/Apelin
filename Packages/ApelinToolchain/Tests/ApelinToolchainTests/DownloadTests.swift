@testable import ApelinToolchain
import Foundation
import Testing

@Suite(.serialized) struct DownloadTests {
    private func withSession(_ body: (URL, URLSession) async throws -> Void) async throws {
        try await withTempDir { root in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RangeFixture.self]
            let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
            try await body(root, session)
        }
    }

    private func source(size: Int64) throws -> ToolchainSource {
        try ToolchainSource(productID: "fixture", version: "27.0", url: #require(URL(string: "https://ranges.invalid/CLTools_Executables.pkg")), size: size)
    }

    @Test func `resumes verified prefix restarts corruption and enforces range invariants`() async throws {
        try await withSession { root, session in
            let small = Data((0 ..< 128).map(UInt8.init)), smallSrc = try source(size: 128)
            RangeFixture.body = small; RangeFixture.mode = .normal
            for corrupt in [false, true] {
                let prefix = Data(small.prefix(8))
                try (corrupt ? Data(repeating: 255, count: 8) : prefix).write(to: root.appendingPathComponent("source.pkg"))
                try writeJSON(ResumableDownload.Receipt(source: smallSrc, validator: "fixture-v1", bytes: 8, prefixSHA256: sha256(prefix)), to: root.appendingPathComponent("download.json"))
                RangeFixture.expectedFirstStart = corrupt ? 0 : 8
                let file = try await ResumableDownload.run(smallSrc, in: root, progress: { _ in }, session: session)
                let receipt = try JSONDecoder().decode(ResumableDownload.Receipt.self, from: Data(contentsOf: root.appendingPathComponent("download.json")))
                #expect(try Data(contentsOf: file) == small && receipt.bytes == 128 && receipt.prefixSHA256 == sha256(small))
            }

            let body = Data((0 ..< 1000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }), src = try source(size: Int64(body.count))
            RangeFixture.body = body; RangeFixture.expectedFirstStart = nil; RangeFixture.missingIfRange = 0
            for mode in [RangeFixture.Mode.normal, .changeValidator, .fullAnswer, .throttled] {
                RangeFixture.mode = mode
                try? FileManager.default.removeItem(at: root.appendingPathComponent("download.json"))
                let run = { try await ResumableDownload.run(src, in: root, progress: { _ in }, session: session, rangeBytes: 64, parallelRanges: 4) }
                if mode == .normal {
                    let file = try await run()
                    let r = try JSONDecoder().decode(ResumableDownload.Receipt.self, from: Data(contentsOf: root.appendingPathComponent("download.json")))
                    #expect(try Data(contentsOf: file) == body && r.bytes == Int64(body.count) && r.prefixSHA256 == sha256(body) && RangeFixture.missingIfRange == 0)
                } else {
                    await #expect(throws: (any Error).self) { _ = try await run() }
                    if mode == .throttled {
                        let r = try JSONDecoder().decode(ResumableDownload.Receipt.self, from: Data(contentsOf: root.appendingPathComponent("download.json")))
                        #expect(r.bytes == 256 && r.prefixSHA256 == sha256(body.prefix(256)))
                    }
                }
            }

            try? FileManager.default.removeItem(at: root.appendingPathComponent("download.json"))
            RangeFixture.body = Data(repeating: 1, count: 256); RangeFixture.mode = .overlong
            await #expect(throws: (any Error).self) {
                _ = try await ResumableDownload.run(source(size: 256), in: root, progress: { _ in }, session: session, rangeBytes: 64, parallelRanges: 2)
            }
        }
    }
}

private final class RangeFixture: URLProtocol, @unchecked Sendable {
    enum Mode { case normal, changeValidator, fullAnswer, overlong, throttled }
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var mode = Mode.normal
    nonisolated(unsafe) static var missingIfRange = 0
    nonisolated(unsafe) static var expectedFirstStart: Int?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "ranges.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = Self.body
        guard let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }, start = bounds[0], end = bounds[1]
        if let expected = Self.expectedFirstStart, start != expected || (start > 0 && request.value(forHTTPHeaderField: "If-Range") != "fixture-v1") {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        if start > 0, request.value(forHTTPHeaderField: "If-Range") == nil {
            Self.missingIfRange += 1
        }
        let tag = Self.mode == .changeValidator && start >= 256 ? "fixture-v2" : "fixture-v1"
        let (status, headers, payload): (Int, [String: String], Data?) =
            Self.mode == .fullAnswer && start > 0 ? (200, ["ETag": tag], body)
                : Self.mode == .throttled && start >= 256 ? (429, [:], nil)
                : (206, ["Content-Range": "bytes \(start)-\(end)/\(body.count)", "ETag": tag], Self.mode == .overlong ? body : body.subdata(in: start ..< end + 1))
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if let payload {
            client?.urlProtocol(self, didLoad: payload)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
