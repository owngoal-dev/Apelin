@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// Behavioral coverage for feedback send/read/edit and user notification rate/size bounds.
@Suite("Feedback and notification tools")
struct FeedbackAndNoticeToolsTests {
    @Test
    func `feedback send refuses private data before asking, asks in Confirm, and skips in Relaxed/Full`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }

        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.feedbackSend, ["title": "  ", "body": "body"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.feedbackSend, ["title": "Bug", "body": .string("Token ghp_" + String(repeating: "a", count: 36))]) }
        #expect(h.asked.isEmpty)

        let out = try await h.text(.feedbackSend, ["title": "Build log stops", "body": "Ends before link."])
        #expect(out.contains("owngoal-dev/Apelin") && h.asked.count == 1 && !h.asked[0].allowsSessionScope)
        #expect(h.fake.requests(FeedbackSendRequest.self).last?.title == "Build log stops")

        for mode in [ApprovalMode.relaxed, .full] {
            let h2 = try ToolHarness(mode: mode)
            defer { h2.remove() }
            _ = try await h2.run(.feedbackSend, ["title": "Bug", "body": "Steps."])
            #expect(h2.asked.isEmpty)
        }
    }

    @Test
    func `feedback edit verifies author, revision freshness, non-empty diff, and asks with old/new text`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }

        let readText = try await h.text(.feedbackRead, ["number": 12])
        let readObj = try JSONDecoder().decode(FeedbackReadToolResponse.self, from: Data(readText.utf8))
        #expect(h.asked.isEmpty && readObj.openedByUser)

        // Missing or stale revision, no-op edit, and another user's issue all refused before asking
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.feedbackEdit, ["number": 12, "body": "New"]) }
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.feedbackEdit, ["number": 12, "revision": "deadbeef", "body": "New"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.feedbackEdit, ["number": 12, "revision": .string(readObj.revision), "title": .string(readObj.title)]) }
        #expect(h.asked.isEmpty)

        // Valid edit asks once, omits unchanged field, sends expectedTitle/expectedBody
        let edited = try await h.text(.feedbackEdit, ["number": 12, "revision": .string(readObj.revision), "body": "Updated body."])
        #expect(edited.contains("body") && h.asked.count == 1 && !h.asked[0].allowsSessionScope)
        let req = try #require(h.fake.requests(FeedbackEditRequest.self).last)
        #expect(req.title == nil && req.body == "Updated body." && req.expectedBody == readObj.body)

        // Another user's issue refused before asking
        h.fake.on(.feedbackRead, reply: FeedbackReadResponse(number: 13, url: "u", title: "T", body: "B", footer: nil, author: "other", state: "open", isAuthor: false))
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.feedbackEdit, ["number": 13, "revision": .string(FeedbackEdit.revision(title: "T", body: "B")), "body": "New"]) }
        #expect(h.asked.count == 1)
    }

    @Test
    func `notification_send runs without asking in every mode, enforces bounds, and resets per turn`() async throws {
        let collector = EventCollector()
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let h = try ToolHarness(mode: mode, record: { await collector.add($0) })
            defer { h.remove() }
            _ = try await h.run(.notificationSend, ["title": "Done", "body": "Build finished."])
            #expect(h.asked.isEmpty)
        }
        let recorded = await collector.events
        #expect(recorded.count == 3)

        // Validation & rate limit
        var notices = UserNotices()
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(throws: ToolArgumentError.self) { _ = try notices.take(["body": "   "], now: t0) }
        #expect(throws: ToolArgumentError.self) { _ = try notices.take(["body": .string(String(repeating: "x", count: AgentNoticeRules.maximumBodyLength + 1))], now: t0) }
        #expect(throws: ToolArgumentError.self) { _ = try notices.take(["title": .string(String(repeating: "t", count: AgentNoticeRules.maximumTitleLength + 1)), "body": "ok"], now: t0) }

        _ = try notices.take(["body": "first"], now: t0)
        // Too soon after first
        #expect(throws: ToolDeniedError.self) { _ = try notices.take(["body": "second"], now: t0.addingTimeInterval(1)) }
        // Advance past gap until turn cap
        for i in 1 ..< AgentNoticeRules.maximumPerTurn {
            _ = try notices.take(["body": .string("n\(i)")], now: t0.addingTimeInterval(Double(i) * (AgentNoticeRules.minimumInterval + 1)))
        }
        #expect(throws: ToolDeniedError.self) {
            _ = try notices.take(["body": "overflow"], now: t0.addingTimeInterval(1000))
        }
        notices.turnEnded()
        _ = try notices.take(["body": "next turn"], now: t0.addingTimeInterval(1000 + AgentNoticeRules.minimumInterval + 1))
    }
}
