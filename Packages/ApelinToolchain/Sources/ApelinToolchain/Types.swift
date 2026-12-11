import CryptoKit
import Darwin
import Foundation

public enum ToolchainStage: String, Codable, Sendable {
    case downloading, extracting, adapting, packaging, installing, validating, ready
}

public struct ToolchainProgress: Sendable {
    public let stage: ToolchainStage
    public let completedBytes: Int64
    public let totalBytes: Int64?
    public let detail: String
}

public typealias ToolchainProgressHandler = @Sendable (ToolchainProgress) -> Void

public enum ToolchainComponent: String, Codable, Sendable { case base, swift }

public struct ToolchainSource: Codable, Equatable, Sendable {
    public let productID, version: String
    public let url: URL
    public let size: Int64
    public let upstreamDigest, upstreamDigestAlgorithm: String?

    public init(
        productID: String, version: String, url: URL, size: Int64,
        upstreamDigest: String? = nil, upstreamDigestAlgorithm: String? = nil,
    ) {
        self.productID = productID; self.version = version; self.url = url; self.size = size
        self.upstreamDigest = upstreamDigest; self.upstreamDigestAlgorithm = upstreamDigestAlgorithm
    }
}

public struct ToolchainManifest: Codable, Sendable {
    public let id, sourceSHA256, minimumOS: String
    public let source: ToolchainSource
    public let retargetSchemeVersion: Int
    public let components: Set<ToolchainComponent>
    public let files: [String: String]
    public var links: [String: String]?
    public var stage: ToolchainStage
    public var selfTests: [ToolchainTestResult]
    public var newestSDK: String?
    public var swiftSupport: SwiftToolchainSupport?
    public var clangModuleCPUFeatures: [String]?
    public var compatibility: ReleaseCompatibility?
    public var installRelativePath: String {
        "usr/lib/apelin/toolchains/" + id
    }
}

public struct ToolchainTestResult: Codable, Sendable {
    public let language, architecture, detail: String
    public let passed: Bool
    public let seconds: Double
}

struct ToolchainFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) {
        self.description = description
    }
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func sha256(_ data: Data) -> String {
    hex(SHA256.hash(data: data))
}

func hashFile(_ url: URL) throws -> SHA256 {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var h = SHA256()
    while let data = try autoreleasepool(invoking: { try file.read(upToCount: 1024 * 1024) }), !data.isEmpty {
        try Task.checkCancellation(); h.update(data: data)
    }
    return h
}

func digestFile(_ url: URL) throws -> String {
    try hex(hashFile(url).finalize())
}

/// Evaluates `body` across up to 4 cores, returning results in order and throwing the first failing item's error.
func concurrentMap<T, R>(_ items: [T], _ body: (T) throws -> R) throws -> [R] {
    var values = [Result<R, Error>?](repeating: nil, count: items.count)
    let workers = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount), max(1, items.count))
    try Task.checkCancellation()
    values.withUnsafeMutableBufferPointer { buffer in
        let base = UncheckedPointer(base: buffer.baseAddress)
        withoutActuallyEscaping(body) { body in
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for index in stride(from: worker, to: items.count, by: workers) {
                    base.base![index] = Result { try body(items[index]) }
                }
            }
        }
    }
    try Task.checkCancellation()
    return try values.map { try $0!.get() }
}

private struct UncheckedPointer<T>: @unchecked Sendable { let base: UnsafeMutablePointer<T>? }

func writeJSON(_ value: some Encodable, to url: URL) throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(value).write(to: url, options: .atomic)
}

func canonical(_ url: URL) throws -> URL {
    guard !url.path.utf8.contains(0), let path = realpath(url.path, nil) else { throw ToolchainFailure("Cannot resolve filesystem path") }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path))
}

func contained(_ path: URL, in root: URL) -> Bool {
    path.pathComponents.starts(with: root.pathComponents)
}

func directory(_ url: URL, mode: Int = 0o700) throws {
    guard !url.path.utf8.contains(0) else { throw ToolchainFailure("NUL in filesystem path") }
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
}

func setMode(_ mode: Int, at url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

func writeLinks(_ links: [String: String], in root: URL, validate: Bool = false) throws {
    for (relative, target) in links.sorted(by: { $0.key < $1.key }) {
        if validate {
            try checkPlainPath(relative)
        }
        let link = root.appendingPathComponent(relative)
        try directory(link.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
    }
}

func checkPlainPath(_ relative: String) throws {
    guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.utf8.contains(0),
          !relative.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
    else { throw ToolchainFailure("The toolchain manifest lists an invalid file path. Set up the toolchain again.") }
}

func relativePath(_ item: URL, under root: URL) throws -> String {
    let raw = item.pathComponents, rawBase = root.pathComponents
    if raw.starts(with: rawBase), raw.count > rawBase.count {
        return raw.dropFirst(rawBase.count).joined(separator: "/")
    }
    let components = item.standardizedFileURL.pathComponents, base = root.standardizedFileURL.pathComponents
    guard components.starts(with: base), components.count > base.count else { throw ToolchainFailure("A file of the toolchain is outside it.") }
    return components.dropFirst(base.count).joined(separator: "/")
}

/// Resolves relative `target` from `link`'s parent below root; returns nil if absolute or escaping.
func resolveRelative(_ target: String, from link: String, allowRoot: Bool = false) -> String? {
    guard !target.isEmpty, !target.hasPrefix("/"), !target.utf8.contains(0) else { return nil }
    var parts = Array(link.split(separator: "/").dropLast().map(String.init))
    for part in target.split(separator: "/") where part != "." {
        if part == ".." {
            guard !parts.isEmpty else { return nil }
            parts.removeLast()
        } else {
            parts.append(String(part))
        }
    }
    return (parts.isEmpty && !allowRoot) ? nil : parts.joined(separator: "/")
}

extension Data {
    func number<T: FixedWidthInteger>(_ offset: Int, as _: T.Type = T.self, big: Bool = false) throws -> T {
        guard offset >= 0, offset <= count, MemoryLayout<T>.size <= count - offset else { throw ToolchainFailure("Truncated binary field") }
        let value = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        return big ? T(bigEndian: value) : T(littleEndian: value)
    }

    func u32(_ offset: Int, big: Bool = false) throws -> UInt32 {
        try number(offset, big: big)
    }

    func u64(_ offset: Int, big: Bool = false) throws -> UInt64 {
        try number(offset, big: big)
    }

    func i32(_ offset: Int, big: Bool = false) throws -> Int {
        try Int(u32(offset, big: big))
    }

    mutating func put(_ value: some FixedWidthInteger, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset ..< offset + $0.count, with: $0) }
    }

    func fixedString(_ range: Range<Int>) throws -> String {
        guard range.lowerBound >= 0, range.upperBound <= count else { throw ToolchainFailure("Truncated fixed-width string") }
        guard let value = String(data: self[range].prefix { $0 != 0 }, encoding: .utf8) else { throw ToolchainFailure("Invalid fixed-width string") }
        return value
    }

    func cString(_ range: Range<Int>) throws -> String {
        guard range.lowerBound >= 0, range.upperBound <= count,
              let end = self[range].firstIndex(of: 0),
              let result = String(data: self[range.lowerBound ..< end], encoding: .utf8)
        else { throw ToolchainFailure("Invalid binary string") }
        return result
    }
}
