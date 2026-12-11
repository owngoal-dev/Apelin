@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("Digest-bound build and install approvals")
struct DigestApprovalTests {
    @Test
    func `mode changes take effect in both directions, and Relaxed builds changed descriptions free`() async throws {
        let h = try ToolHarness(decision: .approve(.once))
        defer { h.remove() }
        _ = try await h.run(.packageRemove, ["installation_id": "test"])
        #expect(h.asked.count == 1); h.clearAsked()
        await h.runner.setMode(.relaxed)
        _ = try await h.run(.packageRemove, ["installation_id": "test"])
        await h.digests.change(.build, to: "anything")
        _ = try await h.run(.projectBuild, [:])
        #expect(h.asked.isEmpty && h.fake.requests(BuildStartRequest.self).count == 1)
        await h.runner.setMode(.confirm)
        _ = try await h.run(.packageRemove, ["installation_id": "test"])
        #expect(h.asked.count == 1)
    }

    @Test
    func `a template build runs free; a changed one asks once per digest`() async throws {
        let h = try ToolHarness(decision: .approve(.once))
        defer { h.remove() }
        _ = try await h.run(.projectBuild, [:])
        #expect(h.asked.isEmpty)

        await h.digests.change(.build, to: "build-changed-1")
        _ = try await h.run(.projectBuild, [:])
        #expect(h.asked.count == 1 && h.asked.first?.allowsSessionScope == false)
        if case .descriptionChanged(.build, "build-changed-1", _) = h.asked.first?.detail {} else {
            Issue.record("expected digest-bound card")
        }

        h.clearAsked()
        _ = try await h.run(.projectBuild, [:])
        #expect(h.asked.isEmpty)

        await h.digests.change(.build, to: "build-changed-2")
        _ = try await h.run(.projectBuild, [:])
        #expect(h.asked.count == 1 && h.fake.requests(BuildStartRequest.self).count == 4)
    }

    @Test
    func `a denied changed install never hits host and re-asks; session scope binds exact calls and never removals`() async throws {
        let h = try ToolHarness(decision: .deny(reason: "not now"))
        defer { h.remove() }
        await h.digests.change(.packaging, to: "packaging-changed")
        let args: JSONValue = ["artifact_id": "artifact-1", "artifact_digest": "deb-digest-1"]
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.packageInstall, args) }
        #expect(h.fake.requests(InstallPackageRequest.self).isEmpty)

        h.clearAsked(); h.setDecision(.approve(.once))
        _ = try await h.run(.packageInstall, args)
        let req = try #require(h.fake.requests(InstallPackageRequest.self).first)
        #expect(h.asked.count == 1 && req.artifactID == "artifact-1" && req.digest == "deb-digest-1")

        h.clearAsked(); h.setDecision(.approve(.session))
        _ = try await h.run(.shellRun, ["argv": ["make", "all"]])
        #expect(h.asked.count == 1); h.clearAsked()
        _ = try await h.run(.shellRun, ["argv": ["make", "all"]])
        #expect(h.asked.isEmpty)
        h.setDecision(.approve(.once))
        _ = try await h.run(.shellRun, ["argv": ["make", "clean"]])
        #expect(h.asked.count == 1); h.clearAsked()
        _ = try await h.run(.shellRun, ["argv": ["make", "all"], "cwd": "Sources"])
        #expect(h.asked.count == 1); h.clearAsked()

        h.setDecision(.approve(.session))
        _ = try await h.run(.packageRemove, ["installation_id": "inst-1"])
        #expect(h.asked.count == 1 && h.asked.first?.allowsSessionScope == false && h.asked.first?.detail == .packageRemoval(installationID: "inst-1"))
        h.clearAsked(); h.setDecision(.approve(.once))
        _ = try await h.run(.packageRemove, ["installation_id": "inst-1"])
        #expect(h.asked.count == 1)
    }

    @Test
    func `waiting approval aborts cleanly, and packageConfirmLoaded gates respring separately from read`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        let cancellation = CancellationHandle()
        let task = Task { try await h.run(.screenInteract, ["action": "tap", "x": 1, "y": 2], cancellation: cancellation) }
        while await h.gate.pending.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        cancellation.cancel(reason: "aborted")
        await #expect(throws: ToolDeniedError.self) { _ = try await task.value }
        #expect(await h.gate.pending.isEmpty && h.fake.requests.isEmpty)

        let resprings = try await h.runner.gatherFacts(.local(.packageConfirmLoaded), arguments: ["build_id": "B-1", "target": "SpringBoard", "respring": true])
        let reads = try await h.runner.gatherFacts(.local(.packageConfirmLoaded), arguments: ["build_id": "B-1", "target": "SpringBoard"])
        #expect(resprings.tool == .local(.deviceRespring) && reads.tool == .local(.packageConfirmLoaded))
    }
}
