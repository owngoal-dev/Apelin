@testable import ApelinGit
import Foundation
import XCTest

/// "Remote wins" (issue #32) against a bare repository on disk.
final class GitResetTests: XCTestCase {
    private let stamp = Date(timeIntervalSince1970: 1_793_448_000)

    private func remote() throws -> TestRemote {
        try makeRemote(commits: [
            (["README": "theirs\n", "Sources/Tweak.m": "// theirs\n"], "Their first"),
            (["notes.txt": "theirs\n"], "Their notes"),
        ], prefix: "apelin-reset")
    }

    private func project(in remote: TestRemote) throws -> (GitRepository, [String]) {
        let project = try GitRepository.create(at: remote.dir("project"))
        let first = try commit(["README": "mine\n", "Mine.m": "// mine\n"], in: project, message: "My first")
        let second = try commit(["Mine.m": "// mine, again\n"], in: project, message: "My second")
        return (project, [first, second])
    }

    func testUnrelatedHistoriesAreReplacedAndEverythingLostIsSaved() throws {
        let remote = try remote()
        let (project, mineCommits) = try project(in: remote)
        let mine = mineCommits[1]
        try project.addRemote("origin", url: remote.url)
        for (path, text) in [
            ("Mine.m", "// mine, unsaved\n"), ("Staged.m", "staged\n"), ("notes.txt", "my notes\n"),
            ("Scratch.txt", "keep me\n"), (".git/info/exclude", "build/\n"), ("build/out.o", "object\n"),
        ] {
            try write(text, path, in: project.workdir)
        }
        try project.stage(["Staged.m"])

        XCTAssertEqual(try project.fetchBranch(remote: "origin", branch: nil), "main")
        let plan = try project.resetPlan(remote: "origin", branch: "main")
        let theirs = try XCTUnwrap(remote.seed.head().commit)
        XCTAssertEqual(plan, GitResetPlan(
            remote: "origin", branch: "main", remoteCommit: theirs, remoteSubject: "Their notes", head: mine, currentBranch: "main",
            unrelatedHistories: true, lostCommitCount: 2,
            lostCommits: [GitLogEntry(commit: mineCommits[1], subject: "My second"), GitLogEntry(commit: mineCommits[0], subject: "My first")],
            changedFiles: [GitStatusItem(path: "Mine.m", index: " ", worktree: "M"), GitStatusItem(path: "Staged.m", index: "A", worktree: " ")],
            overwrittenFiles: ["notes.txt"], upToDate: false,
        ))

        let result = try project.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: theirs, expectedHead: mine, backupAuthor: testAuthor, now: stamp)
        let backup = try XCTUnwrap(result.backupBranch)
        XCTAssertTrue(backup.hasPrefix("apelin-backup/"), backup)
        XCTAssertEqual(result, GitResetResult(branch: "main", commit: theirs, previousHead: mine, backupBranch: backup))

        XCTAssertEqual(project.head(), GitHead(branch: "main", commit: theirs))
        for (path, expected) in [("README", "theirs\n"), ("notes.txt", "theirs\n"), ("Sources/Tweak.m", "// theirs\n"), ("Mine.m", nil), ("Scratch.txt", "keep me\n"), ("build/out.o", "object\n")] as [(String, String?)] {
            XCTAssertEqual(read(path, in: project.workdir), expected, path)
        }
        let left = try project.status()
        XCTAssertTrue(left.contains(GitStatusItem(path: "Scratch.txt", index: "?", worktree: "?")) && left.allSatisfy { $0.index == "?" }, "\(left)")
        XCTAssertEqual(project.localConfigValue("branch.main.remote"), "origin")

        let savedFiles = try XCTUnwrap(project.commit(ofBranch: backup))
        for (path, expected) in [("Mine.m", "// mine, unsaved\n"), ("Staged.m", "staged\n"), ("notes.txt", "my notes\n"), ("README", "mine\n")] {
            XCTAssertEqual(try project.fileContents(path, inCommit: savedFiles).map { String(decoding: $0, as: UTF8.self) }, expected, path)
        }
        XCTAssertNil(try project.fileContents("Scratch.txt", inCommit: savedFiles))
        XCTAssertNotEqual(savedFiles, mine)
    }

    func testADivergedBranchLosesOnlyItsOwnCommitsAndACleanOneNeedsNoBackupCommit() throws {
        let remote = try remote()
        let project = try GitRepository.create(at: remote.dir("project"))
        try project.addRemote("origin", url: remote.url)
        _ = try project.pull()
        let mine = try commit(["Mine.m": "// mine\n"], in: project, message: "Mine")
        try pushCommit(["README": "theirs, later\n"], in: remote.seed, message: "Their third")

        _ = try project.fetchBranch(remote: "origin", branch: "main")
        let plan = try project.resetPlan(remote: "origin", branch: "main")
        XCTAssertFalse(plan.unrelatedHistories)
        XCTAssertEqual(plan.lostCommits.map(\.subject), ["Mine"])
        XCTAssertEqual(plan.changedFiles, [])
        let result = try project.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: plan.remoteCommit, expectedHead: mine, backupAuthor: testAuthor, now: stamp)
        XCTAssertEqual(result.backupBranch, "apelin-backup/" + Self.formatted(stamp))
        XCTAssertEqual(try project.commit(ofBranch: XCTUnwrap(result.backupBranch)), mine)
        XCTAssertEqual(read("README", in: project.workdir), "theirs, later\n")

        XCTAssertTrue(try project.resetPlan(remote: "origin", branch: "main").upToDate)
        let again = try project.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: plan.remoteCommit, expectedHead: plan.remoteCommit, backupAuthor: testAuthor, now: stamp)
        XCTAssertEqual(again.backupBranch, "apelin-backup/" + Self.formatted(stamp) + "-2")
    }

    func testAMovedRemoteOrHEADChangesNothing() throws {
        let remote = try remote()
        let (project, mineCommits) = try project(in: remote)
        let mine = mineCommits[1]
        try project.addRemote("origin", url: remote.url)
        try write("// unsaved\n", "Mine.m", in: project.workdir)
        _ = try project.fetchBranch(remote: "origin", branch: "main")
        let shown = try project.resetPlan(remote: "origin", branch: "main")

        try pushCommit(["README": "moved\n"], in: remote.seed, message: "Moved")
        _ = try project.fetchBranch(remote: "origin", branch: "main")
        assertGitError(.conflict) { try project.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: shown.remoteCommit, expectedHead: mine, backupAuthor: testAuthor) }
        let moved = try project.resetPlan(remote: "origin", branch: "main")
        assertGitError(.conflict) { try project.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: moved.remoteCommit, expectedHead: nil, backupAuthor: testAuthor) }
        XCTAssertEqual(project.head().commit, mine)
        XCTAssertEqual(read("Mine.m", in: project.workdir), "// unsaved\n")
        XCTAssertEqual(try GitRemote.branches(url: project.workdir.path, prefix: "apelin-backup/"), [])
    }

    func testAnotherBranchCheckedOutStaysAndAnUntouchedRepositoryNeedsNoBackup() throws {
        let remote = try remote()
        let theirs = try XCTUnwrap(remote.seed.head().commit)

        let fresh = try GitRepository.create(at: remote.dir("fresh"))
        try fresh.addRemote("origin", url: remote.url)
        _ = try fresh.fetchBranch(remote: "origin", branch: "main")
        let plan = try fresh.resetPlan(remote: "origin", branch: "main")
        XCTAssertNil(plan.head)
        XCTAssertEqual(plan.lostCommitCount, 0)
        let result = try fresh.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: theirs, expectedHead: nil, backupAuthor: testAuthor)
        XCTAssertNil(result.backupBranch)
        XCTAssertEqual(fresh.head(), GitHead(branch: "main", commit: theirs))

        let other = try GitRepository.create(at: remote.dir("other"), initialBranch: "work")
        let work = try commit(["Work.m": "// work\n"], in: other, message: "Work")
        try other.addRemote("origin", url: remote.url)
        _ = try other.fetchBranch(remote: "origin", branch: "main")
        let switching = try other.resetPlan(remote: "origin", branch: "main")
        XCTAssertEqual(switching.currentBranch, "work")
        XCTAssertEqual(switching.lostCommitCount, 0)
        _ = try other.reset(toRemote: "origin", branch: "main", expectedRemoteCommit: theirs, expectedHead: work, backupAuthor: testAuthor)
        XCTAssertEqual(other.head(), GitHead(branch: "main", commit: theirs))
        XCTAssertEqual(other.commit(ofBranch: "work"), work)
    }

    func testANameThatIsNoBranchOrRemoteIsRefused() throws {
        let remote = try remote()
        let (project, _) = try project(in: remote)
        try project.addRemote("origin", url: remote.url)
        XCTAssertThrowsError(try project.fetchBranch(remote: "origin", branch: "-x"))
        XCTAssertThrowsError(try project.fetchBranch(remote: "../x", branch: "main"))
        assertGitError(.notFound) { try project.resetPlan(remote: "origin", branch: "missing") }
    }

    private static func formatted(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
