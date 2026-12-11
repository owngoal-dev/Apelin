@testable import ApelinGit
import Foundation
import XCTest

/// Squash on the checked-out branch (owner, 2026-10-31).
final class GitSquashTests: XCTestCase {
    private func repository() throws -> (GitRepository, [String]) {
        let repository = try makeRepo("apelin-squash")
        var commits = try [commit(["README": "one\n"], in: repository, message: "First")]
        for (index, name) in ["Two", "Three", "Four", "Five"].enumerated() {
            try commits.append(commit(["File\(index).txt": "\(index)\n"], in: repository, message: name))
        }
        return (repository, commits)
    }

    func testThreeCommitsBecomeOneWithTheSameFiles() throws {
        let (repository, commits) = try repository()
        let plan = try repository.squashPlan(.count(3))
        let expected = GitSquashPlan(
            branch: "main", head: commits[4], base: commits[1],
            commits: [GitLogEntry(commit: commits[4], subject: "Five"), GitLogEntry(commit: commits[3], subject: "Four"), GitLogEntry(commit: commits[2], subject: "Three")],
            count: 3, upstream: nil, published: 0,
        )
        XCTAssertEqual(plan, expected)
        XCTAssertEqual(try repository.squashPlan(.commit(String(commits[1].prefix(7)))), plan)
        XCTAssertEqual(repository.head().commit, commits[4])

        let result = try repository.squash(base: commits[1], expectedHead: commits[4], message: "Add three files", author: testAuthor)
        XCTAssertEqual(result.plan, plan)
        XCTAssertEqual(repository.head(), GitHead(branch: "main", commit: result.commit))
        XCTAssertEqual(try repository.status(), [])
        XCTAssertEqual(read("File3.txt", in: repository.workdir), "3\n")
        let squashed = try repository.squashPlan(.count(2))
        XCTAssertEqual(squashed.commits.map(\.subject), ["Add three files", "Two"])
        XCTAssertEqual(squashed.base, commits[0])

        let reflog = try XCTUnwrap(read(".git/logs/refs/heads/main", in: repository.workdir))
        XCTAssertTrue(reflog.contains("\(commits[4]) \(result.commit)") && reflog.contains("squash: 3 commits after \(commits[1].prefix(7)) into one"), reflog)
    }

    func testASquashIsRefusedAndChangesNothing() throws {
        let (repository, commits) = try repository()
        let cases: [(GitError.Kind, String, () throws -> Any)] = [
            (.headChanged, "is at \(commits[4]) now", { try repository.squash(base: commits[1], expectedHead: commits[3], message: "x", author: testAuthor) }),
            (.conflict, "one commit after", { try repository.squash(base: commits[3], expectedHead: commits[4], message: "x", author: testAuthor) }),
            (.conflict, "no commit after", { try repository.squashPlan(.commit(commits[4])) }),
            (.conflict, "two or more", { try repository.squashPlan(.count(1)) }),
            (.conflict, "no commit 5 back", { try repository.squashPlan(.count(5)) }),
            (.invalid, "full commit IDs", { try repository.squash(base: String(commits[1].prefix(7)), expectedHead: commits[4], message: "x", author: testAuthor) }),
            (.invalid, "message is empty", { try repository.squash(base: commits[1], expectedHead: commits[4], message: " \n", author: testAuthor) }),
            (.notFound, "no commit", { try repository.squashPlan(.commit("1234567")) }),
            (.invalid, "not a commit ID", { try repository.squashPlan(.commit("HEAD~2")) }),
        ]
        for (kind, words, action) in cases {
            assertGitError(kind, containing: [words], action)
            XCTAssertEqual(repository.head().commit, commits[4])
        }

        // Tracked changes block squash; untracked files do not.
        try write("changed\n", "README", in: repository.workdir)
        assertGitError(.conflict, containing: ["changes not committed (README)"]) { try repository.squashPlan(.count(2)) }
        XCTAssertEqual(repository.head().commit, commits[4])
        try write("one\n", "README", in: repository.workdir)
        try write("scratch\n", "notes.txt", in: repository.workdir)
        XCTAssertEqual(try repository.squashPlan(.count(2)).count, 2)
    }

    func testABaseThatIsNotAnAncestorIsRefused() throws {
        let (repository, commits) = try repository()
        let other = try makeRepo("apelin-squash")
        let foreign = try commit(["Other.txt": "other\n"], in: other, message: "Elsewhere")
        try repository.addRemote("other", url: other.workdir.path)
        _ = try repository.fetch(remote: "other")
        assertGitError(.conflict, containing: ["is not an ancestor"]) { try repository.squash(base: foreign, expectedHead: commits[4], message: "x", author: testAuthor) }
        XCTAssertEqual(repository.head().commit, commits[4])
    }

    func testAPlanSaysHowManyCommitsTheUpstreamHas() throws {
        let (repository, commits) = try repository()
        let bare = scratch("apelin-squash-remote")
        try GitRepository.createBare(at: bare)
        try repository.addRemote("origin", url: bare.path)
        try repository.createBranch("published", at: commits[3])
        _ = try repository.push(branch: "published")
        try repository.setLocalConfigValue("origin", for: "branch.main.remote")
        try repository.setLocalConfigValue("refs/heads/published", for: "branch.main.merge")
        _ = try repository.fetch()
        let plan = try repository.squashPlan(.count(3))
        XCTAssertEqual(plan.upstream, "origin/published")
        XCTAssertEqual(plan.published, 2)
    }
}
