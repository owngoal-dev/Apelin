@testable import ApelinGit
import Foundation
import XCTest

final class GitRepositoryTests: XCTestCase {
    func testStatusStageCommitDiffUnstage() throws {
        let repository = try makeRepo()
        let root = repository.workdir
        XCTAssertEqual(repository.head(), GitHead(branch: "main", commit: nil))
        XCTAssertEqual(try repository.status(), [])

        try write("int main(void) { return 0; }\n", "Sources/main.c", in: root)
        try write("hello\n", "README", in: root)
        XCTAssertEqual(try repository.status(), [
            GitStatusItem(path: "README", index: "?", worktree: "?"),
            GitStatusItem(path: "Sources/main.c", index: "?", worktree: "?"),
        ])
        XCTAssertTrue(try repository.diff().contains("+hello"))
        let one = try repository.diff(path: "README")
        XCTAssertTrue(one.contains("+hello") && !one.contains("main.c"), one)

        try repository.stage(["README", "Sources/main.c"])
        XCTAssertEqual(try repository.status().map(\.index), ["A", "A"])
        XCTAssertTrue(try repository.diff(staged: true).contains("diff --git a/README b/README"))
        XCTAssertEqual(try repository.diff(), "")

        // Unstaging before the first commit drops the entry.
        try repository.unstage(["README"])
        XCTAssertEqual(try repository.status(), [
            GitStatusItem(path: "README", index: "?", worktree: "?"),
            GitStatusItem(path: "Sources/main.c", index: "A", worktree: " "),
        ])

        let first = try repository.commit(message: "First", author: testAuthor)
        XCTAssertEqual(first.count, 40)
        XCTAssertEqual(repository.head(), GitHead(branch: "main", commit: first))
        XCTAssertEqual(try repository.status(), [GitStatusItem(path: "README", index: "?", worktree: "?")])
        assertGitError(.invalid) { try repository.commit(message: "Nothing", author: testAuthor) }
        XCTAssertThrowsError(try repository.commit(message: "   ", author: testAuthor))

        try write("int main(void) { return 1; }\n", "Sources/main.c", in: root)
        func mainStatus() throws -> GitStatusItem? {
            try repository.status().first { $0.path == "Sources/main.c" }
        }
        XCTAssertEqual(try mainStatus(), GitStatusItem(path: "Sources/main.c", index: " ", worktree: "M"))
        let diff = try repository.diff(path: "Sources/main.c")
        XCTAssertTrue(diff.contains("-int main(void) { return 0; }") && diff.contains("+int main(void) { return 1; }") && !diff.contains("README"), diff)

        try repository.stage(["Sources/main.c"])
        XCTAssertEqual(try mainStatus()?.index, "M")
        try repository.unstage(["Sources/main.c"])
        XCTAssertEqual(try mainStatus(), GitStatusItem(path: "Sources/main.c", index: " ", worktree: "M"))

        try FileManager.default.removeItem(at: root.appendingPathComponent("Sources/main.c"))
        try repository.stage(["Sources/main.c"])
        XCTAssertEqual(try mainStatus()?.index, "D")
        XCTAssertNotEqual(try repository.commit(message: "Remove main.c", author: testAuthor), first)
    }

    func testPathsAreLiteralAndInside() throws {
        let repository = try makeRepo()
        try write("a\n", "a*", in: repository.workdir)
        try write("b\n", "ab", in: repository.workdir)
        try repository.stage(["a*"])
        XCTAssertEqual(try repository.status().filter { $0.index == "A" }.map(\.path), ["a*"])
        for bad in ["../x", "/etc/passwd", "", ".git/config", "a/../../b"] {
            XCTAssertThrowsError(try repository.stage([bad]), bad.debugDescription)
        }
    }

    func testDoesNotOpenARepositoryAbove() throws {
        let inner = try makeRepo().workdir.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        XCTAssertThrowsError(try GitRepository(at: inner))
    }

    func testShallowCloneRefusesBadInput() throws {
        let root = try makeRepo().workdir
        for branch in ["", "-x", "a..b"] {
            assertGitError(.invalid) { try GitClone.shallow(url: "https://example.invalid/a.git", branch: branch, into: root.appendingPathComponent("c")) }
        }
        // libgit2's local transport has no shallow fetch; network tests cover shallow clones.
        XCTAssertThrowsError(try GitClone.shallow(url: root.path, branch: "main", into: root.appendingPathComponent("c")))
    }

    func testRemoteAcceptance() {
        XCTAssertTrue(GitClone.isAcceptedRemote("https://github.com/libgit2/TestGitRepository.git"))
        for url in ["http://github.com/a/b", "git@github.com:a/b.git", "ssh://github.com/a/b", "file:///tmp/x", "https://user:pw@github.com/a/b", "/tmp/x"] {
            XCTAssertFalse(GitClone.isAcceptedRemote(url), url)
        }
    }
}

/// Set APELIN_SKIP_NETWORK_TESTS=1 to skip tests that talk to github.com.
final class GitNetworkTests: XCTestCase {
    static let url = "https://github.com/libgit2/TestGitRepository.git"
    static let branch = "first-merge"
    static let tip = "0966a434eb1a025db6b71485ab63a3bfbea520b6"

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["APELIN_SKIP_NETWORK_TESTS"] != nil, "APELIN_SKIP_NETWORK_TESTS is set")
    }

    func testShallowCloneOfOneBranch() throws {
        let into = scratch("apelin-net")
        var calls = 0
        let result = try GitClone.shallow(url: Self.url, branch: Self.branch, into: into, progress: { _ in
            calls += 1
            return true
        })
        XCTAssertEqual(result, GitCloneResult(commit: Self.tip))
        XCTAssertGreaterThan(calls, 0)
        let repository = try GitRepository(at: into)
        XCTAssertEqual(repository.head(), GitHead(branch: Self.branch, commit: Self.tip))
        XCTAssertEqual(try repository.status(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: into.appendingPathComponent(".git/shallow").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: into.appendingPathComponent(".git/refs/tags").path), [])
    }

    func testCancelFromProgress() {
        assertGitError(.cancelled) { try GitClone.shallow(url: Self.url, branch: Self.branch, into: scratch("apelin-net"), progress: { _ in false }) }
    }

    func testListsBranches() throws {
        XCTAssertEqual(try GitRemote.branches(url: Self.url, prefix: "first"), ["first-merge"])
    }
}
