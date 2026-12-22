@testable import ApelinGit
import Foundation
import XCTest

/// Switching branches from a chat (issue #121): nothing uncommitted is ever lost.
final class GitBranchesTests: XCTestCase {
    /// `main` and `feature/login`, which changes README and adds Login.m and Lib/a.m, both on the remote.
    private func remote() throws -> TestRemote {
        let remote = try makeRemote(commits: [(["README": "one\n", "Notes": "notes\n"], "First")], prefix: "apelin-branches")
        _ = try remote.seed.startBranch("feature/login")
        try commit(["README": "login\n", "Login.m": "// login\n", "Lib/a.m": "// a\n"], in: remote.seed, message: "Login")
        _ = try remote.seed.push()
        return remote
    }

    private func detach(_ repository: GitRepository) throws {
        let commit = try XCTUnwrap(repository.head().commit)
        try write(commit + "\n", ".git/HEAD", in: repository.workdir)
        XCTAssertEqual(repository.head(), GitHead(branch: nil, commit: commit))
    }

    private func assertUnchanged(_ repository: GitRepository, by body: () throws -> Void) throws {
        let (head, status, branches) = try (repository.head(), repository.status(), repository.branches())
        try body()
        XCTAssertEqual(repository.head(), head)
        XCTAssertEqual(try repository.status(), status)
        XCTAssertEqual(try repository.branches(), branches)
    }

    func testBranchesAreListedByRemote() throws {
        let remote = try remote()
        let project = try remote.clone(branch: "main")
        try write("ref: refs/remotes/origin/main\n", ".git/refs/remotes/origin/HEAD", in: project.workdir)
        let tip = try project.oid(from: XCTUnwrap(project.head().commit), "read HEAD")
        try project.addRemote("fork", url: remote.url)
        for name in ["refs/remotes/fork/main", "refs/remotes/fork/fix/a/b", "refs/remotes/gone/main"] {
            try project.createReference(name, target: tip, force: false, log: "test", "make \(name)")
        }
        try project.createBranch("fix/typo", at: XCTUnwrap(project.head().commit))

        let list = try project.branches()
        XCTAssertEqual(list.head, project.head())
        XCTAssertEqual(list.local, ["fix/typo", "main"])
        XCTAssertEqual(list.remotes, [
            GitRemoteBranches(name: "fork", branches: ["fix/a/b", "main"]),
            GitRemoteBranches(name: "origin", branches: ["feature/login", "main"]),
        ])
        XCTAssertEqual(try project.branchTips().count, 2)
    }

    func testRemoteBranchGetsALocalOneThatFollowsIt() throws {
        let remote = try remote()
        let project = try remote.clone(branch: "main")
        let main = project.head()
        let head = try project.switchBranch(to: "feature/login", remote: "origin")
        XCTAssertEqual(head, GitHead(branch: "feature/login", commit: remote.seed.head().commit))
        XCTAssertEqual(read("README", in: project.workdir), "login\n")
        XCTAssertEqual(try project.status(), [])
        XCTAssertEqual(try project.upstreamRef(of: "feature/login"), "refs/remotes/origin/feature/login")

        XCTAssertEqual(try project.switchBranch(to: "main"), main)
        XCTAssertNil(read("Login.m", in: project.workdir))
        XCTAssertEqual(read("README", in: project.workdir), "one\n")
        XCTAssertEqual(try project.status(), [])

        // The local branch is there now, and is what the remote's name stands for, with its own commits.
        try commit(["Login.m": "// mine\n"], in: project, message: "On main")
        _ = try project.switchBranch(to: "feature/login", remote: "origin")
        let mine = try commit(["Mine.m": "// mine\n"], in: project, message: "Mine")
        _ = try project.switchBranch(to: "main")
        XCTAssertEqual(try project.switchBranch(to: "feature/login", remote: "origin").commit, mine)
        XCTAssertEqual(try project.switchBranch(to: "feature/login", remote: "origin").commit, mine)

        try project.addRemote("fork", url: remote.url)
        _ = try project.fetch(remote: "fork")
        try assertUnchanged(project) {
            assertGitError(.conflict, containing: ["feature/login", "origin", "fork"]) { try project.switchBranch(to: "feature/login", remote: "fork") }
            assertGitError(.notFound, containing: ["release"]) { try project.switchBranch(to: "release", remote: "origin") }
            assertGitError(.notFound) { try project.switchBranch(to: "release") }
            assertGitError(.notFound) { try project.switchBranch(to: "main", remote: "nowhere") }
            assertGitError(.invalid) { try project.switchBranch(to: "../main") }
        }
    }

    func testDirtyFilesComeAlongAndConflictingOnesRefuseTheSwitch() throws {
        let project = try remote().clone(branch: "main")
        try write("my notes\n", "Notes", in: project.workdir)
        try write("scratch\n", "Scratch.txt", in: project.workdir)
        _ = try project.switchBranch(to: "feature/login", remote: "origin")
        XCTAssertEqual(read("Notes", in: project.workdir), "my notes\n")
        XCTAssertEqual(try project.status(), [GitStatusItem(path: "Notes", index: " ", worktree: "M"), GitStatusItem(path: "Scratch.txt", index: "?", worktree: "?")])
        _ = try project.switchBranch(to: "main")

        try write("my readme\n", "README", in: project.workdir)
        try write("my login\n", "Login.m", in: project.workdir)
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["README", "Login.m", "feature/login"]) { try project.switchBranch(to: "feature/login") }
        }
        XCTAssertEqual(read("README", in: project.workdir), "my readme\n")
        XCTAssertEqual(read("Login.m", in: project.workdir), "my login\n")

        // An ignored file is as much the user's as any other, and a refused switch makes no branch.
        try write("one\n", "README", in: project.workdir)
        try project.addExcludes(["/Login.m"])
        try project.createReference("refs/remotes/origin/again", target: XCTUnwrap(project.refOID("refs/heads/feature/login")), force: false, log: "test", "make it")
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["Login.m"]) { try project.switchBranch(to: "again", remote: "origin") }
        }
        XCTAssertEqual(read("Login.m", in: project.workdir), "my login\n")

        // So are an ignored folder where the branch has a file, and an ignored file where it has a folder.
        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("Login.m"))
        try project.addExcludes(["/Lib"])
        for (path, blocked) in [("Login.m/mine", "Login.m"), ("Lib", "Lib")] {
            try write("mine\n", path, in: project.workdir)
            try assertUnchanged(project) {
                assertGitError(.uncommitted, containing: [blocked]) { try project.switchBranch(to: "feature/login") }
            }
            XCTAssertEqual(read(path, in: project.workdir), "mine\n")
            try FileManager.default.removeItem(at: project.workdir.appendingPathComponent(blocked))
        }
        XCTAssertEqual(try project.switchBranch(to: "feature/login").branch, "feature/login")
    }

    /// Where a folder on one branch is a file on the other, libgit2 alone would take what is untracked in the folder
    /// with it, or stop half way over a deleted file.
    func testFoldersAndFilesOfOneNameKeepWhatIsInThem() throws {
        let project = try makeRepo()
        try commit(["lib/a.m": "a\n", "README": "one\n"], in: project, message: "Folder")
        _ = try project.startBranch("file")
        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("lib"))
        try project.stage(["lib/a.m"])
        try commit(["lib": "file\n", "README": "two\n"], in: project, message: "File")
        _ = try project.switchBranch(to: "main")
        XCTAssertEqual(read("lib/a.m", in: project.workdir), "a\n")

        for excluded in [false, true] {
            if excluded {
                try project.addExcludes(["mine.txt"])
            }
            try write("mine\n", "lib/mine.txt", in: project.workdir)
            try assertUnchanged(project) {
                assertGitError(.uncommitted, containing: ["lib/mine.txt"]) { try project.switchBranch(to: "file") }
            }
            XCTAssertEqual(read("lib/mine.txt", in: project.workdir), "mine\n")
            XCTAssertEqual(read("README", in: project.workdir), "one\n")
        }
        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("lib/mine.txt"))
        _ = try project.switchBranch(to: "file")
        XCTAssertEqual(read("lib", in: project.workdir), "file\n")

        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("lib"))
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["lib"]) { try project.switchBranch(to: "main") }
        }
        XCTAssertEqual(read("README", in: project.workdir), "two\n")
    }

    func testStagedChangesTheFolderDoesNotShowAreKept() throws {
        let project = try remote().clone(branch: "main")
        _ = try project.switchBranch(to: "feature/login", remote: "origin")
        _ = try project.switchBranch(to: "main")
        try write("staged\n", "README", in: project.workdir)
        try project.stage(["README"])
        try write("one\n", "README", in: project.workdir)
        try write("staged\n", "Login.m/inner", in: project.workdir)
        try project.stage(["Login.m/inner"])
        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("Login.m"))
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["README", "Login.m/inner"]) { try project.switchBranch(to: "feature/login") }
        }
        try project.unstage(["README", "Login.m/inner"])

        try write("staged\n", "Notes", in: project.workdir)
        try project.stage(["Notes"])
        _ = try project.switchBranch(to: "feature/login")
        XCTAssertEqual(try project.status(), [GitStatusItem(path: "Notes", index: "M", worktree: " ")])
    }

    func testDetachedHeadKeepsCommitsNoBranchHas() throws {
        let project = try remote().clone(branch: "main")
        try detach(project)
        XCTAssertNil(try project.branches().head.branch)
        XCTAssertEqual(try project.switchBranch(to: "main").branch, "main")

        try detach(project)
        let lone = try commit(["Lone.m": "// lone\n"], in: project, message: "Lone")
        XCTAssertNil(project.head().branch)
        try assertUnchanged(project) {
            assertGitError(.conflict, containing: [String(lone.prefix(7))]) { try project.switchBranch(to: "main") }
        }
        XCTAssertEqual(try project.startBranch("rescue/lone"), GitHead(branch: "rescue/lone", commit: lone))
        XCTAssertEqual(try project.switchBranch(to: "main").branch, "main")
        XCTAssertNil(read("Lone.m", in: project.workdir))
        XCTAssertEqual(try project.switchBranch(to: "rescue/lone").commit, lone)
    }

    func testUnbornHead() throws {
        let remote = try remote()
        let project = try GitRepository.create(at: remote.dir("unborn"))
        XCTAssertEqual(try project.branches(), GitBranchList(head: GitHead(branch: "main", commit: nil), local: [], remotes: []))
        XCTAssertEqual(try project.switchBranch(to: "main"), GitHead(branch: "main", commit: nil))
        try write("mine\n", "Mine.m", in: project.workdir)
        try project.stage(["Mine.m"])
        XCTAssertEqual(try project.startBranch("topic/first"), GitHead(branch: "topic/first", commit: nil))
        XCTAssertEqual(try project.status(), [GitStatusItem(path: "Mine.m", index: "A", worktree: " ")])
        XCTAssertEqual(try project.startBranch("main"), GitHead(branch: "main", commit: nil))

        try project.addRemote("origin", url: remote.url)
        _ = try project.fetch()
        try write("mine\n", "README", in: project.workdir)
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["README"]) { try project.switchBranch(to: "main", remote: "origin") }
        }
        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("README"))
        let head = try project.switchBranch(to: "main", remote: "origin")
        XCTAssertEqual(head.branch, "main")
        XCTAssertNotNil(head.commit)
        XCTAssertEqual(read("README", in: project.workdir), "one\n")
        XCTAssertEqual(try project.status(), [GitStatusItem(path: "Mine.m", index: "A", worktree: " ")])
    }

    func testNewBranchTakesTheFolderAsItIs() throws {
        let project = try remote().clone(branch: "main")
        let main = try XCTUnwrap(project.head().commit)
        try write("dirty\n", "README", in: project.workdir)
        try write("staged\n", "New.m", in: project.workdir)
        try project.stage(["New.m"])
        let status = try project.status()
        XCTAssertEqual(try project.startBranch("fix/deep/name"), GitHead(branch: "fix/deep/name", commit: main))
        XCTAssertEqual(try project.status(), status)
        XCTAssertEqual(read("README", in: project.workdir), "dirty\n")
        XCTAssertNil(project.localConfigValue("branch.fix/deep/name.remote"))

        try assertUnchanged(project) {
            assertGitError(.conflict, containing: ["main"]) { try project.startBranch("main") }
            assertGitError(.conflict, containing: ["fix/deep/name"]) { try project.startBranch("fix/deep/name") }
            assertGitError(.conflict, containing: ["fix/deep/name"]) { try project.startBranch("fix/deep") }
            assertGitError(.conflict, containing: ["main"]) { try project.startBranch("main/next") }
            for bad in ["", "-x", "a..b", "a b", "a/", "HEAD", "a\0b"] {
                assertGitError(.invalid) { try project.startBranch(bad) }
            }
        }
    }

    func testAMergeUnderWayIsFinishedFirst() throws {
        let project = try remote().clone(branch: "main")
        let theirs = try GitRepository.hex(of: XCTUnwrap(project.refOID("refs/remotes/origin/feature/login")))
        try write(theirs + "\n", ".git/MERGE_HEAD", in: project.workdir)
        try assertUnchanged(project) {
            assertGitError(.conflict, containing: ["merge"]) { try project.switchBranch(to: "feature/login", remote: "origin") }
            assertGitError(.conflict, containing: ["merge"]) { try project.startBranch("next") }
        }
    }

    func testSettledFilesAreNeverTheBranchsOwn() throws {
        let project = try makeRepo()
        try commit(["app.json": "main\n", "README": "one\n"], in: project, message: "Main")
        _ = try project.startBranch("other")
        try commit(["app.json": "other\n", "README": "two\n"], in: project, message: "Other")
        _ = try project.startBranch("bare")
        try FileManager.default.removeItem(at: project.workdir.appendingPathComponent("app.json"))
        try project.stage(["app.json"])
        _ = try project.commit(message: "Without", author: testAuthor)

        _ = try project.switchBranch(to: "main") { plan in
            XCTAssertEqual(plan.head.branch, "bare")
            XCTAssertEqual(plan.branch, "main")
            return ["app.json": .write(Data("main, ours\n".utf8), over: nil)]
        }
        XCTAssertEqual(read("app.json", in: project.workdir), "main, ours\n")
        XCTAssertEqual(try project.status(), [GitStatusItem(path: "app.json", index: " ", worktree: "M")])

        // Without settling, git's own rule holds: the folder's copy differs from both branches.
        assertGitError(.uncommitted, containing: ["app.json"]) { try project.switchBranch(to: "other") }
        // Nor does a file that changed after it was read make way.
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["app.json"]) {
                try project.switchBranch(to: "other") { _ in ["app.json": .write(Data("other\n".utf8), over: Data("main, earlier\n".utf8))] }
            }
        }
        XCTAssertEqual(read("app.json", in: project.workdir), "main, ours\n")
        _ = try project.switchBranch(to: "other") { _ in ["app.json": .write(Data("other\n".utf8), over: Data("main, ours\n".utf8))] }
        XCTAssertEqual(read("app.json", in: project.workdir), "other\n")
        XCTAssertEqual(try project.status(), [])

        _ = try project.switchBranch(to: "bare") { _ in ["app.json": .keep] }
        XCTAssertEqual(read("app.json", in: project.workdir), "other\n")
        XCTAssertEqual(try project.status(), [])
        XCTAssertTrue(try XCTUnwrap(read(".git/info/exclude", in: project.workdir)).contains("/app.json\n"))

        _ = try project.switchBranch(to: "main") { _ in ["app.json": .keep] }
        XCTAssertEqual(read("app.json", in: project.workdir), "other\n")
        XCTAssertEqual(read("README", in: project.workdir), "one\n")
        XCTAssertEqual(try project.status(), [GitStatusItem(path: "app.json", index: " ", worktree: "M")])

        // A conflict elsewhere leaves the settled file alone as well.
        try write("mine\n", "README", in: project.workdir)
        try assertUnchanged(project) {
            assertGitError(.uncommitted, containing: ["README"]) { try project.switchBranch(to: "other") { _ in ["app.json": .write(Data("no\n".utf8), over: Data("other\n".utf8))] } }
        }
        XCTAssertEqual(read("app.json", in: project.workdir), "other\n")
    }
}
