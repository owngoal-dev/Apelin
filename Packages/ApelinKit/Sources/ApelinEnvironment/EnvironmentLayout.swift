import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Mobile-owned paths under `~/Documents/wiki.qaq.apelin/`.
/// Final toolchains live under `<installRoot>/usr/lib/apelin/toolchains/<id>/` via the install bridge.
public struct EnvironmentLayout: Sendable {
    public let data: DataFolder
    public let installRoot: String
    public let home: String

    public init(data: DataFolder, installRoot: String, home: String) {
        self.data = data; self.installRoot = installRoot; self.home = home
    }

    public init(assignment: WorkerAssignment) {
        self.init(data: DataFolder(home: assignment.home), installRoot: assignment.installRoot, home: assignment.home)
    }

    public var inbox: URL {
        data.root.appendingPathComponent("inbox", isDirectory: true)
    }

    public var exports: URL {
        data.exports
    }

    public var sdks: URL {
        data.sdks
    }

    public var sdkRegistry: URL {
        data.sdkRegistry
    }

    public var settings: URL {
        data.root.appendingPathComponent("Settings", isDirectory: true)
    }

    public var gitSettings: URL {
        settings.appendingPathComponent("git.json")
    }

    public var environment: URL {
        data.environment
    }

    public var staging: URL {
        environment.appendingPathComponent("staging", isDirectory: true)
    }

    public var cloneMarkers: URL {
        environment.appendingPathComponent("clones", isDirectory: true)
    }

    public var sdkSources: URL {
        environment.appendingPathComponent("sdk-sources.json")
    }

    public var artifacts: URL {
        environment.appendingPathComponent("Artifacts", isDirectory: true)
    }

    public var toolchains: URL {
        data.toolchains
    }

    public var toolchainRegistry: URL {
        data.toolchainRegistry
    }

    public var toolchainJobs: URL {
        toolchains.appendingPathComponent("jobs", isDirectory: true)
    }

    /// Roothide when the host placed mobile's home inside the install root; rootless otherwise.
    public var isRoothide: Bool {
        installRoot != "/" && CanonicalPath.isCanonical(home, inside: installRoot)
    }

    /// Creates each missing level below the data folder, refusing symlinks.
    public func make(_ url: URL) throws {
        do { try data.makeLevels(to: url) }
        catch { throw ApelinError(.unavailable, "cannot make \(url.lastPathComponent) in the data folder: \(error)") }
    }

    /// Creates a fresh private staging directory for one task.
    public func makeStaging(_ name: String) throws -> URL {
        try make(staging)
        let url = staging.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        guard mkdir(url.path, 0o700) == 0 else {
            throw ApelinError(.unavailable, "cannot make staging for \(name): \(String(cString: strerror(errno)))")
        }
        return url
    }

    /// Resolves `name` (relative to `directory` or absolute inside it) canonically, refusing escapes and `directory` itself.
    public func childFile(_ name: String, inside directory: URL, label: String) throws -> URL {
        guard !name.isEmpty, !CanonicalPath.containsNUL(name) else { throw ApelinError(.badRequest, "no \(label) path") }
        guard let base = CanonicalPath.resolve(directory.path) else { throw ApelinError(.notFound, "there is no \(label) folder in the data folder") }
        let candidate = name.hasPrefix("/") ? name : directory.appendingPathComponent(name).path
        guard let resolved = CanonicalPath.resolve(candidate) else { throw ApelinError(.notFound, "\(name) is not in \(label)") }
        guard CanonicalPath.isCanonical(resolved, inside: base), resolved != base else { throw ApelinError(.denied, "\(name) is not inside \(label)") }
        return URL(fileURLWithPath: resolved)
    }
}

/// Pthread-protected mutable box for cross-task state.
public final class Locked<Value>: @unchecked Sendable {
    private let lock = PthreadLock()
    private var stored: Value

    public init(_ value: Value) {
        stored = value
    }

    public var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        try lock.withLock { try body(&stored) }
    }
}

/// Atomic JSON files: written beside, renamed over.
enum JSONFile {
    static func read<T: Decodable>(_: T.Type, at url: URL) throws -> T? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try JSONCoding.decode(T.self, from: data)
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        try JSONCoding.encoder(pretty: true).encode(value).write(to: url, options: .atomic)
    }
}
