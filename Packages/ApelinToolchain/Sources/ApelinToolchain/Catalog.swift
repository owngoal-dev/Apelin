import CryptoKit
import Foundation

/// Apple's software update catalogue. Its `Digest` is the SHA-1 of a package's compressed xar table of contents, which in turn
/// names the payload's checksum; xar's RSA chain is not checked, so the catalogue's authenticity rests on HTTPS.
public struct ToolchainCatalog: Sendable {
    public static let appleCatalog = URL(string: "https://swscan.apple.com/content/catalogs/others/index-27-26-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog")!
    public let url: URL
    public init(url: URL = Self.appleCatalog) {
        self.url = url
    }

    public func list() async throws -> [ToolchainSource] {
        let data = try await Self.fetchData(url, maxBytes: 64 * 1024 * 1024, failure: "Unable to read the software update catalog. Try again.")
        let (sources, products) = try Self.parse(data)
        let distributions: [(Int, URL)] = try sources.enumerated().compactMap { index, source in
            guard let dists = products[source.productID]?["Distributions"] as? [String: String],
                  let address = dists["English"], var parts = URLComponents(string: address),
                  parts.host?.hasSuffix(".apple.com") == true else { return nil }
            parts.scheme = "https"
            guard let url = parts.url else { throw ToolchainFailure("Invalid distribution URL") }
            return (index, url)
        }
        let versions = try await withThrowingTaskGroup(of: (Int, String?).self) { group in
            for (index, url) in distributions {
                group.addTask { try await (index, Self.distributionVersion(url)) }
            }
            var map: [Int: String] = [:]
            for try await (index, version) in group {
                map[index] = version
            }
            return map
        }
        return try CommandLineToolsSupport.catalog(adding: sources.enumerated().map { index, s in
            try Task.checkCancellation()
            return ToolchainSource(
                productID: s.productID, version: versions[index] ?? s.version, url: s.url, size: s.size,
                upstreamDigest: s.upstreamDigest, upstreamDigestAlgorithm: s.upstreamDigestAlgorithm,
            )
        })
    }

    private static func fetchData(_ url: URL, maxBytes: Int, failure: String) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= maxBytes else { throw ToolchainFailure(failure) }
        return data
    }

    static func distributionVersion(_ url: URL) async throws -> String? {
        let metadata = try await fetchData(url, maxBytes: 2 * 1024 * 1024 - 1, failure: "Unable to read the Command Line Tools details from Apple. Try again.")
        let text = String(decoding: metadata, as: UTF8.self)
        let pattern = #"(?:Command Line Tools (?:for Xcode )?|\"SU_VERS\"\s*=\s*\")([0-9]+(?:\.[0-9]+)*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func parse(_ data: Data) throws -> (sources: [ToolchainSource], products: [String: [String: Any]]) {
        guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let products = root["Products"] as? [String: [String: Any]]
        else { throw ToolchainFailure("The software update catalog is in an unsupported format.") }
        var results: [ToolchainSource] = []
        for (id, product) in products {
            for package in product["Packages"] as? [[String: Any]] ?? [] {
                guard let text = package["URL"] as? String, var parts = URLComponents(string: text),
                      parts.path.hasSuffix("/CLTools_Executables.pkg"), let size = package["Size"] as? NSNumber
                else { continue }
                parts.scheme = "https"
                guard let url = parts.url, url.host?.hasSuffix(".apple.com") == true else { continue }
                let meta = product["ExtendedMetaInfo"] as? [String: Any] ?? [:]
                let version = meta["ProductVersion"] as? String ?? meta["Version"] as? String ?? CommandLineToolsSupport.unknownVersion
                let digest = (package["Digest"] as? String) ?? (package["Digest"] as? Data).map { hex($0) }
                results.append(.init(
                    productID: id, version: version, url: url, size: size.int64Value,
                    upstreamDigest: digest, upstreamDigestAlgorithm: digest == nil ? nil : "xar-toc-sha1",
                ))
            }
        }
        return (results.sorted { $0.productID > $1.productID }, products)
    }
}

enum ResumableDownload {
    struct Receipt: Codable { let source: ToolchainSource; let validator: String?; let bytes: Int64; let prefixSHA256: String }
    static let parallelRanges = 4, rangeBytes: Int64 = 8 * 1024 * 1024

    static func run(
        _ source: ToolchainSource, in staging: URL, progress: ToolchainProgressHandler,
        session: URLSession = .shared, rangeBytes: Int64 = Self.rangeBytes, parallelRanges: Int = Self.parallelRanges,
    ) async throws -> URL {
        guard source.url.scheme == "https", source.size > 0, source.size <= 8 * 1024 * 1024 * 1024 else {
            throw ToolchainFailure("The download details for this toolchain are invalid. Choose another toolchain.")
        }
        let file = staging.appendingPathComponent("source.pkg"), record = staging.appendingPathComponent("download.json")
        var offset: Int64 = 0, validator: String?, prefixHash = SHA256()
        if let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(contentsOf: record)),
           receipt.source == source,
           (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value == receipt.bytes
        {
            prefixHash = try hashFile(file)
            if hex(prefixHash.finalize()) == receipt.prefixSHA256 {
                offset = receipt.bytes; validator = receipt.validator
            }
        }
        if offset == 0 {
            prefixHash = SHA256(); try Data().write(to: file, options: .atomic)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }

        // Bounded parallel range fetches written and checkpointed in order so receipt always names a verified prefix.
        while offset < source.size {
            try Task.checkCancellation()
            let width = validator == nil ? 1 : parallelRanges
            var ranges: [(Int64, Int64)] = [], next = offset
            while ranges.count < width, next < source.size {
                let end = min(next + rangeBytes, source.size) - 1
                ranges.append((next, end)); next = end + 1
            }
            let known = validator
            let parts = try await withThrowingTaskGroup(of: (Int, Data, HTTPURLResponse).self) { group in
                for (index, range) in ranges.enumerated() {
                    group.addTask {
                        let (data, response) = try await fetch(source.url, from: range.0, to: range.1, validator: range.0 > 0 ? known : nil, session: session)
                        return (index, data, response)
                    }
                }
                var parts = [(Data, HTTPURLResponse)?](repeating: nil, count: ranges.count)
                for try await (index, data, response) in group {
                    parts[index] = (data, response)
                }
                return parts.map { $0! }
            }
            for ((start, end), (data, response)) in zip(ranges, parts) {
                let newValidator = response.value(forHTTPHeaderField: "ETag") ?? response.value(forHTTPHeaderField: "Last-Modified")
                // Only 200 or mismatched validator means the package changed; 429/403 keep the verified prefix.
                if start > 0, response.statusCode == 200 || (response.statusCode == 206 && newValidator != validator) {
                    try handle.truncate(atOffset: 0); try? FileManager.default.removeItem(at: record)
                    throw ToolchainFailure("The package changed on the server. Try again to download the new version.")
                }
                guard ![403, 404].contains(response.statusCode) else {
                    throw ToolchainFailure("Apple's download server refused this package (HTTP \(response.statusCode)). Try again; if it keeps refusing, Apple no longer serves this release, so pick another.")
                }
                guard response.statusCode == 206,
                      response.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(source.size)",
                      data.count == end - start + 1
                else { throw ToolchainFailure("The download server sent an unexpected response. Try again.") }
                try handle.seek(toOffset: UInt64(start)); try handle.write(contentsOf: data); try handle.synchronize()
                prefixHash.update(data: data); offset = end + 1; validator = newValidator
                try writeJSON(Receipt(source: source, validator: validator, bytes: offset, prefixSHA256: hex(prefixHash.finalize())), to: record)
            }
            progress(.init(stage: .downloading, completedBytes: offset, totalBytes: source.size, detail: source.productID))
        }
        if let digest = source.upstreamDigest {
            guard source.upstreamDigestAlgorithm == "xar-toc-sha1" else { throw ToolchainFailure("Unsupported upstream digest algorithm") }
            let (_, packed, _) = try PackageArchive.readXarTOC(BinaryReader(file), checkVersion: false)
            guard hex(Insecure.SHA1.hash(data: packed)) == digest.lowercased() else {
                try handle.truncate(atOffset: 0); try? FileManager.default.removeItem(at: record)
                throw ToolchainFailure("The downloaded package failed its integrity check. Try again to start a fresh download.")
            }
        }
        return file
    }

    static func fetch(_ url: URL, from start: Int64, to end: Int64, validator: String?, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let validator {
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        }
        for attempt in 0 ..< 4 {
            do {
                let (data, response) = try await RangeReceiver(expected: Int(end - start + 1)).run(request, session: session)
                guard let http = response as? HTTPURLResponse else { throw ToolchainFailure("The download server sent an invalid response. Try again.") }
                guard http.statusCode < 500 else { throw ToolchainFailure("Apple's download service is unavailable. Try again later.") }
                return (http.statusCode == 206 ? data : Data(), http)
            } catch {
                try Task.checkCancellation()
                guard attempt < 3 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
            }
        }
        throw ToolchainFailure("The package download failed. Try again.")
    }
}

/// Collects one range chunk-by-chunk and cancels immediately if the body exceeds `expected`.
private final class RangeReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let expected: Int
    private let lock = NSLock()
    private var data = Data()
    @objc private dynamic var response: URLResponse?
    @objc private dynamic var overrun = false, rejected = false
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var outcome: Result<(Data, URLResponse), Error>?

    init(expected: Int) {
        self.expected = expected; data.reserveCapacity(expected)
    }

    func run(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request); task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let outcome = lock.withLock {
                    if self.outcome == nil {
                        self.continuation = continuation
                    }
                    return self.outcome
                }
                if let outcome {
                    continuation.resume(with: outcome)
                } else {
                    task.resume()
                }
            }
        } onCancel: { task.cancel() }
    }

    @objc dynamic func urlSession(_: URLSession, dataTask _: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let partial = (response as? HTTPURLResponse)?.statusCode == 206
        lock.withLock { self.response = response; rejected = !partial }
        completionHandler(partial ? .allow : .cancel)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let over = lock.withLock { () -> Bool in
            guard !overrun, data.count + chunk.count <= expected else { overrun = true; return true }
            data.append(chunk); return false
        }
        if over {
            dataTask.cancel()
        }
    }

    @objc dynamic func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result) = lock.withLock { () -> (CheckedContinuation<(Data, URLResponse), Error>?, Result<(Data, URLResponse), Error>) in
            let result: Result<(Data, URLResponse), Error> =
                overrun ? .failure(ToolchainFailure("The download server sent an unexpected response. Try again."))
                    : rejected && response != nil ? .success((Data(), response!))
                    : error != nil ? .failure(error!)
                    : response != nil ? .success((data, response!))
                    : .failure(ToolchainFailure("The download server sent an invalid response. Try again."))
            outcome = result; defer { self.continuation = nil }
            return (self.continuation, result)
        }
        continuation?.resume(with: result)
    }
}
