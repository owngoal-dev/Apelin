import Darwin
import Foundation

public struct MemoryRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let body: String
    public let projectID: String?

    public init(id: String = UUID().uuidString.lowercased(), title: String, body: String, projectID: String? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.projectID = projectID
    }
}

public struct MemorySnapshot: Codable, Equatable, Sendable {
    public let revision: String
    public let records: [MemoryRecord]

    public func forProject(_ projectID: String) -> MemorySnapshot {
        MemorySnapshot(revision: revision, records: records.filter { $0.projectID == nil || $0.projectID == projectID })
    }
}

public enum MemoryStoreError: Error, Equatable {
    case changed
    case invalidContent
    case full
    case unsafeFile
}

/// Disk authority shared by the app and agent processes; every mutation locks, rereads, and compares revision.
public struct MemoryStore: Sendable {
    public static let maximumRecords = 64
    public static let maximumContentBytes = 32768
    private static let maximumFileBytes = 262_144
    private let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func read() throws -> MemorySnapshot {
        try locked { try read(in: $0) }
    }

    @discardableResult
    public func save(_ record: MemoryRecord, replacing existingID: String? = nil, revision: String) throws -> MemorySnapshot {
        try locked { directory in
            var snapshot = try read(in: directory)
            guard snapshot.revision == revision else { throw MemoryStoreError.changed }
            var records = snapshot.records
            let normalized = MemoryRecord(
                id: record.id,
                title: record.title.trimmingCharacters(in: .whitespacesAndNewlines),
                body: record.body.trimmingCharacters(in: .whitespacesAndNewlines),
                projectID: record.projectID,
            )
            if let existingID {
                guard existingID == record.id, let index = records.firstIndex(where: { $0.id == existingID }),
                      records[index].projectID == record.projectID else { throw MemoryStoreError.changed }
                records[index] = normalized
            } else {
                guard !records.contains(where: { $0.id == record.id }) else { throw MemoryStoreError.changed }
                records.append(normalized)
            }
            try validate(records)
            snapshot = MemorySnapshot(revision: UUID().uuidString.lowercased(), records: records)
            try write(snapshot, in: directory)
            return snapshot
        }
    }

    @discardableResult
    public func delete(id: String, revision: String) throws -> MemorySnapshot {
        try locked { directory in
            let previous = try read(in: directory)
            guard previous.revision == revision, previous.records.contains(where: { $0.id == id }) else {
                throw MemoryStoreError.changed
            }
            let snapshot = MemorySnapshot(revision: UUID().uuidString.lowercased(), records: previous.records.filter { $0.id != id })
            try write(snapshot, in: directory)
            return snapshot
        }
    }

    private func validate(_ records: [MemoryRecord]) throws {
        guard records.count <= Self.maximumRecords,
              records.reduce(0, { $0 + $1.title.utf8.count + $1.body.utf8.count }) <= Self.maximumContentBytes
        else { throw MemoryStoreError.full }
        guard Set(records.map(\.id)).count == records.count else { throw MemoryStoreError.invalidContent }
        for record in records {
            guard UUID(uuidString: record.id) != nil,
                  !record.title.isEmpty, !record.body.isEmpty,
                  !record.title.contains(where: \.isNewline),
                  !record.title.utf8.contains(0), !record.body.utf8.contains(0),
                  record.projectID.map({ !$0.isEmpty && $0.utf8.count <= 255 && !$0.utf8.contains(0) }) ?? true
            else { throw MemoryStoreError.invalidContent }
        }
    }

    private func locked<T>(_ operation: (Int32) throws -> T) throws -> T {
        do {
            guard let directory = try SafeFile.openDirectory(atPath: root.path, missingIsNil: false) else {
                throw MemoryStoreError.unsafeFile
            }
            defer { close(directory) }
            return try SafeFile.withLock(in: directory, named: "memories.lock", checkMode: true) {
                try operation(directory)
            }
        } catch is SafeFile.Failure {
            throw MemoryStoreError.unsafeFile
        }
    }

    private func read(in directory: Int32) throws -> MemorySnapshot {
        let fd = openat(directory, "memories.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT {
                return MemorySnapshot(revision: "empty", records: [])
            }
            throw SafeFile.posixError()
        }
        defer { close(fd) }
        try SafeFile.checkOwnedRegular(fd)
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Self.maximumFileBytes + 1) ?? Data()
        guard data.count <= Self.maximumFileBytes else { throw MemoryStoreError.full }
        let snapshot = try JSONDecoder().decode(MemorySnapshot.self, from: data)
        guard UUID(uuidString: snapshot.revision) != nil else { throw MemoryStoreError.invalidContent }
        try validate(snapshot.records)
        return snapshot
    }

    private func write(_ snapshot: MemorySnapshot, in directory: Int32) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maximumFileBytes else { throw MemoryStoreError.full }
        try SafeFile.writeAtomic(data, named: "memories.json", in: directory, prefix: ".memories-", syncDirectory: true)
    }
}
