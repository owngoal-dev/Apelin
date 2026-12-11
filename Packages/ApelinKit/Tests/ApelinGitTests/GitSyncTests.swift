@testable import ApelinGit
import Foundation
import XCTest

/// Fetch, pull, push and clone-into against a local bare repository.
final class GitSyncTests: XCTestCase {
    private func remote() throws -> TestRemote {
        try makeRemote(commits: [
            (["README": "one\n"], "First"),
            (["Sources/main.c": "int main(void) { return 0; }\n"], "Sources"),
        ], prefix: "apelin-sync")
    }

    func testPushRecordsTheUpstream() throws {
        let remote = try remote()
        XCTAssertEqual(remote.seed.localConfigValue("branch.main.remote"), "origin")
        XCTAssertEqual(remote.seed.localConfigValue("branch.main.merge"), "refs/heads/main")
        let previous = remote.seed.head().commit
        let tip = try commit(["README": "two\n"], in: remote.seed, message: "Second")
        XCTAssertEqual(try remote.seed.push(), GitPushResult(remote: "origin", branch: "main", commit: tip, from: previous))
        XCTAssertEqual(try remote.clone(name: "work").head().commit, tip)
    }

    func testPushThatIsNotAFastForwardIsRefused() throws {
        let remote = try remote()
        let other = try remote.clone(name: "work")
        let theirs = try pushCommit(["README": "theirs\n"], in: other, message: "Theirs")
        try commit(["README": "mine\n"], in: remote.seed, message: "Mine")
        assertGitError(.rejected) { try remote.seed.push() }
        XCTAssertEqual(try remote.clone(name: "check").head().commit, theirs)
        assertGitError(.notFound) { try remote.seed.push(branch: "no-such-branch") }
        assertGitError(.invalid) { try remote.seed.push(branch: "-x") }
        assertGitError(.notFound) { try remote.seed.push(remote: "elsewhere") }
    }

    func testFetchMovesOnlyTheRemoteTrackingBranch() throws {
        let remote = try remote()
        let work = try remote.clone(name: "work")
        let old = try XCTUnwrap(work.head().commit)
        let tip = try pushCommit(["README": "two\n"], in: remote.seed, message: "Second")

        let result = try work.fetch()
        XCTAssertEqual(result.remote, "origin")
        XCTAssertEqual(result.updated, [GitRefUpdate(ref: "refs/remotes/origin/main", from: old, to: tip)])
        XCTAssertEqual(work.head().commit, old)
        XCTAssertEqual(read("README", in: work.workdir), "one\n")
        XCTAssertEqual(try work.fetch().updated, [])
    }

    func testPullFastForwardsAndThenIsUpToDate() throws {
        let remote = try remote()
        let work = try remote.clone(name: "work")
        let old = try XCTUnwrap(work.head().commit)
        try write("scratch\n", "notes.txt", in: work.workdir)
        let tip = try pushCommit(["README": "two\n"], in: remote.seed, message: "Second")

        XCTAssertEqual(try work.pull(), GitPullResult(branch: "main", from: old, to: tip, upToDate: false))
        XCTAssertEqual(work.head(), GitHead(branch: "main", commit: tip))
        XCTAssertEqual(read("README", in: work.workdir), "two\n")
        XCTAssertEqual(read("notes.txt", in: work.workdir), "scratch\n")
        XCTAssertEqual(try work.status(), [GitStatusItem(path: "notes.txt", index: "?", worktree: "?")])
        XCTAssertEqual(try work.pull(), GitPullResult(branch: "main", from: tip, to: tip, upToDate: true))
    }

    func testPullOfADivergedBranchChangesNothing() throws {
        let remote = try remote()
        let work = try remote.clone(name: "work")
        let mine = try commit(["Sources/main.c": "mine\n"], in: work, message: "Mine")
        try pushCommit(["README": "theirs\n"], in: remote.seed, message: "Theirs")

        assertGitError(.notFastForward) { try work.pull() }
        XCTAssertEqual(work.head().commit, mine)
        XCTAssertEqual(read("README", in: work.workdir), "one\n")
        XCTAssertEqual(try work.status(), [])
    }

    func testPullThatWouldOverwriteAChangeChangesNothing() throws {
        let remote = try remote()
        let work = try remote.clone(name: "work")
        let old = work.head().commit
        try write("edited here\n", "README", in: work.workdir)
        try commit(["README": "theirs\n"], in: remote.seed, message: "Theirs")
        try pushCommit(["Added.txt": "new\n"], in: remote.seed, message: "Add")

        assertGitError(.conflict, containing: ["README"]) { try work.pull() }
        XCTAssertEqual(work.head().commit, old)
        XCTAssertEqual(read("README", in: work.workdir), "edited here\n")
        XCTAssertNil(read("Added.txt", in: work.workdir))

        try write("one\n", "README", in: work.workdir)
        try write("mine\n", "Added.txt", in: work.workdir)
        assertGitError(.conflict) { try work.pull() }
        XCTAssertEqual(read("Added.txt", in: work.workdir), "mine\n")
        XCTAssertEqual(work.head().commit, old)
    }

    func testPullNamesOnlyARemoteThatIsThere() throws {
        let work = try remote().clone(name: "work")
        assertGitError(.notFound) { try work.pull(remote: "upstream") }
        assertGitError(.invalid) { try work.pull(remote: "bad name") }
    }

    func testCloneIntoAFolderKeepsWhatIsThere() throws {
        let remote = try remote()
        let folder = try remote.dir("workspace")
        try write(#"{"kind": "workspace"}"#, "apelin-project.json", in: folder)
        try write("attachment\n", "Attachments/a", in: folder)

        let result = try GitClone.into(folder, url: remote.url, excluding: ["/apelin-project.json", "/Attachments/"])
        let repository = try GitRepository(at: folder)
        XCTAssertEqual(result, try GitCloneIntoResult(branch: "main", commit: XCTUnwrap(remote.seed.head().commit)))
        XCTAssertEqual(repository.head(), GitHead(branch: "main", commit: result.commit))
        XCTAssertEqual(try repository.status(), [])
        XCTAssertEqual(read("README", in: folder), "one\n")
        XCTAssertEqual(read("apelin-project.json", in: folder), #"{"kind": "workspace"}"#)
        XCTAssertEqual(repository.remoteURL(), remote.url)
        XCTAssertEqual(repository.localConfigValue("branch.main.remote"), "origin")
        XCTAssertEqual(repository.localConfigValue("branch.main.merge"), "refs/heads/main")
        XCTAssertTrue(try XCTUnwrap(read(".git/info/exclude", in: folder)).hasSuffix("/apelin-project.json\n/Attachments/\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git/shallow").path))
    }

    func testCloneIntoANamedBranch() throws {
        let remote = try remote()
        let folder = try remote.dir("named", create: true)
        assertGitError(.notFound) { try GitClone.into(folder, url: remote.url, branch: "missing") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path))
        XCTAssertEqual(try GitClone.into(folder, url: remote.url, branch: "main").branch, "main")
    }

    func testCloneIntoAFolderWithAClashingFileLeavesItAsItWas() throws {
        let remote = try remote()
        let folder = try remote.dir("clash")
        try write("mine\n", "Sources/main.c", in: folder)
        try write("keep\n", "keep.txt", in: folder)

        assertGitError(.conflict, containing: ["Sources/main.c"]) { try GitClone.into(folder, url: remote.url) }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted(), ["Sources", "Sources/main.c", "keep.txt"])
        XCTAssertEqual(read("Sources/main.c", in: folder), "mine\n")
    }

    func testCloneIntoRefusesAFolderWithARepository() throws {
        let remote = try remote()
        let folder = try remote.dir("taken")
        try commit(["mine.txt": "mine\n"], in: GitRepository.create(at: folder), message: "Mine")
        assertGitError(.conflict) { try GitClone.into(folder, url: remote.url) }
        assertGitError(.notFound) { try GitClone.into(remote.dir("absent"), url: remote.url) }
    }

    func testCloneIntoTakesTheUntouchedRepositoryOfANewProject() throws {
        let remote = try remote()
        let folder = try remote.dir("fresh")
        _ = try GitRepository.create(at: folder, initialBranch: "main")
        _ = try GitClone.into(folder, url: remote.url)
        XCTAssertEqual(try GitRepository(at: folder).remoteURL(), remote.url)

        let stopped = try remote.dir("fresh-stopped")
        _ = try GitRepository.create(at: stopped, initialBranch: "trunk")
        XCTAssertThrowsError(try GitClone.into(stopped, url: remote.url, progress: { _ in false }))
        let back = try GitRepository(at: stopped)
        XCTAssertTrue(back.isUntouched)
        XCTAssertEqual(back.head().branch, "trunk")
    }

    func testStoppedCloneIntoRemovesItsRepository() throws {
        let remote = try remote()
        let folder = try remote.dir("stopped")
        try write("keep\n", "keep.txt", in: folder)
        assertGitError(.cancelled) { try GitClone.into(folder, url: remote.url, progress: { _ in false }) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["keep.txt"])
    }

    func testExcludesAreAddedOnce() throws {
        let remote = try remote()
        try remote.seed.addExcludes(["/a", "/b"])
        try remote.seed.addExcludes(["/b", "/c"])
        XCTAssertEqual(try XCTUnwrap(read(".git/info/exclude", in: remote.seed.workdir)).split(separator: "\n").filter { !$0.hasPrefix("#") }, ["/a", "/b", "/c"])
        XCTAssertThrowsError(try remote.seed.addExcludes(["two\nlines"]))
    }

    func testCredentialHostIsTheURLsHostExactly() {
        for (url, expected) in [("https://GitHub.com/a/b.git", "github.com"), ("https://git.example.com:8443/a.git", "git.example.com:8443"), ("https://example.com:443/a.git", "example.com:443")] {
            XCTAssertEqual(GitCredentialHost.key(of: url), expected)
        }
        for url in ["http://github.com/a/b", "ssh://github.com/a/b", "git@github.com:a/b.git", "/tmp/x", "file:///tmp/x", "https://user@github.com/a/b", "https://user:pw@github.com/a/b", "https:///a/b"] {
            XCTAssertNil(GitCredentialHost.key(of: url), url)
        }
    }

    func testBranchNames() {
        XCTAssertTrue(GitRepository.isValidBranchName("main") && GitRepository.isValidBranchName("feature/one"))
        for name in ["", "-x", "a..b", "a b", "a\0b", "HEAD", "x.lock", "a~1"] {
            XCTAssertFalse(GitRepository.isValidBranchName(name), name.debugDescription)
        }
    }
}
