import ApelinProtocol
import Foundation

/// Persisted stage record at `Toolchains/jobs/<key>/job.json` enabling resume across failures/restarts.
public struct ToolchainJob: Codable, Sendable, Equatable {
    public var key: String
    public var productID: String
    public var components: [ToolchainComponentKind]
    public var stage: String
    public var taskID: String
    public var toolchainID: String?
    public var installationID: String?
    public var installTaskID: String?
    public var updated: Date
    public var failure: String?
}

/// Synchronized job record persisted on every stage or install-state change.
final class JobJournal: @unchecked Sendable {
    private let state: Locked<ToolchainJob>
    private let url: URL

    init(job: ToolchainJob, url: URL) {
        state = Locked(job); self.url = url
    }

    @objc dynamic var toolchainID: String? {
        get { state.withLock { $0.toolchainID } }
        set { state.withLock { $0.toolchainID = newValue }; save() }
    }

    @objc dynamic var installationID: String? {
        get { state.withLock { $0.installationID } }
        set { state.withLock { $0.installationID = newValue }; save() }
    }

    @objc dynamic var installTaskID: String? {
        get { state.withLock { $0.installTaskID } }
        set { state.withLock { $0.installTaskID = newValue }; save() }
    }

    @objc dynamic func enter(_ stage: String) -> Bool {
        let changed = state.withLock { job -> Bool in
            guard job.stage != stage else { return false }
            job.stage = stage; job.updated = Date(); return true
        }
        if changed {
            save()
        }
        return changed
    }

    @objc dynamic func fail(_ message: String) {
        state.withLock { $0.failure = message; $0.updated = Date() }; save()
    }

    @objc dynamic func save() {
        try? JSONFile.write(state.value, to: url)
    }
}
