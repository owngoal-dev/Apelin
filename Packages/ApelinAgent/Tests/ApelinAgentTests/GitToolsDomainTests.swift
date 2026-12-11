@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// Behavioral, validation, refusal, and approval-gate coverage for all git, remote,
/// history (force-push / squash / reset), GitHub repository, and GitHub issue tools.
@Suite("Git, remote, history, and GitHub tools")
struct GitToolsDomainTests {
    // MARK: Core git & settings

    @Test
    func `project git mutations run without asking in Confirm; push and settings ask with redacted token`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }

        _ = try await h.run(.gitStatus)
        _ = try await h.run(.gitDiff, ["path": "Sources/Tweak.m", "staged": true])
        _ = try await h.run(.gitStage, ["paths": ["Sources/Tweak.m"]])
        _ = try await h.run(.gitUnstage, ["paths": ["Sources/Tweak.m"]])
        _ = try await h.run(.gitCommit, ["message": "Add tweak", "all": true])
        _ = try await h.run(.gitInit)
        _ = try await h.run(.gitFetch, ["remote": "origin"])
        _ = try await h.run(.gitPull)
        _ = try await h.run(.gitClone, ["url": "https://github.com/a/b.git"])
        _ = try await h.run(.gitRemoteList)
        _ = try await h.run(.gitRemoteSet, ["name": "upstream", "url": "https://github.com/a/b.git"])
        _ = try await h.run(.gitRemoteRemove, ["name": "upstream"])
        _ = try await h.run(.gitReadSettings)
        #expect(h.asked.isEmpty)
        #expect(h.fake.requests(GitCommitRequest.self).first?.all == true)

        // Bad arguments refused before host
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitStage, ["paths": []]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitCommit, ["message": "   "]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitRemoteSet, ["name": "https://github.com/a/b.git", "url": "https://github.com/a/b.git"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitRemoteSet, ["name": "origin", "url": "https://user:tok@github.com/a/b.git"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitFetch, ["remote": "https://github.com/a/b.git"]) }

        // Push asks every time, resolves checked-out branch, forwards url
        _ = try await h.run(.gitPush, ["remote": "origin", "url": "https://github.com/me/repo.git"])
        let pushCard = try #require(h.asked.last)
        #expect(pushCard.detail == .gitPush(remote: "origin", branch: "main"))
        #expect(!pushCard.allowsSessionScope && pushCard.reason.contains("https://github.com/me/repo.git"))
        #expect(h.fake.requests(GitPushRequest.self).last?.branch == "main")

        // github.com token is refused before asking; other host asks and redacts token on wire
        await #expect(throws: ToolArgumentError.self) {
            _ = try await h.run(.gitSaveCredential, ["host": "github.com", "username": "u", "token": "ghp_secret"])
        }
        _ = try await h.run(.gitSaveCredential, ["host": "codeberg.org", "username": "u", "token": "tok_secret"])
        let credCard = try #require(h.asked.last)
        #expect(!credCard.reason.contains("tok_secret"))
        let wire = EventRelay.approvalPayload(credCard)
        #expect(wire["arguments"]?.stringValue?.contains("tok_secret") == false)

        // Declined push never hits host
        h.fake.clearRequests()
        h.setDecision(.deny(reason: "no"))
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.gitPush, ["branch": "main"]) }
        #expect(h.fake.requests(GitPushRequest.self).isEmpty)
    }

    // MARK: Force push with lease

    @Test
    func `force_with_lease fetches comparison, asks in every mode when commits lost, or falls back to ordinary push`() async throws {
        let diverged = GitBranchComparison(
            branch: "main",
            local: String(repeating: "b", count: 40),
            localSubject: "Rewritten",
            remote: String(repeating: "a", count: 40),
            pushURL: "https://github.com/me/clock.git",
            remoteOnly: [GitCommitSummary(commit: String(repeating: "a", count: 40), subject: "Remote work")],
            remoteOnlyCount: 1,
        )
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let h = try ToolHarness(mode: mode, decision: .approve(.once))
            defer { h.remove() }
            try h.fake.onTask(.gitFetch, taskID: "f1", events: [
                ("result", .object(["remote": .string("origin"), "comparison": ApelinCore.JSONValue(encoding: diverged)])),
                stateEvent(.succeeded),
            ])
            h.fake.on(.gitPush, reply: TaskHandle(taskID: TaskID("p1"), kind: .environment))
            let origAttach = h.fake
            origAttach.on(.environmentAttach) { req in
                let r = try req.decode(EnvironmentAttachRequest.self)
                if r.taskID.rawValue == "f1" {
                    return try (batch("f1", [("result", .object(["remote": .string("origin"), "comparison": ApelinCore.JSONValue(encoding: diverged)])), stateEvent(.succeeded)]), [])
                }
                return (batch("p1", [("result", .object(["remote": .string("origin"), "branch": .string("main"), "commit": .string(diverged.local), "from": .string(diverged.remote!), "forced": .bool(true)])), stateEvent(.succeeded)]), [])
            }
            let out = try await h.text(.gitPush, ["force_with_lease": true])
            let card = try #require(h.asked.last)
            #expect(!card.allowsSessionScope)
            if case let .forcePush(force) = card.detail {
                #expect(force.expectedCommit == diverged.remote && force.localCommit == diverged.local && force.overwrittenCount == 1)
            } else {
                Issue.record("expected forcePush detail in \(mode)")
            }
            #expect(try h.fake.requests(GitPushRequest.self).last?.forceWithLease == GitPushLease(expectedCommit: #require(diverged.remote), localCommit: diverged.local))
            #expect(out.contains("Forced:"))
        }

        // Nothing lost -> unforced push without lease; mismatched URL refused before asking
        let h2 = try ToolHarness(mode: .relaxed)
        defer { h2.remove() }
        let out = try await h2.text(.gitPush, ["force_with_lease": true])
        #expect(h2.asked.isEmpty && h2.fake.requests(GitPushRequest.self).last?.forceWithLease == nil)
        #expect(out.contains("without force"))

        try h2.fake.on(.environmentAttach, reply: batch("git-fetch", [
            ("result", .object(["remote": .string("origin"), "comparison": ApelinCore.JSONValue(encoding: diverged)])),
            stateEvent(.succeeded),
        ]))
        await #expect(throws: ToolFailure.self) {
            _ = try await h2.run(.gitPush, ["force_with_lease": true, "url": "https://github.com/other/repo.git"])
        }
        #expect(h2.asked.isEmpty)
    }

    // MARK: Squash & reset to remote

    @Test
    func `git_squash previews first, asks in Confirm, notes published commits, and validates arguments`() async throws {
        let preview = GitSquashResponse(
            branch: "main",
            previousHead: String(repeating: "d", count: 40),
            base: String(repeating: "a", count: 40),
            commits: [GitCommitSummary(commit: String(repeating: "d", count: 40), subject: "Fix")],
            count: 2,
            upstream: "origin/main",
            published: 1,
        )
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        h.fake.on(.gitSquash) { req in
            let r = try req.decode(GitSquashRequest.self)
            var resp = preview
            if r.preview != true {
                resp.commit = String(repeating: "e", count: 40)
            }
            return (resp, [])
        }

        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitSquash, ["message": "m"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitSquash, ["count": 2, "base": "abc", "message": "m"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitSquash, ["count": 2, "message": "  "]) }

        let out = try await h.text(.gitSquash, ["count": 2, "message": "Combine"])
        let card = try #require(h.asked.last)
        #expect(!card.allowsSessionScope && card.reason.contains("forced push"))
        #expect(out.contains("force_with_lease"))
        let reqs = h.fake.requests(GitSquashRequest.self)
        #expect(reqs.count == 2 && reqs[0].preview == true && reqs[1].preview == nil && reqs[1].expectedHead == preview.previousHead)

        // Declined never executes squash
        h.fake.clearRequests()
        h.setDecision(.deny(reason: "no"))
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.gitSquash, ["count": 2, "message": "Combine"]) }
        #expect(h.fake.requests(GitSquashRequest.self).map(\.preview) == [true])
    }

    @Test
    func `git_reset_to_remote asks in every mode, skips when upToDate, and never executes if declined`() async throws {
        func preview(upToDate: Bool) -> GitResetPreview {
            GitResetPreview(
                remote: "origin",
                url: "https://github.com/me/clock.git",
                branch: "main",
                remoteCommit: String(repeating: "b", count: 40),
                remoteSubject: "Remote tip",
                head: String(repeating: "a", count: 40),
                currentBranch: "main",
                unrelatedHistories: false,
                lostCommitCount: upToDate ? 0 : 1,
                lostCommits: upToDate ? [] : [GitCommitLine(commit: String(repeating: "a", count: 40), subject: "Local")],
                changedFileCount: 0,
                changedFiles: [],
                overwrittenFileCount: 0,
                overwrittenFiles: [],
                projectFile: .repository,
                upToDate: upToDate,
            )
        }
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let h = try ToolHarness(mode: mode, decision: .approve(.once))
            defer { h.remove() }
            h.fake.on(.gitResetPreview, reply: TaskHandle(taskID: TaskID("rp"), kind: .environment))
            h.fake.on(.gitResetToRemote, reply: TaskHandle(taskID: TaskID("rr"), kind: .environment))
            let p = preview(upToDate: false)
            h.fake.on(.environmentAttach) { req in
                let r = try req.decode(EnvironmentAttachRequest.self)
                if r.taskID.rawValue == "rp" {
                    return try (batch("rp", [("result", ApelinCore.JSONValue(encoding: p)), stateEvent(.succeeded)]), [])
                }
                return (batch("rr", [("result", .object(["branch": .string("main"), "commit": .string(p.remoteCommit), "backupBranch": .string("apelin-backup/1")])), stateEvent(.succeeded)]), [])
            }
            let out = try await h.text(.gitResetToRemote, ["remote": "origin"])
            #expect(h.asked.count == 1 && !h.asked[0].allowsSessionScope)
            #expect(out.contains("apelin-backup/1"))
        }

        // Up-to-date answers without asking
        let h2 = try ToolHarness(mode: .confirm)
        defer { h2.remove() }
        try h2.fake.onTask(.gitResetPreview, taskID: "rp2", events: [("result", ApelinCore.JSONValue(encoding: preview(upToDate: true))), stateEvent(.succeeded)])
        await #expect(throws: ToolArgumentError.self) { _ = try await h2.run(.gitResetToRemote, [:]) }
        #expect(h2.asked.isEmpty)
    }

    // MARK: GitHub repository & issue creation

    @Test
    func `repository and issue creation validate before asking, ask in Confirm, and run in Relaxed/Full`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }

        // Refused before asking
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitCreateRepository, ["name": "clock"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitCreateRepository, ["name": "bad/name", "visibility": "private"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitCreateIssue, ["repository": "owngoal-dev/Apelin", "title": "Bug", "body": "Details"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitCreateIssue, ["repository": "not-a-repo", "title": "Bug", "body": "Details"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.gitCreateIssue, ["repository": "me/app", "title": "Bug", "body": .string("Token ghp_" + String(repeating: "a", count: 36))]) }
        #expect(h.asked.isEmpty)

        // Valid calls ask with non-session scope and send exact wire request
        let repoOut = try await h.text(.gitCreateRepository, ["name": "clock", "visibility": "private", "owner": "myorg"])
        #expect(repoOut.contains("myorg/clock"))
        #expect(h.asked.last?.allowsSessionScope == false)

        let issueOut = try await h.text(.gitCreateIssue, ["repository": "me/clock", "title": "Crash on tap", "body": "Steps to reproduce."])
        #expect(issueOut.contains("me/clock") && h.asked.last?.allowsSessionScope == false)
        #expect(h.fake.requests(GitIssueCreateRequest.self).last?.title == "Crash on tap")

        // Relaxed and Full run without asking
        for mode in [ApprovalMode.relaxed, .full] {
            let h2 = try ToolHarness(mode: mode)
            defer { h2.remove() }
            _ = try await h2.run(.gitCreateRepository, ["name": "clock", "visibility": "public"])
            _ = try await h2.run(.gitCreateIssue, ["repository": "me/clock", "title": "Hi", "body": "Body"])
            #expect(h2.asked.isEmpty)
        }
    }
}
