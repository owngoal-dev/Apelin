import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Registered SDK trees (`SDKs/<id>/`) committed atomically via `SDKs/.registry/<id>.json`.
public struct SDKStore: Sendable {
    public let layout: EnvironmentLayout

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    public func list() -> [SDKRecord] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.sdkRegistry.path) else { return [] }
        return names.sorted().compactMap { name -> SDKRecord? in
            guard name.hasSuffix(".json"), !name.hasPrefix("."),
                  let record = try? JSONFile.read(SDKRecord.self, at: layout.sdkRegistry.appendingPathComponent(name)) ?? nil,
                  record.id + ".json" == name
            else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: tree(record.id).path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            var current = record
            // Rebase stored bootstrap path after roothide reboots (issue #34).
            current.path = BootstrapRootPath.rebased(record.path, onto: layout.sdks.path)
            return current
        }
    }

    public func record(_ id: String) -> SDKRecord? {
        list().first { $0.id == id }
    }

    func tree(_ id: String) -> URL {
        layout.sdks.appendingPathComponent(id, isDirectory: true)
    }

    public func register(root: URL, inspection: SDKInspection, origin: String) throws -> SDKRecord {
        let identity = inspection.identity
        let id = identity.canonicalName + "-" + inspection.digest.prefix(8)
        guard SDKInspector.isPlainName(identity.canonicalName), ProjectName.validate(id) == nil else {
            throw ApelinError(.badRequest, "\(id) cannot name a folder")
        }
        if let existing = record(id) {
            return existing
        }

        try layout.make(layout.sdkRegistry)
        let destination = tree(id)
        var metadata = stat()
        if lstat(destination.path, &metadata) == 0 {
            // Unregistered tree left by an interrupted import; replace it.
            try FileManager.default.removeItem(at: destination)
        }
        guard rename(root.path, destination.path) == 0 else {
            throw ApelinError(.internal, "cannot move the SDK into place: \(String(cString: strerror(errno)))")
        }
        let record = SDKRecord(
            id: id, canonicalName: identity.canonicalName, version: identity.version,
            path: destination.path, targets: identity.targets, warnings: inspection.warnings,
            digest: inspection.digest, swiftCompilerVersion: identity.swiftCompilerVersion, origin: origin,
        )
        let pending = layout.sdkRegistry.appendingPathComponent(".\(id).json.pending")
        try JSONFile.write(record, to: pending)
        guard rename(pending.path, layout.sdkRegistry.appendingPathComponent(id + ".json").path) == 0 else {
            throw ApelinError(.internal, "cannot record the SDK: \(String(cString: strerror(errno)))")
        }
        return record
    }

    public func remove(_ id: String, projects: ProjectLocator) throws {
        guard ProjectName.validate(id) == nil, let record = record(id) else { throw ApelinError(.notFound, "no SDK \(id.debugDescription)") }
        let users = projects.projects(usingSDK: record.id)
        guard users.isEmpty else {
            throw ApelinError(.conflict, "\(record.id) is used by \(users.joined(separator: ", ")); move them to another SDK first")
        }
        // Unregister first so the SDK is gone even if tree deletion fails.
        try FileManager.default.removeItem(at: layout.sdkRegistry.appendingPathComponent(id + ".json"))
        try layout.make(layout.staging)
        let doomed = layout.staging.appendingPathComponent("removed-\(id)-\(UUID().uuidString)", isDirectory: true)
        if rename(tree(id).path, doomed.path) == 0 {
            try? FileManager.default.removeItem(at: doomed)
        } else {
            try? FileManager.default.removeItem(at: tree(id))
        }
    }

    /// Sweeps trees lacking any registry file (readable or not, issue #33); skips if registry is unreadable.
    public func sweepOrphans() {
        let registry = layout.sdkRegistry.path
        let recordNames: [String]
        if let names = try? FileManager.default.contentsOfDirectory(atPath: registry) {
            recordNames = names
        } else if FileManager.default.fileExists(atPath: registry) {
            return
        } else {
            recordNames = []
        }
        let registered = Set(recordNames.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { String($0.dropLast(5)) })
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.sdks.path) else { return }
        for name in names where !name.hasPrefix(".") && !registered.contains(name) {
            try? FileManager.default.removeItem(at: layout.sdks.appendingPathComponent(name))
        }
    }
}
