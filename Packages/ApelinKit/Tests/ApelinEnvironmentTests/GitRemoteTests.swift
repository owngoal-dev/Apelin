import ApelinCore
@testable import ApelinEnvironment
@testable import ApelinGit
import ApelinProject
@testable import ApelinProtocol
import Foundation
import XCTest

// MARK: - Shared Git service fixture

struct GitServiceFixture {
    static let author = GitSignature(name: "Apelin Test", email: "test@apelin.invalid")
    static let nonHTTPSURLs = ["http://example.com/a.git", "ssh://example.com/a.git", "/tmp/a.git", "https://u:p@example.com/a.git"]

    let home: TemporaryHome
    let store = MemoryGitCredentialStore()
    var git: GitService

    init(_ test: XCTestCase, localRemotes: Bool = true) throws {
        home = try TemporaryHome(test)
        git = GitService(layout: home.layout, credentials: store)
        git.acceptsLocalRemotes = localRemotes
    }

    static func manifest(id: String, kind: String = "tweak") -> String {
        "{\n  \"schemaVersion\": 1,\n  \"projectID\": \"\(id)\",\n  \"kind\": \"\(kind)\",\n  \"displayName\": \"Pineora\"\n}\n"
    }

    func read(_ root: URL, _ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func write(_ root: URL, _ path: String, _ text: String) throws {
        try writeFile(text, to: root.appendingPathComponent(path))
    }

    func status(_ id: String) throws -> GitStatusResponse {
        try git.status(GitStatusRequest(projectID: id))
    }

    @discardableResult
    func commit(_ files: [String: String], in repo: GitRepository, message: String, push: Bool = false) throws -> String {
        for (path, text) in files {
            try write(repo.workdir, path, text)
        }
        try repo.stage(Array(files.keys))
        let id = try repo.commit(message: message, author: Self.author)
        if push {
            _ = try repo.push()
        }
        return id
    }

    func bareRemote(_ files: [String: String] = ["README": "one\n"], message: String = "First") throws -> (url: String, seed: GitRepository) {
        let bare = home.home.appendingPathComponent("remote-\(UUID().uuidString).git", isDirectory: true)
        try GitRepository.createBare(at: bare)
        let seed = try GitRepository.create(at: home.home.appendingPathComponent("seed-\(UUID().uuidString)", isDirectory: true))
        try seed.addRemote("origin", url: bare.path)
        _ = try commit(files, in: seed, message: message, push: true)
        return (bare.path, seed)
    }

    @discardableResult
    func project(name: String = "Space", id: String, kind: String = "workspace", gitInit: Bool = false) throws -> URL {
        let root = home.layout.data.projects.appendingPathComponent(name, isDirectory: true)
        try write(root, "apelin-project.json", #"{"schemaVersion": 1, "projectID": "\#(id)", "kind": "\#(kind)", "buildSystem": "external"}"#)
        if gitInit {
            _ = try GitRepository.create(at: root)
        }
        return root
    }

    func emptyWorkspace(name: String = "Space", automaticallyName: Bool = false) throws -> (id: String, root: URL) {
        let created = try ProjectStore(dataFolder: home.layout.data).createEmpty(name: name, automaticallyName: automaticallyName)
        return (created.projectID, URL(fileURLWithPath: created.path, isDirectory: true))
    }

    @discardableResult
    func cloneInto(_ id: String, url: String, reporter: TaskReporter = .silent) throws -> JSONValue {
        let req = GitCloneIntoRequest(projectID: id, url: url)
        return try git.cloneInto(req, into: git.checkCloneInto(req), reporter: reporter)
    }

    func diverged(id: String = "8a6f3c1e-0000-4000-8000-000000000201") throws -> (url: String, seed: GitRepository, work: GitRepository, theirs: String, mine: String) {
        let (url, seed) = try bareRemote()
        let root = try project(id: id)
        try cloneInto(id, url: url)
        let theirs = try commit(["README": "theirs\n"], in: seed, message: "Theirs", push: true)
        let work = try GitRepository(at: root)
        return try (url, seed, work, theirs, commit(["Mine.txt": "mine\n"], in: work, message: "Rewrite"))
    }

    func worker(localRemotes: Bool = false) -> (EnvironmentWorker, EventLog) {
        let log = EventLog()
        let worker = EnvironmentWorker(layout: home.layout, backend: FakeBackend(), installer: FakeInstaller()) { _, kind, payload in log.append(kind, payload) }
        worker.git.acceptsLocalRemotes = localRemotes
        return (worker, log)
    }
}

func send(_ worker: EnvironmentWorker, _ req: some OperationRequest, taskID: TaskID? = nil, resumed: Bool = false) async throws -> WireReply {
    try await worker.handle(ChannelRequest(request: WireRequest(req), descriptors: [], taskID: taskID, resumed: resumed)).0
}

func decodeReply<R: OperationRequest>(_ worker: EnvironmentWorker, _ req: R) async throws -> R.Response {
    try await JSONCoding.decode(R.Response.self, from: send(worker, req).result.get())
}

func runTask(_ worker: EnvironmentWorker, _ req: some OperationRequest, taskID: TaskID, resumed: Bool = false, log: EventLog) async throws -> JSONValue {
    _ = try await send(worker, req, taskID: taskID, resumed: resumed).result.get()
    let state = await log.waitForTerminalState()
    return try XCTUnwrap(state)
}

// MARK: - Remote operations, leases, remotes & settings

final class GitRemoteServiceTests: XCTestCase {
    func testCloneIntoFetchPullPushAndCancellation() throws {
        let f = try GitServiceFixture(self)
        let (url, seed) = try f.bareRemote()
        let id = "8a6f3c1e-0000-4000-8000-000000000101"
        let root = try f.project(id: id)
        try f.write(root, "apelin-icon.png", "icon")
        try f.write(root, "Attachments/x", "a")

        let log = EventLog()
        let first = try XCTUnwrap(seed.head().commit)
        XCTAssertEqual(try f.cloneInto(id, url: url, reporter: log.reporter), .object(["branch": .string("main"), "commit": .string(first), "projectID": .string(id), "projectFile": .string("project")]))
        XCTAssertTrue(log.events.first?.0 == "stage" && log.events.first?.1?["stage"]?.stringValue == "fetching" && log.events.filter { $0.0 == "progress" }.allSatisfy { $0.1?["stage"]?.stringValue == "fetching" })
        let exclude = try f.read(root, ".git/info/exclude")
        XCTAssertTrue(try f.status(id) == GitStatusResponse(branch: "main", head: first, entries: []) && GitService.apelinFiles.allSatisfy { exclude.contains($0 + "\n") })
        assertApelinError(.conflict) { try f.git.checkCloneInto(GitCloneIntoRequest(projectID: id, url: url)) }

        // Fetch, pull, push & cancellation on the cloned workspace.
        XCTAssertEqual(try f.git.pull(f.git.preparePull(GitPullRequest(projectID: id)), reporter: .silent), .object(["branch": .string("main"), "from": .string(first), "to": .string(first), "upToDate": .bool(true)]))
        let second = try f.commit(["README": "two\n"], in: seed, message: "Second", push: true)
        XCTAssertEqual(try f.git.fetch(f.git.prepareFetch(GitFetchRequest(projectID: id)), reporter: .silent), .object(["remote": .string("origin"), "updated": .array([.object(["ref": .string("refs/remotes/origin/main"), "from": .string(first), "to": .string(second)])])]))
        XCTAssertEqual(try f.git.pull(f.git.preparePull(GitPullRequest(projectID: id)), reporter: .silent), .object(["branch": .string("main"), "from": .string(first), "to": .string(second), "upToDate": .bool(false)]))
        XCTAssertEqual(try f.read(root, "README"), "two\n")

        let third = try f.commit(["main.c": "int x;\n"], in: GitRepository(at: root), message: "Third")
        let pushLog = EventLog()
        XCTAssertEqual(try f.git.push(f.git.preparePush(GitPushRequest(projectID: id)), reporter: pushLog.reporter), .object(["remote": .string("origin"), "branch": .string("main"), "commit": .string(third), "from": .string(second)]))
        XCTAssertEqual(pushLog.events.first?.1?["stage"]?.stringValue, "pushing")

        _ = try seed.pull()
        _ = try f.commit(["blob": String(repeating: "x", count: 64 * 1024)], in: seed, message: "Blob", push: true)
        let flag = CancellationFlag()
        flag.cancel()
        assertApelinError(.cancelled) { try f.git.fetch(f.git.prepareFetch(GitFetchRequest(projectID: id)), reporter: TaskReporter(cancellation: flag) { _, _ in }) }

        // Pre-flight checkCloneInto: kind, HTTPS-only URLs, branch, untouched vs committed repo.
        let tweak = "8a6f3c1e-0000-4000-8000-000000000102", space = "8a6f3c1e-0000-4000-8000-000000000103"
        try f.project(name: "Tweak", id: tweak, kind: "tweak")
        let spaceRoot = try f.project(name: "Space2", id: space), strict = GitService(layout: f.home.layout)
        assertApelinError(.badRequest) { try strict.checkCloneInto(GitCloneIntoRequest(projectID: tweak, url: "https://example.com/a.git")) }
        for bad in GitServiceFixture.nonHTTPSURLs {
            assertApelinError(.badRequest) { try strict.checkCloneInto(GitCloneIntoRequest(projectID: space, url: bad)) }
        }
        assertApelinError(.badRequest) { try strict.checkCloneInto(GitCloneIntoRequest(projectID: space, url: "https://example.com/a.git", branch: "-x")) }
        let repo = try GitRepository.create(at: spaceRoot)
        XCTAssertNoThrow(try strict.checkCloneInto(GitCloneIntoRequest(projectID: space, url: "https://example.com/a.git")))
        _ = try f.commit(["x": "x\n"], in: repo, message: "Mine")
        assertApelinError(.conflict) { try strict.checkCloneInto(GitCloneIntoRequest(projectID: space, url: "https://example.com/a.git")) }
    }

    func testHTTPSPolicyPushURLAndRewrites() throws {
        let f = try GitServiceFixture(self)
        let bare = f.home.home.appendingPathComponent("empty.git", isDirectory: true)
        try GitRepository.createBare(at: bare)
        let (id, root) = try f.emptyWorkspace(name: "Fresh")
        let repo = try GitRepository(at: root), strict = GitService(layout: f.home.layout)

        // Push with URL rejects non-HTTPS and pushInsteadOf rewrites without leaving a remote behind.
        for bad in GitServiceFixture.nonHTTPSURLs {
            assertApelinError(.badRequest) { try strict.preparePush(GitPushRequest(projectID: id, url: bad)) }
        }
        try repo.setLocalConfigValue("https://example.com/a.git", for: "url.http://example.com/a.git.pushInsteadOf")
        assertApelinError(.badRequest) { try strict.preparePush(GitPushRequest(projectID: id, url: "https://example.com/a.git")) }
        XCTAssertNil(repo.remoteURL())
        XCTAssertNoThrow(try strict.preparePush(GitPushRequest(projectID: id, remote: "https", url: "https://example.com/b.git")))
        XCTAssertEqual(repo.remoteURL("https"), "https://example.com/b.git")

        let commit = try f.git.commit(GitCommitRequest(projectID: id, message: "First", authorName: "A", authorEmail: "a@apelin.invalid", all: true)).commitID
        assertApelinError(.notFound, reason: .noSuchRemote) { try f.git.preparePush(GitPushRequest(projectID: id)) }
        XCTAssertEqual(try f.git.push(f.git.preparePush(GitPushRequest(projectID: id, url: bare.path)), reporter: .silent), .object(["remote": .string("origin"), "branch": .string("main"), "commit": .string(commit)]))
        XCTAssertTrue(repo.remoteURL() == bare.path && repo.localConfigValue("branch.main.remote") == "origin")
        XCTAssertNoThrow(try f.git.preparePush(GitPushRequest(projectID: id, url: bare.path)))
        XCTAssertNoThrow(try f.git.fetch(f.git.prepareFetch(GitFetchRequest(projectID: id)), reporter: .silent))
        assertApelinError(.conflict, reason: .remoteURLDiffers) { try f.git.preparePush(GitPushRequest(projectID: id, url: "/elsewhere.git")) }
        XCTAssertEqual(repo.remoteURL(), bare.path)

        // Strict HTTPS checks, bad branch, pushInsteadOf rewrite, and pushurl on existing remote.
        assertApelinError(.badRequest) { try strict.prepareFetch(GitFetchRequest(projectID: id)) }
        assertApelinError(.badRequest) { try strict.preparePull(GitPullRequest(projectID: id)) }
        assertApelinError(.badRequest) { try strict.preparePush(GitPushRequest(projectID: id)) }
        assertApelinError(.notFound, reason: .noSuchRemote) { try strict.prepareFetch(GitFetchRequest(projectID: id, remote: "upstream")) }
        assertApelinError(.badRequest) { try f.git.preparePush(GitPushRequest(projectID: id, branch: "a..b")) }
        try repo.setLocalConfigValue(bare.path, for: "url.http://example.com/a.git.pushInsteadOf")
        assertApelinError(.badRequest) { try f.git.preparePush(GitPushRequest(projectID: id)) }
        try repo.setLocalConfigValue("http://example.com/a.git", for: "remote.https.pushurl")
        assertApelinError(.badRequest) { try f.git.preparePush(GitPushRequest(projectID: id, remote: "https")) }
    }

    func testForcePushWithLeaseAndComparison() throws {
        let f = try GitServiceFixture(self)
        let id = "8a6f3c1e-0000-4000-8000-000000000201"
        let (url, seed, work, theirs, mine) = try f.diverged(id: id)

        let fetched = try f.git.fetch(f.git.prepareFetch(GitFetchRequest(projectID: id, branch: "main")), reporter: .silent)
        XCTAssertEqual(try XCTUnwrap(fetched["comparison"]).decode(GitBranchComparison.self), GitBranchComparison(
            branch: "main", local: mine, localSubject: "Rewrite", remote: theirs, pushURL: url,
            remoteOnly: [GitCommitSummary(commit: theirs, subject: "Theirs")], remoteOnlyCount: 1,
        ))
        XCTAssertNil(try f.git.fetch(f.git.prepareFetch(GitFetchRequest(projectID: id)), reporter: .silent)["comparison"])
        assertApelinError(.notFound) { try f.git.prepareFetch(GitFetchRequest(projectID: id, branch: "feature")) }
        assertApelinError(.badRequest) { try f.git.prepareFetch(GitFetchRequest(projectID: id, branch: "a..b")) }

        for bad in ["abc", theirs.uppercased(), ""] {
            assertApelinError(.badRequest) { try f.git.preparePush(GitPushRequest(projectID: id, forceWithLease: GitPushLease(expectedCommit: bad, localCommit: mine))) }
        }
        assertApelinError(.conflict, reason: .localChanged) { try f.git.preparePush(GitPushRequest(projectID: id, forceWithLease: GitPushLease(expectedCommit: theirs, localCommit: theirs))) }
        assertApelinError(.conflict, reason: .rejected) { try f.git.push(f.git.preparePush(GitPushRequest(projectID: id)), reporter: .silent) }

        let log = EventLog()
        XCTAssertEqual(try f.git.push(f.git.preparePush(GitPushRequest(projectID: id, forceWithLease: GitPushLease(expectedCommit: theirs, localCommit: mine))), reporter: log.reporter), .object(["remote": .string("origin"), "branch": .string("main"), "commit": .string(mine), "from": .string(theirs), "forced": .bool(true)]))
        XCTAssertEqual(log.last("lease"), .object(["branch": .string("main"), "expectedCommit": .string(theirs), "localCommit": .string(mine), "found": .string(theirs), "held": .bool(true)]))
        XCTAssertTrue(try log.kinds.firstIndex(of: "lease") == 1 && seed.fetch(comparing: "main").comparison?.remote == mine)

        // Stale remote lease refuses without pushing and emits held=false.
        let again = try f.commit(["Again.txt": "again\n"], in: work, message: "Again")
        let later = try f.commit(["Later.txt": "later\n"], in: seed, message: "Later")
        _ = try seed.push(lease: GitLease(expectedCommit: mine))
        let refusedLog = EventLog()
        assertApelinError(.conflict, reason: .remoteChanged, containing: "nothing was pushed") {
            try f.git.push(f.git.preparePush(GitPushRequest(projectID: id, forceWithLease: GitPushLease(expectedCommit: mine, localCommit: again))), reporter: refusedLog.reporter)
        }
        XCTAssertTrue(try refusedLog.last("lease")?["held"] == .bool(false) && refusedLog.last("lease")?["found"] == .string(later) && seed.fetch(comparing: "main").comparison?.remote == later)
    }

    func testRemotesManageValidateAndSanitize() throws {
        let f = try GitServiceFixture(self)
        let (id, root) = try f.emptyWorkspace(name: "Pineora")
        XCTAssertEqual(try f.git.remotes(GitRemoteListRequest(projectID: id)).remotes, [])
        XCTAssertEqual(try f.git.setRemote(GitRemoteSetRequest(projectID: id, name: "origin", url: "https://github.com/owngoal-dev/Pineora.git")), GitRemoteSetResponse(remote: GitRemoteSummary(name: "origin", url: "https://github.com/owngoal-dev/Pineora.git")))
        _ = try f.git.setRemote(GitRemoteSetRequest(projectID: id, name: "upstream", url: "https://example.com/upstream.git"))
        XCTAssertEqual(try f.git.remotes(GitRemoteListRequest(projectID: id)).remotes.map(\.name), ["origin", "upstream"])

        let repo = try GitRepository(at: root)
        try repo.setLocalConfigValue("https://example.com/push.git", for: "remote.origin.pushurl")
        XCTAssertEqual(try f.git.remotes(GitRemoteListRequest(projectID: id)).remotes.first?.pushURL, "https://example.com/push.git")
        XCTAssertEqual(try f.git.setRemote(GitRemoteSetRequest(projectID: id, name: "origin", url: "https://example.com/moved.git")), GitRemoteSetResponse(remote: GitRemoteSummary(name: "origin", url: "https://example.com/moved.git"), previousURL: "https://github.com/owngoal-dev/Pineora.git"))
        XCTAssertTrue(repo.localConfigValue("remote.origin.pushurl") == nil && repo.remotePushURL("origin") == "https://example.com/moved.git")

        try repo.setLocalConfigValue("upstream", for: "branch.main.remote")
        _ = try f.git.removeRemote(GitRemoteRemoveRequest(projectID: id, name: "upstream"))
        XCTAssertTrue(try f.git.remotes(GitRemoteListRequest(projectID: id)).remotes.map(\.name) == ["origin"] && repo.localConfigValue("branch.main.remote") == nil)
        assertApelinError(.notFound, reason: .noSuchRemote) { try f.git.removeRemote(GitRemoteRemoveRequest(projectID: id, name: "upstream")) }

        // Strict URL/name validation & credential redaction.
        let strict = GitService(layout: f.home.layout)
        let badURLs = GitServiceFixture.nonHTTPSURLs + ["git@github.com:a/b.git", "https://user:token@example.com/a.git", "https://token@example.com/a.git", "https://example.com/a.git?access_token=x", "https://example.com/a.git#frag", "https://example.com/a b.git", "https://example.com/a.git\n[core]", "https://"]
        for bad in badURLs {
            XCTAssertFalse(assertApelinError(.badRequest) { try strict.setRemote(GitRemoteSetRequest(projectID: id, name: "tmp", url: bad)) }?.description.contains("token@") == true)
        }
        for bad in ["", "-x", "--upload-pack=evil", ".hidden", "a..b", "../x", "/abs", "a/b", "x.lock", "x.", "with space", "https://example.com/a.git", "git@github.com:a/b", String(repeating: "a", count: 65), "a\0b"] {
            assertApelinError(.badRequest) { try strict.setRemote(GitRemoteSetRequest(projectID: id, name: bad, url: "https://example.com/a.git")) }
            XCTAssertThrowsError(try strict.removeRemote(GitRemoteRemoveRequest(projectID: id, name: bad)), bad)
        }
        XCTAssertNil(repo.remoteURL("tmp"))
        XCTAssertNoThrow(try strict.setRemote(GitRemoteSetRequest(projectID: id, name: "up_stream-2.x", url: "https://example.com:8443/a.git")))

        try repo.addRemote("cred", url: "https://ada:ghp_secret@github.com/a/b.git?token=x")
        let listed = try f.git.remotes(GitRemoteListRequest(projectID: id)).remotes
        XCTAssertTrue(try listed.contains(GitRemoteSummary(name: "cred", url: "https://github.com/a/b.git", hidesCredential: true)) && !String(decoding: JSONCoding.encode(listed), as: UTF8.self).contains("secret"))
        XCTAssertEqual(try f.git.setRemote(GitRemoteSetRequest(projectID: id, name: "cred", url: "https://github.com/a/b.git")).previousURL, "https://github.com/a/b.git")

        assertApelinError(.badRequest, containing: "is an address, not a remote's name") { try f.git.prepareFetch(GitFetchRequest(projectID: id, remote: "https://github.com/owngoal-dev/Pineora.git")) }
        XCTAssertNil(assertApelinError(.badRequest) { try f.git.preparePull(GitPullRequest(projectID: id, remote: "https://github.com/owngoal-dev/Pineora.git")) }?.reason)
        assertApelinError(.notFound, reason: .noSuchRemote) { try f.git.preparePull(GitPullRequest(projectID: id, remote: "upstream")) }
    }

    func testAuthorSettingsCredentialsAndErrorMapping() throws {
        let f = try GitServiceFixture(self)
        XCTAssertEqual(try f.git.settings(), GitSettingsResponse())
        _ = try f.git.setAuthor(GitAuthorSetRequest(authorName: "  Ada  ", authorEmail: "ada@apelin.invalid"))
        XCTAssertEqual(try f.git.settings(), GitSettingsResponse(authorName: "Ada", authorEmail: "ada@apelin.invalid"))
        _ = try f.git.setAuthor(GitAuthorSetRequest(authorName: "Ada", authorEmail: ""))
        XCTAssertTrue(try f.git.settings() == GitSettingsResponse(authorName: "Ada") && !String(contentsOf: f.home.layout.gitSettings, encoding: .utf8).contains("authorEmail"))
        _ = try f.git.setAuthor(GitAuthorSetRequest(authorName: nil, authorEmail: nil))
        XCTAssertEqual(try f.git.settings(), GitSettingsResponse())
        for bad in ["Two\nLines", "<ada>", String(repeating: "a", count: 257)] {
            assertApelinError(.badRequest) { try f.git.setAuthor(GitAuthorSetRequest(authorName: bad, authorEmail: nil)) }
        }
        for (h, u, t) in [("GitHub.com", "ada", "secret-one"), ("git.example.com:08443", "bob", "secret-two"), ("github.com", "ada2", "secret-three")] {
            _ = try f.git.setCredential(GitCredentialSetRequest(host: h, username: u, token: t))
        }
        let settings = try f.git.settings()
        XCTAssertEqual(settings.credentials, [GitCredentialSummary(host: "git.example.com:8443", username: "bob"), GitCredentialSummary(host: "github.com", username: "ada2")])
        XCTAssertTrue(try !String(decoding: JSONCoding.encode(settings), as: UTF8.self).contains("secret") && f.store.credential(forHost: "github.com") == GitCredential(username: "ada2", token: "secret-three"))
        for (url, expected) in [("https://GITHUB.com/a/b.git", "ada2"), ("https://www.github.com/a/b.git", nil), ("https://github.com:443/a/b.git", nil), ("http://github.com/a/b.git", nil), ("https://git.example.com:8443/x.git", "bob"), ("https://git.example.com/x.git", nil)] {
            XCTAssertEqual(f.git.credentialLookup(url)?.username, expected, url)
        }
        for host in ["GITHUB.COM", "never.example.com"] {
            _ = try f.git.removeCredential(GitCredentialRemoveRequest(host: host))
        }
        XCTAssertEqual(try f.git.settings().credentials, [GitCredentialSummary(host: "git.example.com:8443", username: "bob")])
        XCTAssertTrue(try GitService.credentialHost("GitHub.com") == "github.com" && GitService.credentialHost("host:0080") == "host:80")
        for bad in ["", "https://github.com", "github.com/a", "ada@github.com", "git hub.com", "github.com\n", "a\0b", ":443", "host:", "host:http", "host:0", "host:65536", "host:1:2"] {
            assertApelinError(.badRequest) { try GitService.credentialHost(bad) }
        }
        for (user, token) in [("", "t"), ("  ", "t"), ("a:b", "t"), ("a", ""), ("a", "one\ntwo"), ("a", "one\rtwo"), ("a", String(repeating: "t", count: 4097))] {
            XCTAssertFalse(assertApelinError(.badRequest) { try f.git.setCredential(GitCredentialSetRequest(host: "github.com", username: user, token: token)) }?.description.contains("one") == true)
        }
        XCTAssertNoThrow(try f.git.setCredential(GitCredentialSetRequest(host: "github.com", username: "a", token: String(repeating: "t", count: 4096))))
        assertApelinError(.badRequest) { try f.git.removeCredential(GitCredentialRemoveRequest(host: "a/b")) }
        let mappings: [(GitError.Kind, ApelinError.Code, ApelinError.Reason?)] = [
            (.authenticationFailed, .denied, .authenticationRequired), (.conflict, .conflict, nil), (.cancelled, .cancelled, nil),
            (.rejected, .conflict, .rejected), (.notFastForward, .conflict, .notFastForward),
            (.remoteChanged, .conflict, .remoteChanged), (.localChanged, .conflict, .localChanged), (.headChanged, .conflict, .headChanged),
        ]
        for (kind, code, reason) in mappings {
            let mapped = GitService.apelinError(GitError(kind, "x"))
            XCTAssertTrue(mapped.code == code && mapped.reason == reason, "\(kind): \(mapped)")
        }
    }

    func testWorkerServesRemotesSettingsAndTaskErrors() async throws {
        let f = try GitServiceFixture(self)
        let tweak = "8a6f3c1e-0000-4000-8000-000000000105"
        try f.project(name: "Tweak", id: tweak, kind: "tweak")
        let (worker, log) = f.worker(localRemotes: true)
        let badImport = try await send(worker, GitCloneIntoRequest(projectID: tweak, url: "https://example.com/a.git"), taskID: TaskID("import"))
        assertApelinError(.badRequest) { try badImport.result.get() }
        XCTAssertEqual(log.kinds, [])
        _ = try f.diverged(id: "8a6f3c1e-0000-4000-8000-000000000109")
        let state = try await runTask(worker, GitPullRequest(projectID: "8a6f3c1e-0000-4000-8000-000000000109"), taskID: TaskID("pull"), log: log)
        XCTAssertTrue(state["state"]?.stringValue == TaskState.failed.rawValue && state["reason"]?.stringValue == "notFastForward" && state["message"]?.stringValue != nil)
        _ = try await send(worker, GitCredentialSetRequest(host: "github.com", username: "ada", token: "secret")).result.get()
        let settings = try await decodeReply(worker, GitSettingsRequest())
        XCTAssertEqual(settings.credentials, [GitCredentialSummary(host: "github.com", username: "ada")])
        let (wsID, _) = try f.emptyWorkspace(name: "WorkerWS")
        _ = try await send(worker, GitRemoteSetRequest(projectID: wsID, name: "origin", url: "https://example.com/a.git")).result.get()
        let remotes = try await decodeReply(worker, GitRemoteListRequest(projectID: wsID))
        XCTAssertEqual(remotes.remotes, [GitRemoteSummary(name: "origin", url: "https://example.com/a.git")])
        _ = try await send(worker, GitRemoteRemoveRequest(projectID: wsID, name: "origin")).result.get()
    }
}

// MARK: - Repository manifest settling on import (issue #32)

final class GitImportManifestTests: XCTestCase {
    private let theirID = "5f0c2a8e-1b7d-4c39-9e46-0a1b2c3d4e5f"

    func testRepositoryManifestWinsAndSubfolderIsPlainFile() throws {
        let f = try GitServiceFixture(self)
        let text = GitServiceFixture.manifest(id: theirID)
        let (url, _) = try f.bareRemote(["apelin-project.json": text, "Sources/Tweak.m": "int x;\n"], message: "Pineora")
        let (wsID, root) = try f.emptyWorkspace(automaticallyName: true)

        let result = try f.cloneInto(wsID, url: url)
        XCTAssertTrue(result["projectFile"]?.stringValue == "repository" && result["projectID"]?.stringValue == theirID)
        XCTAssertTrue(try f.read(root, "apelin-project.json") == text && f.status(theirID).entries.isEmpty && ProjectLocator(layout: f.home.layout).locate(theirID).root.path == root.path)
        let exclude = try f.read(root, ".git/info/exclude")
        XCTAssertTrue(try !exclude.contains("/apelin-project.json\n") && exclude.contains("/apelin-icon.png\n") && FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.contains("apelin-replaced") })

        let (subURL, _) = try f.bareRemote(["Tweak/apelin-project.json": text], message: "Sub")
        let (ws2, root2) = try f.emptyWorkspace(name: "Sub", automaticallyName: true)
        let before = try f.read(root2, "apelin-project.json")
        let sub = try f.cloneInto(ws2, url: subURL)
        XCTAssertTrue(try sub["projectFile"]?.stringValue == "project" && sub["projectID"]?.stringValue == ws2 && f.read(root2, "apelin-project.json") == before && f.read(root2, "Tweak/apelin-project.json") == text && f.read(root2, ".git/info/exclude").contains("/apelin-project.json\n"))
    }

    func testWorkspaceKeepsItsIDWhenReferencedOrNonApelin() throws {
        for label in ["otherProject", "wsSession", "wsInstructions", "leftoverBuilds", "leftoverSession", "leftoverMemory", "leftoverInstructions", "nonApelinID"] {
            let f = try GitServiceFixture(self)
            let data = f.home.layout.data
            let (url, _) = try f.bareRemote(["apelin-project.json": GitServiceFixture.manifest(id: label == "nonApelinID" ? "Builds" : theirID)], message: "Pineora")
            let (wsID, root) = try f.emptyWorkspace(automaticallyName: true)
            switch label {
            case "otherProject": try f.write(data.projects, "Original/apelin-project.json", GitServiceFixture.manifest(id: theirID))
            case "wsSession": try f.write(data.sessions, "s1/session.json", #"{"id":"s","project":{"id":"\#(wsID)","name":"Space"}}"#)
            case "wsInstructions": try CustomInstructionsStore(root: data.root).save("Patch.", for: .project(wsID), replacing: "")
            case "leftoverBuilds": try FileManager.default.createDirectory(at: data.root.appendingPathComponent("Builds/\(theirID)"), withIntermediateDirectories: true)
            case "leftoverSession": try f.write(data.sessions, "old/session.json", #"{"project":{"id":"\#(theirID)","name":"Gone"}}"#)
            case "leftoverMemory":
                let store = MemoryStore(root: data.root)
                _ = try store.save(MemoryRecord(title: "Hooks", body: "SpringBoard", projectID: theirID), revision: store.read().revision)
            case "leftoverInstructions": try CustomInstructionsStore(root: data.root).save("Hooks.", for: .project(theirID), replacing: "")
            default: break
            }
            let result = try f.cloneInto(wsID, url: url)
            XCTAssertTrue(try result["projectFile"]?.stringValue == "repositoryWithProjectID" && result["projectID"]?.stringValue == wsID && f.read(root, "apelin-project.json") == GitServiceFixture.manifest(id: wsID), label)
            if label == "otherProject" {
                XCTAssertEqual(try f.status(wsID).entries, [GitStatusEntry(path: "apelin-project.json", index: " ", worktree: "M")])
            }
        }
    }

    func testInvalidManifestAndNonBareWorkspaceRefused() throws {
        let f = try GitServiceFixture(self)
        try f.write(f.home.layout.data.projects, "Original/apelin-project.json", GitServiceFixture.manifest(id: theirID))
        for (index, text) in ["[1, 2]", #"{"kind": "tweak"}"#, "not json", #"{"projectID": ""}"#, #"{"projectID": "\#(theirID)", "note": "\#(theirID)"}"#].enumerated() {
            let (url, _) = try f.bareRemote(["apelin-project.json": text, "README": "hello\n"], message: "Bad")
            let (wsID, root) = try f.emptyWorkspace(name: "Bad\(index)", automaticallyName: true)
            let before = try f.read(root, "apelin-project.json")
            assertApelinError(.badRequest, containing: "apelin-project.json") { try f.cloneInto(wsID, url: url) }
            XCTAssertTrue(try f.read(root, "apelin-project.json") == before && FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == [".git", "apelin-project.json"] && GitRepository(at: root).isUntouched, text)
        }

        let (url, _) = try f.bareRemote(["apelin-project.json": GitServiceFixture.manifest(id: theirID)], message: "Pineora")
        let (wsID, root) = try f.emptyWorkspace(name: "NonBare", automaticallyName: true)
        let declared = #"{"schemaVersion":1,"projectID":"\#(wsID)","kind":"workspace","external":{"script":"build.sh"}}"#
        try f.write(root, "apelin-project.json", declared)
        assertApelinError(.conflict) { try f.cloneInto(wsID, url: url) }
        XCTAssertEqual(try f.read(root, "apelin-project.json"), declared)
    }
}
