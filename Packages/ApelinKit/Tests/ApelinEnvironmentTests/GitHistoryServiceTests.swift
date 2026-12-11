import ApelinCore
@testable import ApelinEnvironment
@testable import ApelinGit
import ApelinProject
@testable import ApelinProtocol
import Foundation
import XCTest

// MARK: - Reset preview & reset to remote (issue #32)

final class GitResetServiceTests: XCTestCase {
    private let localID = "1c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f"
    private let theirID = "5f0c2a8e-1b7d-4c39-9e46-0a1b2c3d4e5f"

    private func makeProject(_ f: GitServiceFixture, name: String = "Pineora", id: String? = nil) throws -> URL {
        let root = f.home.layout.data.projects.appendingPathComponent(name, isDirectory: true)
        _ = try f.commit(["apelin-project.json": GitServiceFixture.manifest(id: id ?? localID), "Mine.m": "// mine\n"], in: GitRepository.create(at: root), message: "Mine")
        return root
    }

    private func preview(_ git: GitService, id: String? = nil) throws -> GitResetPreview {
        try git.resetPreview(git.prepareResetPreview(GitResetPreviewRequest(projectID: id ?? localID, remote: "origin")), reporter: .silent).decode(GitResetPreview.self)
    }

    private func reset(_ git: GitService, _ shown: GitResetPreview, id: String? = nil, url: String? = nil) throws -> JSONValue {
        let req = GitResetToRemoteRequest(projectID: id ?? localID, remote: shown.remote, branch: shown.branch, expectedRemoteCommit: shown.remoteCommit, expectedHead: shown.head, expectedURL: url ?? shown.url)
        return try git.reset(git.prepareReset(req), req, reporter: .silent)
    }

    func testResetWithAndWithoutRemoteManifest() throws {
        let f = try GitServiceFixture(self)
        let (url, seed) = try f.bareRemote(["apelin-project.json": GitServiceFixture.manifest(id: theirID), "Sources/Tweak.m": "// theirs\n"], message: "Pineora")
        let root = try makeProject(f)
        assertApelinError(.notFound, reason: .noSuchRemote) { try f.git.prepareResetPreview(GitResetPreviewRequest(projectID: localID, remote: "origin")) }
        _ = try f.git.setRemote(GitRemoteSetRequest(projectID: localID, name: "origin", url: url))

        let shown = try preview(f.git)
        XCTAssertTrue(shown.branch == "main" && shown.remoteCommit == seed.head().commit && shown.unrelatedHistories && !shown.upToDate && shown.lostCommitCount == 1 && shown.lostCommits.map(\.subject) == ["Mine"] && shown.projectFile == .repositoryWithProjectID)

        let result = try reset(f.git, shown)
        XCTAssertTrue(result["commit"]?.stringValue == shown.remoteCommit && result["projectFile"]?.stringValue == "repositoryWithProjectID" && result["backupBranch"]?.stringValue?.hasPrefix("apelin-backup/") == true)
        XCTAssertTrue(try f.read(root, "apelin-project.json") == GitServiceFixture.manifest(id: localID) && ProjectLocator(layout: f.home.layout).locate(localID).root.path == root.path)
        XCTAssertTrue(try FileManager.default.contents(atPath: root.appendingPathComponent("Mine.m").path) == nil && f.read(root, "Sources/Tweak.m") == "// theirs\n")
        XCTAssertEqual(try f.status(localID), GitStatusResponse(branch: "main", head: shown.remoteCommit, entries: [GitStatusEntry(path: "apelin-project.json", index: " ", worktree: "M")]))

        // Remote without a manifest keeps the project's own excluded.
        let plainID = "2c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f"
        let (plainURL, _) = try f.bareRemote(["README": "theirs\n"], message: "Plain")
        let root2 = try makeProject(f, name: "Plain", id: plainID)
        _ = try f.git.setRemote(GitRemoteSetRequest(projectID: plainID, name: "origin", url: plainURL))
        let shown2 = try preview(f.git, id: plainID)
        XCTAssertEqual(shown2.projectFile, .project)
        _ = try reset(f.git, shown2, id: plainID)
        XCTAssertTrue(try f.read(root2, "apelin-project.json") == GitServiceFixture.manifest(id: plainID) && f.status(plainID).entries.isEmpty)
    }

    func testResetRefusalsAndWorkerTasks() async throws {
        let f = try GitServiceFixture(self)
        let (url, seed) = try f.bareRemote(["README": "theirs\n"], message: "Theirs")
        let root = try makeProject(f)
        let (worker, log) = f.worker(localRemotes: true)
        _ = try worker.git.setRemote(GitRemoteSetRequest(projectID: localID, name: "origin", url: url))
        let shown = try preview(worker.git)

        assertApelinError(.conflict) { try reset(worker.git, shown, url: "https://example.com/else.git") }
        _ = try f.commit(["README": "moved\n"], in: seed, message: "Moved", push: true)
        assertApelinError(.conflict) { try reset(worker.git, shown) }
        XCTAssertEqual(try f.read(root, "Mine.m"), "// mine\n")

        for (remote, branch, sha) in [("origin", "main", "HEAD"), ("origin", "-x", shown.remoteCommit), ("https://example.com/a.git", "main", shown.remoteCommit), ("--all", "main", shown.remoteCommit)] {
            assertApelinError(.badRequest) { try worker.git.prepareReset(GitResetToRemoteRequest(projectID: localID, remote: remote, branch: branch, expectedRemoteCommit: sha, expectedHead: nil)) }
        }

        let state = try await runTask(worker, GitResetPreviewRequest(projectID: localID, remote: "origin"), taskID: TaskID("preview"), log: log)
        XCTAssertTrue(state["state"]?.stringValue == TaskState.succeeded.rawValue && state["result"]?["branch"]?.stringValue == "main")
        let refused = try await send(worker, GitResetToRemoteRequest(projectID: localID, remote: "nope", branch: "main", expectedRemoteCommit: String(repeating: "a", count: 40), expectedHead: nil), taskID: TaskID("reset"))
        assertApelinError(.notFound, reason: .noSuchRemote) { try refused.result.get() }

        let badID = "3c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f"
        let (badURL, _) = try f.bareRemote(["apelin-project.json": "[]"], message: "Bad")
        let root2 = try makeProject(f, name: "Bad", id: badID)
        _ = try f.git.setRemote(GitRemoteSetRequest(projectID: badID, name: "origin", url: badURL))
        assertApelinError(.badRequest) { try preview(f.git, id: badID) }
        XCTAssertEqual(try f.read(root2, "Mine.m"), "// mine\n")
    }
}

// MARK: - History squash

final class GitSquashServiceTests: XCTestCase {
    func testSquashPreviewExecuteAndRefusals() throws {
        let f = try GitServiceFixture(self, localRemotes: false)
        let id = "8a6f3c1e-0000-4000-8000-000000000301"
        let root = try f.project(name: "Clock", id: id, gitInit: true)
        let repo = try GitRepository(at: root)
        try repo.addExcludes(["/apelin-project.json"])
        let commits = try ["First", "Two", "Three", "Four"].map { try f.commit(["\($0).txt": $0], in: repo, message: $0) }
        _ = try f.git.setAuthor(GitAuthorSetRequest(authorName: "Settings Author", authorEmail: "settings@apelin.invalid"))

        let preview = try f.git.squash(GitSquashRequest(projectID: id, count: 3, preview: true))
        XCTAssertEqual(preview, GitSquashResponse(branch: "main", previousHead: commits[3], base: commits[0], commits: [GitCommitSummary(commit: commits[3], subject: "Four"), GitCommitSummary(commit: commits[2], subject: "Three"), GitCommitSummary(commit: commits[1], subject: "Two")], count: 3))
        XCTAssertEqual(repo.head().commit, commits[3])

        let refusals: [(GitSquashRequest, ApelinError.Code, ApelinError.Reason?)] = [
            (GitSquashRequest(projectID: id, preview: true), .badRequest, nil),
            (GitSquashRequest(projectID: id, base: commits[0], count: 2, preview: true), .badRequest, nil),
            (GitSquashRequest(projectID: id, count: 1, preview: true), .conflict, nil),
            (GitSquashRequest(projectID: id, base: commits[0], message: "x"), .badRequest, nil),
            (GitSquashRequest(projectID: id, base: commits[0], expectedHead: commits[3]), .badRequest, nil),
            (GitSquashRequest(projectID: id, base: commits[0], message: "x", expectedHead: commits[2]), .conflict, .headChanged),
        ]
        for (req, code, reason) in refusals {
            assertApelinError(code, reason: reason) { try f.git.squash(req) }
            XCTAssertEqual(repo.head().commit, commits[3])
        }
        try f.write(root, "Two.txt", "changed")
        assertApelinError(.conflict) { try f.git.squash(GitSquashRequest(projectID: id, count: 2, preview: true)) }
        try f.write(root, "Two.txt", "Two")

        let done = try f.git.squash(GitSquashRequest(projectID: id, base: preview.base, message: "Add the files", expectedHead: preview.previousHead))
        XCTAssertTrue(try repo.head().commit == done.commit && done.previousHead == commits[3] && done.count == 3 && repo.status().isEmpty)
        assertApelinError(.conflict) { try f.git.squash(GitSquashRequest(projectID: id, base: commits[0], preview: true)) }
    }
}
