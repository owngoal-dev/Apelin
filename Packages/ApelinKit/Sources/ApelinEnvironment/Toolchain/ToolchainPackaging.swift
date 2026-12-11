import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProtocol
import Foundation

/// Local `.deb` staged at `Environment/Artifacts/<artifactID>.deb` for the install bridge.
public struct LocalArtifact: Codable, Sendable, Equatable {
    public var artifactID: String
    public var path: String
    public var digest: String
    public var packageID: String
    public var version: String
}

/// Installs and removes packages through the session host's install bridge (never apt/dpkg).
/// Split into `startInstall`/`finishInstall` so the host's install task ID can be journaled for resume.
public protocol PackageInstaller: Sendable {
    func startInstall(_ artifact: LocalArtifact) async throws -> TaskHandle
    func finishInstall(_ handle: TaskHandle, reporter: TaskReporter) async throws -> InstallResult
    func remove(installationID: String, reporter: TaskReporter) async throws
}

public extension PackageInstaller {
    func install(_ artifact: LocalArtifact, reporter: TaskReporter) async throws -> InstallResult {
        try await finishInstall(startInstall(artifact), reporter: reporter)
    }
}

public struct HostPackageInstaller: PackageInstaller {
    public let host: ApelinService

    public init(host: ApelinService) {
        self.host = host
    }

    public func startInstall(_ artifact: LocalArtifact) async throws -> TaskHandle {
        try await host.installPackage(artifactID: artifact.artifactID, digest: artifact.digest)
    }

    public func finishInstall(_ handle: TaskHandle, reporter: TaskReporter) async throws -> InstallResult {
        guard let payload = try await follow(handle, reporter: reporter), let result = try? payload.decode(InstallResult.self) else {
            throw ApelinError(.internal, "the install finished without a result")
        }
        return result
    }

    public func remove(installationID: String, reporter: TaskReporter) async throws {
        _ = try await follow(host.removePackage(installationID: installationID), reporter: reporter)
    }

    private func follow(_ handle: TaskHandle, reporter: TaskReporter) async throws -> JSONValue? {
        var result: JSONValue?, finished = false
        for try await event in host.events(of: handle) {
            switch event.kind {
            case "result": result = event.payload
            case TaskEvent.stateKind:
                guard let state = event.payload?["state"]?.stringValue, TaskState(rawValue: state)?.isTerminal == true else { continue }
                guard state == TaskState.succeeded.rawValue else {
                    let message = event.payload?["message"]?.stringValue ?? state
                    throw ApelinError(state == TaskState.cancelled.rawValue ? .cancelled : .internal, "install bridge: \(message)")
                }
                finished = true
            default: reporter.emit("install." + event.kind, event.payload)
            }
        }
        guard finished else { throw ApelinError(.unavailable, "install bridge: task \(handle.taskID.rawValue) stopped answering before it ended") }
        return result
    }
}

/// Packages a prepared toolchain tree into a local `.deb` for this bootstrap.
public struct ToolchainPackager: Sendable {
    public let layout: EnvironmentLayout

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    public static func packageID(for id: String) -> String {
        "wiki.qaq.apelin.toolchain." + id.lowercased()
    }

    static func name(of prepared: PreparedToolchain) -> String {
        "Command Line Tools \(prepared.product.version)\(prepared.components.contains(.swift) ? " with Swift" : "") (Apelin)"
    }

    /// Package manager icon served by GitHub Pages (checked by `Makefile`).
    static let icon = "https://owngoal-dev.github.io/Apelin/icons/wiki.qaq.apelin.toolchain.png"

    public func package(_ prepared: PreparedToolchain) throws -> LocalArtifact {
        let packageLayout: PackageLayout = layout.isRoothide ? .roothide : .rootless
        let packageID = Self.packageID(for: prepared.id)
        let version = prepared.product.version.filter { $0.isNumber || $0 == "." } + "+" + prepared.id.prefix(8)
        var control = DebianControlFile(
            package: packageID,
            version: version.first?.isNumber == true ? version : "0" + version,
            architecture: packageLayout.architecture,
            description: "Apelin toolchain \(prepared.id)\nApple Command Line Tools \(prepared.product.version) retargeted on this device. Built locally; never redistributed.",
        )
        control["Name"] = Self.name(of: prepared)
        control["Icon"] = Self.icon
        control["Maintainer"] = "Apelin (built on this device)"
        control["Section"] = "Development"
        control["Priority"] = "optional"

        var writer = DebPackageWriter(control: control)
        // Session host reads control.tar before installing; gzip is always readable.
        writer.controlCompression = .gzip
        let destination = try packageLayout.packagePath(for: "/" + prepared.installRelativePath)
        writer.entries = try Self.installable(DebEntry.tree(fromDirectory: prepared.tree.path, at: destination), under: destination)

        try layout.make(layout.artifacts)
        let artifactID = "toolchain-" + prepared.id
        let path = layout.artifacts.appendingPathComponent(artifactID + ".deb")
        try? FileManager.default.removeItem(at: path)
        try writer.write(toPath: path.path)
        return try LocalArtifact(artifactID: artifactID, path: path.path, digest: TransferDigest.file(path).sha256, packageID: packageID, version: control.version ?? version)
    }

    /// Normalizes permissions (0755/0644, no set-id/sticky bits) and verifies all symlinks stay inside `root`.
    static func installable(_ entries: [DebEntry], under root: String) throws -> [DebEntry] {
        let rootDepth = CanonicalPath.components(root).count
        let relative = { (path: String) in CanonicalPath.components(path).dropFirst(rootDepth).map(String.init) }
        var links: [[String]: String] = [:]
        for entry in entries {
            if case let .symbolicLink(target) = entry.kind {
                links[relative(entry.path)] = target
            }
        }
        return try entries.map { entry in
            var entry = entry
            switch entry.kind {
            case .directory: entry.mode = 0o755
            case .file: entry.mode = entry.mode & 0o111 != 0 ? 0o755 : 0o644
            case let .symbolicLink(target):
                guard !target.hasPrefix("/"), !CanonicalPath.containsNUL(target), staysInside(relative(entry.path), links: links) else {
                    throw ApelinError(.internal, "the toolchain tree links \(entry.path) to \(target), outside itself")
                }
            }
            return entry
        }
    }

    /// Expands `link` component-by-component through `links`, rejecting escapes, absolute targets, or loops (> MAXSYMLINKS).
    static func staysInside(_ link: [String], links: [[String]: String]) -> Bool {
        guard let target = links[link] else { return false }
        var directory = Array(link.dropLast())
        var remaining = CanonicalPath.components(target).reversed().map(String.init)
        var hops = 1
        while let component = remaining.popLast() {
            if component == ".." {
                guard !directory.isEmpty else { return false }
                directory.removeLast()
                continue
            }
            let candidate = directory + [component]
            guard let next = links[candidate] else { directory = candidate; continue }
            hops += 1
            guard hops <= maximumLinkHops, !next.hasPrefix("/") else { return false }
            remaining += CanonicalPath.components(next).reversed().map(String.init)
        }
        return true
    }

    static let maximumLinkHops = 32
}
