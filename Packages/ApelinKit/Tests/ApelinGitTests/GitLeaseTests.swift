@testable import ApelinGit
import Darwin
import Foundation
import XCTest

/// Forced push with a lease (issue #29), against local bare repos and once through `git daemon`.
final class GitLeaseTests: XCTestCase {
    private func diverged() throws -> (remote: TestRemote, first: String, theirs: String, mine: String) {
        let remote = try makeRemote(prefix: "apelin-lease")
        let first = try XCTUnwrap(remote.seed.head().commit)
        let other = try remote.clone()
        let theirs = try pushCommit(["README": "theirs\n"], in: other, message: "Theirs")
        let mine = try commit(["Mine.txt": "mine\n"], in: remote.seed, message: "Mine")
        return (remote, first, theirs, mine)
    }

    func testAFetchSetsTheBranchBesideWhatTheRemoteHas() throws {
        let remote = try makeRemote(prefix: "apelin-lease")
        let first = try XCTUnwrap(remote.seed.head().commit)
        XCTAssertEqual(try remote.seed.fetch(comparing: "main").comparison, GitRemoteComparison(branch: "main", local: first, localSubject: "First", remote: first))

        let ahead = try commit(["README": "two\n"], in: remote.seed, message: "Second")
        XCTAssertEqual(try remote.seed.fetch(comparing: "main").comparison, GitRemoteComparison(branch: "main", local: ahead, localSubject: "Second", remote: first))

        let other = try remote.clone()
        let theirs = try commit(["README": "theirs\n"], in: other, message: "Theirs")
        let later = try pushCommit(["Later.txt": "later\n"], in: other, message: "Later\n\nWith a body that is not the subject.")
        let fetched = try remote.seed.fetch(comparing: "main", listing: 1)
        XCTAssertEqual(fetched.comparison, GitRemoteComparison(branch: "main", local: ahead, localSubject: "Second", remote: later, remoteOnly: [GitLogEntry(commit: later, subject: "Later")], remoteOnlyCount: 2))
        XCTAssertTrue(fetched.updated.contains(GitRefUpdate(ref: "refs/remotes/origin/main", from: first, to: later)))
        XCTAssertEqual(try remote.seed.fetch(comparing: "main").comparison?.remoteOnly.map(\.commit), [later, theirs])
        assertGitError(.notFound) { try remote.seed.fetch(comparing: "feature") }
        assertGitError(.invalid) { try remote.seed.fetch(comparing: "-x") }
    }

    func testAFetchComparingABranchTheRemoteLacks() throws {
        let remote = try makeRemote(prefix: "apelin-lease")
        let first = try XCTUnwrap(remote.seed.head().commit)
        try remote.seed.createBranch("feature", at: first)
        XCTAssertEqual(try remote.seed.fetch(comparing: "feature").comparison, GitRemoteComparison(branch: "feature", local: first, localSubject: "First", remote: nil))
    }

    func testALeaseThatHoldsOverwritesTheBranch() throws {
        let (remote, _, theirs, mine) = try diverged()
        var seen: [String?] = []
        let result = try remote.seed.push(lease: GitLease(expectedCommit: theirs, localCommit: mine), remoteCommit: { seen.append($0) })
        XCTAssertEqual(result, GitPushResult(remote: "origin", branch: "main", commit: mine, from: theirs, forced: true))
        XCTAssertEqual(seen, [theirs])
        XCTAssertEqual(try remote.mainCommit(), mine)
        XCTAssertEqual(remote.seed.localConfigValue("branch.main.merge"), "refs/heads/main")
    }

    func testWithoutALeaseAPushIsNeverForced() throws {
        let (remote, _, theirs, _) = try diverged()
        assertGitError(.rejected) { try remote.seed.push() }
        XCTAssertEqual(try remote.mainCommit(), theirs)
    }

    func testALeaseOnABranchThatMovedPushesNothing() throws {
        let (remote, _, theirs, _) = try diverged()
        let other = try remote.clone()
        let later = try pushCommit(["Later.txt": "later\n"], in: other, message: "Later")

        var seen: [String?] = []
        assertGitError(.remoteChanged, containing: ["is at \(later) now, not \(theirs)", "nothing was pushed"]) {
            try remote.seed.push(lease: GitLease(expectedCommit: theirs), remoteCommit: { seen.append($0) })
        }
        XCTAssertEqual(seen, [later])
        XCTAssertEqual(try remote.mainCommit(), later)
    }

    func testALeaseOnABranchTheRemoteLacksPushesNothing() throws {
        let (remote, _, theirs, mine) = try diverged()
        try remote.seed.createBranch("feature", at: mine)
        assertGitError(.remoteChanged, containing: ["is gone"]) { try remote.seed.push(branch: "feature", lease: GitLease(expectedCommit: theirs)) }
        assertGitError(.notFound) { try remote.clone(branch: "feature") }
    }

    func testALeaseOnALocalBranchThatMovedPushesNothing() throws {
        let (remote, _, theirs, mine) = try diverged()
        let newer = try commit(["Newer.txt": "newer\n"], in: remote.seed, message: "Newer")
        assertGitError(.localChanged, containing: ["is at \(newer) now, not \(mine)"]) { try remote.seed.push(lease: GitLease(expectedCommit: theirs, localCommit: mine)) }
        XCTAssertEqual(try remote.mainCommit(), theirs)
    }

    func testALeaseNamesFullCommitIDs() throws {
        let (remote, _, theirs, _) = try diverged()
        for lease in [GitLease(expectedCommit: String(theirs.prefix(12))), GitLease(expectedCommit: theirs.uppercased()), GitLease(expectedCommit: theirs, localCommit: "HEAD")] {
            assertGitError(.invalid) { try remote.seed.push(lease: lease) }
        }
        XCTAssertEqual(try remote.mainCommit(), theirs)
    }

    /// Local transport skips CAS on update, so this proves receive-pack refuses a race through `git daemon`.
    func testTheRemoteRefusesAChangeMadeAfterTheCheck() throws {
        let (remote, _, theirs, _) = try diverged()
        let other = try remote.clone()
        let sneaked = try commit(["Sneaked.txt": "sneaked\n"], in: other, message: "Sneaked in")
        try other.createBranch("side", at: sneaked)
        _ = try other.push(branch: "side")

        let daemon = try GitDaemon(serving: remote.base)
        addTeardownBlock { daemon.stop() }
        try remote.seed.addRemote("daemon", url: daemon.url(for: "remote.git"))
        var moved = false
        assertGitError(.rejected) {
            try remote.seed.push(remote: "daemon", lease: GitLease(expectedCommit: theirs), remoteCommit: { found in
                XCTAssertEqual(found, theirs)
                if let process = launchGit(["--git-dir", remote.bare.path, "update-ref", "refs/heads/main", sneaked]) {
                    process.waitUntilExit()
                    moved = process.terminationStatus == 0
                }
            })
        }
        XCTAssertTrue(moved)
        XCTAssertEqual(try remote.mainCommit(), sneaked)
    }
}

private final class GitDaemon {
    private let process: Process
    private let port: UInt16

    init(serving base: URL) throws {
        for _ in 0 ..< 5 {
            let port = UInt16.random(in: 20000 ... 60000)
            guard let process = launchGit([
                "daemon", "--reuseaddr", "--listen=127.0.0.1", "--port=\(port)", "--export-all",
                "--enable=receive-pack", "--informative-errors", "--base-path=\(base.path)", base.path,
            ]) else { break }
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning, Date() < deadline {
                if Self.accepts(port) {
                    self.process = process
                    self.port = port
                    return
                }
                usleep(50000)
            }
            process.terminate()
            process.waitUntilExit()
        }
        throw XCTSkip("git daemon could not be started here")
    }

    func url(for path: String) -> String {
        "git://127.0.0.1:\(port)/\(path)"
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    private static func accepts(_ port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = loopbackAddress(port: port)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}
