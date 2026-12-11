import ApelinCore
import ApelinProtocol
import Foundation

struct InstallationRecord: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable { case build, file, environment }
    enum Status: String, Codable, Sendable { case staged, submitted, installed, failed, removing, removed }

    struct Receipt: Codable, Equatable, Sendable {
        var state: String
        var exitStatus: Int64?
        var packageID: String?
        var version: String?
        var failure: String?
        var failureText: String?
        var finishedAt: Date
        var confirmed: Bool?

        var isInstalled: Bool {
            state == "succeeded" || confirmed == true
        }
    }

    var installationID: String
    var origin: Origin
    var artifactID: String
    var artifactDigest: String
    var projectID: String?
    var buildID: String?
    var packageID: String
    var version: String
    var packagingDigest: String?
    var transactionID: String
    var taskID: String?
    var status: Status
    var createdAt: Date
    var updatedAt: Date
    var followedSeq: UInt64
    var receipt: Receipt?
    var removalTransactionID: String?
    var removalTaskID: String?
    var removalReceipt: Receipt?
}

/// Persists managed installation records under `<state>/installations/<installationID>.json` (0700).
actor InstallationStore {
    private let directory: URL
    private var records: [String: InstallationRecord] = [:]
    private var loaded = false

    init(directory: URL) {
        self.directory = directory
    }

    func record(_ id: String) -> InstallationRecord? {
        loadIfNeeded(); return records[id]
    }

    func all() -> [InstallationRecord] {
        loadIfNeeded(); return records.values.sorted { $0.createdAt < $1.createdAt }
    }

    func save(_ record: InstallationRecord) throws {
        loadIfNeeded()
        guard Self.validID(record.installationID) else { throw ApelinError(.internal, "bad installation ID") }
        var record = record
        record.updatedAt = Date()
        try writePrivateJSON(record, to: directory.appendingPathComponent(record.installationID + ".json"))
        records[record.installationID] = record
    }

    @discardableResult
    func update(_ id: String, _ change: (inout InstallationRecord) -> Void) throws -> InstallationRecord {
        guard var record = record(id) else { throw ApelinError(.notFound, "no installation \(id)") }
        change(&record)
        try save(record)
        return record
    }

    static func validID(_ id: String) -> Bool {
        id.count == 36 && UUID(uuidString: id) != nil && id == id.lowercased()
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let record = try? JSONCoding.decode(InstallationRecord.self, from: data),
                  record.installationID + ".json" == file.lastPathComponent else { continue }
            records[record.installationID] = record
        }
    }
}
