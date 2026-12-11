import ApelinCore
@testable import ApelinEnvironment
@testable import ApelinGit
@testable import ApelinProtocol
import Foundation
import XCTest

final class DistributionReleaseTests: XCTestCase {
    private static let roothideName = "com.example.tweak_1.0_iphoneos-arm64e.deb"
    private static let rootlessName = "com.example.tweak_1.0_iphoneos-arm64.deb"

    private func makeFixture(signedIn: Bool = true, commit: String? = "First", push: Bool = true) throws -> DistributionFixture {
        let fixture = try DistributionFixture(self, signedIn: signedIn, releaseRepo: "someone/tweak", initialCommit: commit)
        if push, commit != nil {
            try fixture.push()
        }
        return fixture
    }

    func testReleaseCreatesDraftUploadsAndPublishesIdempotently() async throws {
        let fixture = try makeFixture(), files = try fixture.both(), log = EventLog()
        let result = try await fixture.release(fixture.releaseRequest(files, notes: "First release."), log: log)

        XCTAssertEqual(log.events.filter { $0.0 == "stage" }.compactMap { $0.1?["stage"]?.stringValue }, ["fetching", "checking", "uploading", "releasing"])
        XCTAssertEqual(result, DistributionReleaseResult(
            repository: "someone/tweak", tag: "v1.0", commit: fixture.head, url: "https://github.com/someone/tweak/releases/tag/v1.0",
            uploaded: [Self.roothideName, Self.rootlessName], skipped: [], checksums: "added", created: true,
        ))

        let changes = fixture.github.changes
        XCTAssertEqual(changes.first, "POST /repos/someone/tweak/releases"); XCTAssertEqual(changes.last, "PATCH /repos/someone/tweak/releases/101")
        XCTAssertEqual(changes.filter { $0.hasPrefix("UPLOAD") }.count, 3)
        let create = try XCTUnwrap(fixture.github.requests.first { $0.method == "POST" }?.body)
        XCTAssertEqual(create["tag_name"] as? String, "v1.0"); XCTAssertEqual(create["target_commitish"] as? String, fixture.head)
        XCTAssertEqual(create["draft"] as? Bool, true); XCTAssertEqual(create["prerelease"] as? Bool, false); XCTAssertEqual(create["body"] as? String, "First release.")
        let publish = try XCTUnwrap(fixture.github.requests.last { $0.method == "PATCH" }?.body)
        XCTAssertEqual(publish["draft"] as? Bool, false); XCTAssertEqual(publish["prerelease"] as? Bool, false); XCTAssertEqual(publish["make_latest"] as? String, "true")

        let release = try XCTUnwrap(fixture.github.releases.first { $0.tag == "v1.0" })
        XCTAssertFalse(release.draft); XCTAssertFalse(release.prerelease); XCTAssertEqual(fixture.github.tags["v1.0"]?.sha, fixture.head)
        XCTAssertEqual(release.assets.map(\.name), [Self.roothideName, Self.rootlessName, "SHA256SUMS"])
        XCTAssertEqual(release.assets[0].contentType, "application/vnd.debian.binary-package"); XCTAssertEqual(release.assets[0].bytes, try Data(contentsOf: files[0]))
        let expectedSums = try [(Self.rootlessName, files[1]), (Self.roothideName, files[0])].map { try "\(sha256Tag($1).dropFirst(7))  \($0)\n" }.joined()
        XCTAssertEqual(try String(decoding: XCTUnwrap(release.assets.last).bytes, as: UTF8.self), expectedSums)
        XCTAssertEqual(release.assets.last?.contentType, "text/plain")

        let before = fixture.github.changes.count, again = try await fixture.release(fixture.releaseRequest(files))
        XCTAssertEqual(again, DistributionReleaseResult(
            repository: "someone/tweak", tag: "v1.0", commit: fixture.head, url: "https://github.com/someone/tweak/releases/tag/v1.0",
            uploaded: [], skipped: [Self.roothideName, Self.rootlessName], checksums: "unchanged", created: false,
        ))
        XCTAssertEqual(fixture.github.changes.count, before)
    }

    func testCommitAndTagChecks() async throws {
        // Unpushed commit refused without touching remotes or fetch refs; succeeds after push.
        let fixture = try makeFixture(); try fixture.commit("Not pushed"); let files = try fixture.both()
        await assertApelinErrorAsync(.conflict, reason: .notPushed, containing: "is on no branch of someone/tweak") { try await fixture.release(fixture.releaseRequest(files)) }
        XCTAssertEqual(fixture.github.requests.map(\.path), ["/repos/someone/tweak"]); XCTAssertEqual(try fixture.repository?.remotes().map(\.name), ["origin"])
        let projectPath = try XCTUnwrap(fixture.project?.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectPath + "/.git/FETCH_HEAD"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectPath + "/.git/refs/apelin"))
        try fixture.push()
        let pushedRes = try await fixture.release(fixture.releaseRequest(files)); XCTAssertEqual(pushedRes.commit, fixture.head)

        // Non-default branch accepted; empty project and moved HEAD refused.
        let branched = try makeFixture(), branchCommit = try branched.commit("Released from a branch")
        try branched.repository?.createBranch("release", at: branchCommit); try branched.push("release")
        let branchRes = try await branched.release(branched.releaseRequest(branched.both(), commit: branchCommit))
        XCTAssertEqual(branchRes.commit, branchCommit); XCTAssertEqual(branched.github.tags["v1.0"]?.sha, branchCommit)

        let empty = try makeFixture(commit: nil, push: false)
        await assertApelinErrorAsync(.conflict, reason: .notPushed, containing: "has no commit yet") { try await empty.release(empty.releaseRequest([empty.build()])) }
        let movedHead = try makeFixture()
        await assertApelinErrorAsync(.conflict, reason: .headChanged) { try await movedHead.release(movedHead.releaseRequest(movedHead.both(), commit: String(repeating: "a", count: 40))) }
        XCTAssertTrue(movedHead.github.requests.isEmpty)

        // Tag at another commit refused; annotated tag followed; mismatched/invalid package tags refused.
        let movedTag = try makeFixture(); movedTag.github.tags["v1.0"] = ("commit", String(repeating: "b", count: 40))
        await assertApelinErrorAsync(.conflict, containing: "names bbbbbbb, not \(movedTag.head.prefix(7))") { try await movedTag.release(movedTag.releaseRequest(movedTag.both())) }
        XCTAssertEqual(movedTag.github.changes, [])

        let annotated = try makeFixture(), tagSHA = String(repeating: "c", count: 40)
        annotated.github.tags["v1.0"] = ("tag", tagSHA); annotated.github.tagObjects[tagSHA] = annotated.head
        let annRes = try await annotated.release(annotated.releaseRequest(annotated.both()))
        XCTAssertEqual(annRes.uploaded.count, 2); XCTAssertEqual(annotated.github.tags["v1.0"]?.type, "tag")

        let bad = try makeFixture()
        let cases: [(DistributionReleaseRequest, ApelinError.Code, String)] = try [
            (bad.releaseRequest(bad.both(), tag: "v1.1"), .conflict, "their tag is v1.0, not v1.1"),
            (bad.releaseRequest([bad.build(version: "1.0"), bad.build(version: "1.1")]), .badRequest, "one package at one version"),
            (bad.releaseRequest([bad.build("com.example.a"), bad.build("com.example.b")]), .badRequest, "one package at one version"),
            (bad.releaseRequest([bad.build(version: "1.0~beta1")]), .badRequest, "cannot name a release"),
            (bad.releaseRequest([bad.build("com.example.c++")]), .badRequest, "GitHub renames"),
        ]
        for (req, code, words) in cases {
            await assertApelinErrorAsync(code, containing: words) { try await bad.release(req) }
        }
        XCTAssertEqual(bad.github.changes, [])
    }

    func testExistingReleasesDraftsConflictsLatestAndPrerelease() async throws {
        // Published release: keeps notes (with warning), skips matching asset, hashes undigested third-party deb, replaces SHA256SUMS without PATCH.
        let pub = try makeFixture(), files = try pub.both()
        let other = pub.github.asset("notes.deb", Data("someone else's".utf8), digested: false)
        try pub.github.releases.append(.init(
            id: 50, tag: "v1.0", target: pub.head, body: "Written on GitHub.", draft: false,
            assets: [pub.github.asset(Self.roothideName, Data(contentsOf: files[0])), other, pub.github.asset("SHA256SUMS", Data("old\n".utf8))],
        ))
        pub.github.tags["v1.0"] = ("commit", pub.head)
        let pubRes = try await pub.release(pub.releaseRequest(files, notes: "Ignored."))
        XCTAssertEqual(pubRes.uploaded, [Self.rootlessName]); XCTAssertEqual(pubRes.skipped, [Self.roothideName]); XCTAssertEqual(pubRes.checksums, "replaced")
        XCTAssertFalse(pubRes.created); XCTAssertEqual(pubRes.warnings, ["The release v1.0 had notes of its own already, which were kept."])
        let release = try XCTUnwrap(pub.github.releases.first { $0.tag == "v1.0" })
        XCTAssertEqual(release.body, "Written on GitHub."); XCTAssertEqual(release.assets.map(\.name), [Self.roothideName, "notes.deb", Self.rootlessName, "SHA256SUMS"])
        let sums = try String(decoding: XCTUnwrap(release.assets.last).bytes, as: UTF8.self)
        XCTAssertEqual(sums.split(separator: "\n").map { String($0.split(separator: " ").last ?? "") }, [Self.rootlessName, Self.roothideName, "notes.deb"])
        XCTAssertTrue(sums.contains(DistributionService.digest(Data("someone else's".utf8)).dropFirst(7))); XCTAssertEqual(pub.github.downloads, [other.id])
        XCTAssertFalse(pub.github.changes.contains { $0.hasPrefix("PATCH") })

        // Draft release: found by listing, starter asset deleted, notes added, target updated, published.
        let draftFix = try makeFixture(), unfinished = draftFix.github.asset(Self.roothideName, Data(), state: "starter")
        draftFix.github.releases += [.init(id: 7, tag: "v0.9", target: "main", draft: false), .init(id: 50, tag: "v1.0", target: "main", draft: true, assets: [unfinished])]
        let draftRes = try await draftFix.release(draftFix.releaseRequest(draftFix.both(), notes: "Now with notes."))
        XCTAssertFalse(draftRes.created); XCTAssertEqual(draftRes.uploaded, [Self.roothideName, Self.rootlessName])
        XCTAssertTrue(draftFix.github.changes.contains("DELETE /repos/someone/tweak/releases/assets/\(unfinished.id)"))
        let publishedDraft = try XCTUnwrap(draftFix.github.releases.first { $0.tag == "v1.0" })
        XCTAssertFalse(publishedDraft.draft); XCTAssertEqual(publishedDraft.target, draftFix.head); XCTAssertEqual(publishedDraft.body, "Now with notes.")
        XCTAssertEqual(draftFix.github.releases.count, 2)

        // Conflicts: differing bytes, duplicate drafts, immutable published release — all upload nothing.
        let diff = try makeFixture()
        diff.github.releases.append(.init(id: 50, tag: "v1.0", target: diff.head, draft: true, assets: [diff.github.asset(Self.rootlessName, Data("other bytes".utf8))]))
        await assertApelinErrorAsync(.conflict, containing: "holds \(Self.rootlessName) already, with other contents") { try await diff.release(diff.releaseRequest(diff.both())) }
        XCTAssertEqual(diff.github.changes, [])

        let two = try makeFixture()
        two.github.releases += [.init(id: 50, tag: "v1.0", target: "main", draft: true), .init(id: 51, tag: "v1.0", target: "main", draft: true)]
        await assertApelinErrorAsync(.conflict, containing: "2 draft releases of v1.0") { try await two.release(two.releaseRequest(two.both())) }
        XCTAssertEqual(two.github.changes, [])

        let imm = try makeFixture(), immFiles = try imm.both()
        try imm.github.releases.append(.init(id: 50, tag: "v1.0", target: imm.head, draft: false, immutable: true, assets: [imm.github.asset(Self.roothideName, Data(contentsOf: immFiles[0]))]))
        imm.github.tags["v1.0"] = ("commit", imm.head)
        await assertApelinErrorAsync(.conflict, containing: "published and immutable") { try await imm.release(imm.releaseRequest(immFiles)) }
        XCTAssertEqual(imm.github.changes, [])

        // make_latest respects version ordering; published prerelease warns and stays prerelease.
        let ord = try makeFixture()
        ord.github.releases.append(.init(id: 9, tag: "v2.0", target: "main", draft: false)); ord.github.latestTag = "v2.0"
        _ = try await ord.release(ord.releaseRequest(ord.both())); XCTAssertEqual(ord.github.releases.first { $0.tag == "v1.0" }?.makeLatest, "false")
        ord.github.releases.append(.init(id: 10, tag: "v0.5", target: "main", draft: false)); ord.github.latestTag = "v0.5"
        _ = try await ord.release(ord.releaseRequest(ord.both(version: "1.1"))); XCTAssertEqual(ord.github.releases.first { $0.tag == "v1.1" }?.makeLatest, "true")

        let pre = try makeFixture()
        pre.github.releases.append(.init(id: 50, tag: "v1.0", target: pre.head, draft: false, prerelease: true)); pre.github.tags["v1.0"] = ("commit", pre.head)
        let preRes = try await pre.release(pre.releaseRequest(pre.both()))
        XCTAssertTrue(preRes.warnings.contains { $0.contains("pre-release") }); XCTAssertEqual(pre.github.releases.first { $0.tag == "v1.0" }?.prerelease, true)
    }

    func testPrepareRuntimeRefusalsAndRules() async throws {
        let fixture = try makeFixture(), file = try fixture.build(), digest = try sha256Tag(file), project = try XCTUnwrap(fixture.project?.projectID)
        let elsewhere = try fixture.build(project: "another-project"), elsewhereDigest = try sha256Tag(elsewhere)
        let prepareCases: [(DistributionReleaseRequest, ApelinError.Code)] = [
            (.init(projectID: project, repository: "no-owner", files: [file.path], digests: [digest]), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [], digests: []), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [file.path], digests: []), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [file.path], digests: ["sha256:x"]), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: ["/etc/hosts"], digests: [digest]), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [file.path], digests: [digest], tag: "1.0"), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [file.path], digests: [digest], commit: "abc"), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [file.path], digests: [digest], notes: "Built in \(fixture.home.home.path)/x"), .badRequest),
            (.init(projectID: project, repository: "someone/tweak", files: [elsewhere.path], digests: [elsewhereDigest]), .badRequest),
            (.init(projectID: "no-such-project", repository: "someone/tweak", files: [file.path], digests: [digest]), .notFound),
        ]
        prepareCases.forEach { req, code in assertApelinError(code) { try fixture.service.prepareRelease(req) } }
        let unsigned = try makeFixture(signedIn: false, push: false)
        assertApelinError(.denied, reason: .authenticationRequired) { try unsigned.service.prepareRelease(unsigned.releaseRequest([unsigned.build()])) }

        var badDigest = try fixture.releaseRequest(fixture.both()); badDigest.digests[1] = try sha256Tag(fixture.build(marker: 9))
        await assertApelinErrorAsync(.conflict, containing: "the digest its build recorded") { try await fixture.release(badDigest) }
        XCTAssertEqual(fixture.github.changes, [])

        fixture.github.addRepo("tweak", push: false)
        await assertApelinErrorAsync(.denied, containing: "cannot push to someone/tweak") { try await fixture.release(fixture.releaseRequest(fixture.both())) }
        XCTAssertEqual(fixture.github.changes, [])

        fixture.github.addRepo("tweak", push: true)
        var badUpload = FakeGitHub.Release(id: 50, tag: "v1.0", target: "main", draft: true); badUpload.uploadHost = "uploads.example.com"
        fixture.github.releases.append(badUpload)
        await assertApelinErrorAsync(.unavailable, containing: "does not send the sign-in to") { try await fixture.release(fixture.releaseRequest(fixture.both())) }
        XCTAssertFalse(fixture.github.changes.contains { $0.hasPrefix("UPLOAD") })

        // GitHubAPI.releaseCheck error mapping & tag/asset/remote-URL rules.
        let url = try XCTUnwrap(URL(string: "https://api.github.com/x"))
        let invalid = try JSONSerialization.data(withJSONObject: ["message": "Validation Failed", "errors": [["resource": "Release", "code": "already_exists", "field": "tag_name"]]])
        let forbidden = try JSONSerialization.data(withJSONObject: ["message": "Resource not accessible by integration"])
        let missing = try JSONSerialization.data(withJSONObject: ["message": "Not Found"])
        let checkCases: [(Int, Data, String, ApelinError.Code, ApelinError.Reason?, String?)] = [
            (422, invalid, "make the release v1.0", .conflict, nil, "Validation Failed: tag_name already_exists"),
            (403, forbidden, "upload a.deb", .denied, nil, "Resource not accessible by integration"),
            (404, missing, "make the release v1.0", .notFound, nil, nil),
            (401, missing, "make the release v1.0", .denied, .authenticationRequired, nil),
        ]
        for (status, data, doing, code, reason, needle) in checkCases {
            assertApelinError(code, reason: reason, containing: needle) { try GitHubAPI.releaseCheck(XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)), data, doing: doing, on: "a/b") }
        }

        XCTAssertEqual(DistributionReleaseRequest.tag(forVersion: "1.0.2"), "v1.0.2"); XCTAssertEqual(DistributionReleaseRequest.tag(forVersion: "1.0-2"), "v1.0-2")
        ["1:1.0", "1.0~beta", "1.0+git", "1..0", "1.0.", ""].forEach { XCTAssertNil(DistributionReleaseRequest.tag(forVersion: $0), $0) }
        XCTAssertTrue(DistributionReleaseRequest.isAssetName("com.example.tweak_1.0_iphoneos-arm64e.deb"))
        XCTAssertFalse(DistributionReleaseRequest.isAssetName("libc++_1.0_iphoneos-arm64.deb") || DistributionReleaseRequest.isAssetName(".hidden.deb"))
        XCTAssertEqual(GitHubName.fullName(remoteURL: "https://github.com/Someone/Tweak.git"), "Someone/Tweak")
        XCTAssertEqual(GitHubName.fullName(remoteURL: "https://github.com/someone/tweak/"), "someone/tweak")
        ["https://gitlab.com/someone/tweak.git", "https://token@github.com/someone/tweak.git", "https://github.com/someone"].forEach { XCTAssertNil(GitHubName.fullName(remoteURL: $0), $0) }
    }
}
