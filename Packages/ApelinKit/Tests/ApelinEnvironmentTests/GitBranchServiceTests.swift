import ApelinCore
@testable import ApelinEnvironment
@testable import ApelinGit
import ApelinProject
@testable import ApelinProtocol
import Foundation
import XCTest

/// Branches on the wire (issue #121), and the project's identity across them.
final class GitBranchServiceTests: XCTestCase {
    private let theirID = "5f0c2a8e-1b7d-4c39-9e46-0a1b2c3d4e5f"
    private let otherID = "5f0c2a8e-1b7d-4c39-9e46-0a1b2c3d4e60"
    private let manifest = "apelin-project.json"

    private func switched(_ f: GitServiceFixture, _ id: String, to branch: String, remote: String? = nil, create: Bool? = nil) throws -> GitBranchSwitchResponse {
        try f.git.switchBranch(GitBranchSwitchRequest(projectID: id, branch: branch, remote: remote, create: create))
    }

    /// `main` and `other` with descriptions of two IDs, and `plain` with none; the project has an ID of its own.
    private func threeBranches(_ f: GitServiceFixture) throws -> (id: String, root: URL) {
        let (url, seed) = try f.bareRemote([manifest: GitServiceFixture.manifest(id: theirID), "README": "main\n"])
        _ = try seed.startBranch("other")
        try f.commit([manifest: GitServiceFixture.manifest(id: otherID, kind: "app"), "README": "other\n"], in: seed, message: "Other", push: true)
        _ = try seed.startBranch("plain")
        try FileManager.default.removeItem(at: seed.workdir.appendingPathComponent(manifest))
        try seed.stage([manifest])
        try f.commit(["README": "plain\n"], in: seed, message: "Plain", push: true)

        let first = try f.emptyWorkspace(name: "First")
        try f.cloneInto(first.id, url: url)
        // The ID in the repository is taken by now, so the second project keeps its own.
        let second = try f.emptyWorkspace(name: "Second")
        let cloned = try f.cloneInto(second.id, url: url)
        XCTAssertEqual(cloned["projectID"]?.stringValue, second.id)
        return second
    }

    func testListSwitchAndCreateThroughTheWorker() async throws {
        let f = try GitServiceFixture(self)
        let (url, seed) = try f.bareRemote()
        let first = try XCTUnwrap(seed.head().commit)
        _ = try seed.startBranch("feature/login")
        let login = try f.commit(["README": "login\n"], in: seed, message: "Login", push: true)
        let id = "8a6f3c1e-0000-4000-8000-000000000301"
        let root = try f.project(id: id)
        try f.cloneInto(id, url: url)
        let (worker, _) = f.worker()

        let origin = GitBranchListResponse.Remote(name: "origin", branches: ["feature/login", "main"])
        var list = try await decodeReply(worker, GitBranchListRequest(projectID: id))
        XCTAssertEqual(list, GitBranchListResponse(branch: "main", head: first, branches: ["main"], remotes: [origin]))
        let moved = try await decodeReply(worker, GitBranchSwitchRequest(projectID: id, branch: "feature/login", remote: "origin"))
        XCTAssertEqual(moved, GitBranchSwitchResponse(branch: "feature/login", head: login))
        let made = try await decodeReply(worker, GitBranchSwitchRequest(projectID: id, branch: "fix/one", create: true))
        XCTAssertEqual(made, GitBranchSwitchResponse(branch: "fix/one", head: login))
        list = try await decodeReply(worker, GitBranchListRequest(projectID: id))
        XCTAssertEqual(list, GitBranchListResponse(branch: "fix/one", head: login, branches: ["feature/login", "fix/one", "main"], remotes: [origin]))
        XCTAssertEqual(try f.status(id), GitStatusResponse(branch: "fix/one", head: login))
        XCTAssertEqual(try ProjectManifestIdentity.projectID(in: Data(f.read(root, manifest).utf8)), id)

        try f.write(root, "README", "mine\n")
        XCTAssertThrowsError(try switched(f, id, to: "main")) { error in
            let error = error as? ApelinError
            XCTAssertEqual(error?.code, .conflict)
            XCTAssertEqual(error?.reason, .uncommittedChanges)
            XCTAssertTrue(error?.message.contains("README") == true, "\(String(describing: error))")
        }
        XCTAssertEqual(try f.status(id).branch, "fix/one")
        assertApelinError(.badRequest) { try self.switched(f, id, to: "a..b") }
        assertApelinError(.badRequest) { try self.switched(f, id, to: "next", remote: "origin", create: true) }
        assertApelinError(.conflict) { try self.switched(f, id, to: "main", create: true) }
        assertApelinError(.notFound) { try self.switched(f, id, to: "absent") }

        let plain = "8a6f3c1e-0000-4000-8000-000000000302"
        try f.project(name: "Plain", id: plain)
        XCTAssertThrowsError(try f.git.branches(GitBranchListRequest(projectID: plain))) { error in
            XCTAssertEqual((error as? ApelinError)?.reason, .notARepository)
        }
    }

    func testTheProjectKeepsItsIDOnEveryBranch() throws {
        let f = try GitServiceFixture(self)
        let (id, root) = try threeBranches(f)
        let main = GitServiceFixture.manifest(id: id), other = GitServiceFixture.manifest(id: id, kind: "app")
        XCTAssertEqual(try f.read(root, manifest), main)

        XCTAssertEqual(try switched(f, id, to: "other", remote: "origin").branch, "other")
        XCTAssertEqual(try f.read(root, manifest), other)
        XCTAssertEqual(try f.read(root, "README"), "other\n")
        XCTAssertEqual(try f.status(id).entries, [GitStatusEntry(path: manifest, index: " ", worktree: "M")])

        // A branch without a description leaves the project the one it has, out of git's sight.
        XCTAssertEqual(try switched(f, id, to: "plain", remote: "origin").branch, "plain")
        XCTAssertEqual(try f.read(root, manifest), other)
        XCTAssertEqual(try f.status(id).entries, [])

        XCTAssertEqual(try switched(f, id, to: "main").branch, "main")
        XCTAssertEqual(try f.read(root, manifest), main)
        XCTAssertEqual(try f.read(root, "README"), "main\n")
        XCTAssertEqual(ProjectLocator(layout: f.home.layout).all().compactMap(\.projectID).sorted(), [id, theirID].sorted())
    }

    func testEditsToTheDescriptionAreNotReplaced() throws {
        let f = try GitServiceFixture(self)
        let (id, root) = try threeBranches(f)
        let edited = GitServiceFixture.manifest(id: id).replacingOccurrences(of: "Pineora", with: "Mine")
        try f.write(root, manifest, edited)
        XCTAssertThrowsError(try switched(f, id, to: "other", remote: "origin")) { error in
            XCTAssertEqual((error as? ApelinError)?.reason, .uncommittedChanges)
            XCTAssertTrue("\(error)".contains(self.manifest), "\(error)")
        }
        XCTAssertEqual(try f.read(root, manifest), edited)
        XCTAssertEqual(try f.git.branches(GitBranchListRequest(projectID: id)).branches, ["main"])

        // Going to a branch without one and back keeps the edit too.
        _ = try switched(f, id, to: "plain", remote: "origin")
        XCTAssertEqual(try f.read(root, manifest), edited)
        _ = try switched(f, id, to: "main")
        XCTAssertEqual(try f.read(root, manifest), edited)
        XCTAssertEqual(try f.status(id).entries, [GitStatusEntry(path: manifest, index: " ", worktree: "M")])
        _ = try switched(f, id, to: "next", create: true)
        XCTAssertEqual(try f.read(root, manifest), edited)
    }

    func testABrokenDescriptionOnTheBranchIsRefused() throws {
        let f = try GitServiceFixture(self)
        let (url, seed) = try f.bareRemote()
        _ = try seed.startBranch("broken")
        try f.commit([manifest: "[]\n"], in: seed, message: "Broken", push: true)
        let (id, root) = try f.emptyWorkspace(name: "Broken")
        try f.cloneInto(id, url: url)
        let before = try f.read(root, manifest)
        XCTAssertThrowsError(try switched(f, id, to: "broken", remote: "origin")) { XCTAssertTrue("\($0)".contains(self.manifest), "\($0)") }
        XCTAssertEqual(try f.read(root, manifest), before)
        XCTAssertEqual(try f.status(id).branch, "main")
    }
}
