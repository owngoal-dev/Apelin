import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation

/// Reads Confirm's build/packaging digest baseline from the session host's approval ledger,
/// falling back to a local SHA-256 so missing host digests still prompt rather than bypass.
struct HostDigestLedger: ApprovalDigestStore {
    let service: ApelinService
    let projectURL: URL
    let dataFolder: URL

    func state(of kind: DescriptionKind, for project: ApelinAgentWorker.ProjectIdentity) async throws -> DescriptionState {
        let digest = try await hostDigest(kind, projectID: project.id) ?? Self.digest(of: kind, projectURL: projectURL)
        return await resolveState(projectID: project.id, kind: kind == .build ? .build : .packaging, digest: digest) { answer in
            let against = answer?.lastApprovedDigest.map { "the last approved \($0)" }
                ?? answer?.templateDigest.map { "the template's \($0)" }
                ?? "no recorded baseline"
            return "The \(kind.rawValue) description is \(digest), not \(against); review apelin-project.json."
        }
    }

    func packagingState(ofArtifact artifactID: String, for project: ApelinAgentWorker.ProjectIdentity) async throws -> DescriptionState? {
        guard let record = HostClient.artifactRecord(artifactID, in: dataFolder),
              record["projectID"]?.stringValue == project.id,
              let digest = record["packagingDigest"]?.stringValue
        else { return nil }
        return await resolveState(projectID: project.id, kind: .packaging, digest: digest) { _ in
            "This package's control file, maintainer scripts or installed paths are \(digest), which you have not approved for this workspace; review the package before it is installed."
        }
    }

    private func resolveState(projectID: String, kind: ApprovalDescriptionKind, digest: String, diff: (ApprovalDigestStateResponse?) -> String) async -> DescriptionState {
        let answer = try? await service.approvalDigestState(projectID: projectID, kind: kind, digest: digest)
        return switch answer?.baseline {
        case .matchesTemplate?: DescriptionState(digest: digest, baseline: .matchesTemplate)
        case .approved?: DescriptionState(digest: digest, baseline: .approved)
        case .changed?, nil: DescriptionState(digest: digest, baseline: .changed(diff: diff(answer)))
        }
    }

    func hostDigest(_ kind: DescriptionKind, projectID: String) async -> String? {
        guard let digests = try? await service.projectCheck(projectID: projectID).descriptionDigests else { return nil }
        return kind == .build ? digests.build : digests.packaging
    }

    static func digest(of kind: DescriptionKind, projectURL: URL) throws -> String {
        let data = try Data(contentsOf: projectURL.appendingPathComponent("apelin-project.json"))
        guard data.count <= 1 << 20 else { throw CocoaError(.fileReadTooLarge) }
        let manifest = try JSONCoding.decode(ApelinCore.JSONValue.self, from: data)
        let keys = kind == .build ? ["configurations", "products", "build"] : ["package"]
        let subset = Dictionary(uniqueKeysWithValues: keys.map { ($0, manifest[$0] ?? .null) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let canonical = try encoder.encode(ApelinCore.JSONValue.object(subset))
        return "sha256:" + SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }
}
