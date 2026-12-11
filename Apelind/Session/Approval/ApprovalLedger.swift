import ApelinCore
import ApelinProtocol
import Foundation

/// Host-private Confirm-mode approval ledger (`<state>/approvals/`, 0700) plus per-session modes and single-use removal grants.
actor ApprovalLedger {
    struct ProjectLedger: Codable, Equatable {
        var templates: [ApprovalDescriptionKind: String] = [:]
        var approved: [ApprovalDescriptionKind: [String]] = [:]
    }

    static let maximumApprovals = 64

    struct Grant: Equatable {
        var digest: String
        var kind: ApprovalDescriptionKind
        var project: String
        var evicted: String?
    }

    private struct Pending { var grants: Int; var evicted: String? }
    private struct PendingKey: Hashable { var project: String; var kind: ApprovalDescriptionKind; var digest: String }

    private let directory: URL
    private var cache: [String: ProjectLedger] = [:]
    private var pending: [PendingKey: Pending] = [:]
    private var ages: [PendingKey: UInt64] = [:]
    private var nextAge: UInt64 = 0
    private var modes: [String: ApprovalMode] = [:]
    private var removals: [String: Set<String>] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    // MARK: Sessions

    func setMode(_ mode: ApprovalMode, session: String) {
        modes[session] = mode
    }

    func forgetSession(_ session: String) {
        modes[session] = nil; removals[session] = nil
    }

    func mode(session: String?) -> ApprovalMode {
        session.flatMap { modes[$0] } ?? .confirm
    }

    @discardableResult
    func allowRemoval(installationID: String, session: String) -> Bool {
        removals[session, default: []].insert(installationID).inserted
    }

    func takeRemoval(installationID: String, session: String) -> Bool {
        removals[session]?.remove(installationID) != nil
    }

    // MARK: Digests

    func recordTemplate(_ digest: String, kind: ApprovalDescriptionKind, project: String) throws {
        var ledger = try load(project)
        guard ledger.templates[kind] == nil else { return }
        ledger.templates[kind] = try Self.normalized(digest)
        try save(ledger, project)
    }

    @discardableResult
    func recordApproval(_ digest: String, kind: ApprovalDescriptionKind, project: String) throws -> Grant? {
        var ledger = try load(project)
        let digest = try Self.normalized(digest)
        let key = PendingKey(project: project, kind: kind, digest: digest)
        var list = ledger.approved[kind, default: []]
        if list.contains(digest) {
            if pending[key] != nil {
                pending[key]?.grants += 1
                return Grant(digest: digest, kind: kind, project: project)
            }
            list.removeAll { $0 == digest }
            list.append(digest)
            ledger.approved[kind] = list
            try save(ledger, project)
            stamp(key)
            return nil
        }
        list.append(digest)
        var evicted = list.count > Self.maximumApprovals ? list.removeFirst() : nil
        if let pushed = evicted {
            let pushedKey = PendingKey(project: project, kind: kind, digest: pushed)
            if pending.removeValue(forKey: pushedKey) != nil {
                ages[pushedKey] = nil; evicted = nil
            }
        }
        ledger.approved[kind] = list
        try save(ledger, project)
        stamp(key)
        pending[key] = Pending(grants: 1, evicted: evicted)
        return Grant(digest: digest, kind: kind, project: project, evicted: evicted)
    }

    func confirmApproval(_ grant: Grant) {
        let key = PendingKey(project: grant.project, kind: grant.kind, digest: grant.digest)
        if let evicted = pending.removeValue(forKey: key)?.evicted {
            ages[PendingKey(project: grant.project, kind: grant.kind, digest: evicted)] = nil
        }
    }

    func withdrawApproval(_ grant: Grant) throws {
        let key = PendingKey(project: grant.project, kind: grant.kind, digest: grant.digest)
        guard var held = pending[key] else { return }
        held.grants -= 1
        guard held.grants == 0 else { pending[key] = held; return }
        pending[key] = nil
        ages[key] = nil
        var ledger = try load(grant.project)
        var list = ledger.approved[grant.kind, default: []].filter { $0 != grant.digest }
        if let evicted = held.evicted, !list.contains(evicted), list.count < Self.maximumApprovals {
            let age = ages[PendingKey(project: grant.project, kind: grant.kind, digest: evicted)] ?? 0
            let younger = list.firstIndex { (ages[PendingKey(project: grant.project, kind: grant.kind, digest: $0)] ?? .max) > age }
            list.insert(evicted, at: younger ?? list.endIndex)
        }
        ledger.approved[grant.kind] = list
        try save(ledger, grant.project)
    }

    private func stamp(_ key: PendingKey) {
        ages[key] = nextAge; nextAge += 1
    }

    func state(of digest: String, kind: ApprovalDescriptionKind, project: String) throws -> ApprovalDigestStateResponse {
        let ledger = try load(project)
        let digest = try Self.normalized(digest)
        let template = ledger.templates[kind]
        let approved = ledger.approved[kind] ?? []
        let baseline: ApprovalBaseline = digest == template ? .matchesTemplate : (approved.contains(digest) ? .approved : .changed)
        return ApprovalDigestStateResponse(baseline: baseline, templateDigest: template, lastApprovedDigest: approved.last)
    }

    func allows(_ digest: String, kind: ApprovalDescriptionKind, project: String) throws -> Bool {
        try state(of: digest, kind: kind, project: project).baseline != .changed
    }

    // MARK: Storage

    static func normalized(_ digest: String) throws -> String {
        guard let hex = normalizeSHA256Hex(digest, caseInsensitive: false) else {
            throw ApelinError(.badRequest, "a description digest is 64 lowercase hex digits, optionally prefixed with sha256:")
        }
        return "sha256:" + hex
    }

    static func validProjectID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && !id.hasPrefix(".") && id.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private func url(_ project: String) throws -> URL {
        guard Self.validProjectID(project) else { throw ApelinError(.badRequest, "not a project ID: \(project)") }
        return directory.appendingPathComponent(project + ".json")
    }

    private func load(_ project: String) throws -> ProjectLedger {
        if let cached = cache[project] {
            return cached
        }
        let file = try url(project)
        guard let data = try? Data(contentsOf: file) else { return ProjectLedger() }
        let ledger: ProjectLedger
        do {
            ledger = try JSONCoding.decode(ProjectLedger.self, from: data)
        } catch {
            // Preserve unreadable ledger beside rather than overwriting with empty state (issue #33).
            UnreadableFile.setAside(file)
            ledger = ProjectLedger()
        }
        cache[project] = ledger
        for (kind, digests) in ledger.approved {
            for digest in digests {
                stamp(PendingKey(project: project, kind: kind, digest: digest))
            }
        }
        return ledger
    }

    private func save(_ ledger: ProjectLedger, _ project: String) throws {
        try writePrivateJSON(ledger, to: url(project))
        cache[project] = ledger
    }
}
