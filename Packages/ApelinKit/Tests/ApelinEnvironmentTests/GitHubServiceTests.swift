import ApelinCore
import ApelinDebArchive
import ApelinDebian
@testable import ApelinEnvironment
import ApelinGit
@testable import ApelinProtocol
import Foundation
import XCTest

// MARK: - Shared test helpers & unified GitHub API mock

func installApp(_ installRoot: String, version: Any = "0.2.7", build: Any = "18") throws {
    let app = URL(fileURLWithPath: installRoot).appendingPathComponent("Applications/Apelin.app", isDirectory: true)
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    let plist: [String: Any] = ["CFBundleIdentifier": "wiki.qaq.apelin", "CFBundleShortVersionString": version, "CFBundleVersion": build]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: app.appendingPathComponent("Info.plist"))
}

func makeDeb(in dataRoot: URL, project: String = "p", package: String = "com.example.tweak", version: String = "1.0", architecture: String = "iphoneos-arm64", marker: UInt8 = 1) throws -> URL {
    var control = DebianControlFile(package: package, version: version, architecture: architecture, description: "Test")
    control["Section"] = "Tweaks"
    var writer = DebPackageWriter(control: control)
    writer.controlCompression = .gzip; writer.entries = [.file("/var/jb/usr/share/test/\(package)", contents: Data([marker]))]
    let folder = dataRoot.appendingPathComponent("Builds/\(project)/\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("out.deb")
    try writer.write(toPath: url.path)
    return url
}

func sha256Tag(_ url: URL) throws -> String {
    try "sha256:" + TransferDigest.file(url).sha256
}

/// Unified in-memory GitHub REST API mock shared by GitHubService and Distribution tests.
final class FakeGitHub: @unchecked Sendable {
    static let defaultToken = "gho_testtoken0123456789abc"

    struct Request {
        let method, path: String; let url: URL; let rawBody: Data?; let body: [String: Any]?
        init(method: String, path: String, url: URL, rawBody: Data? = nil, body: [String: Any]? = nil) {
            self.method = method; self.path = path; self.url = url; self.rawBody = rawBody; self.body = body
        }
    }

    struct Issue {
        var title: String; var body, htmlURL: String?
        var author = "someone", state = "open"; var isPullRequest = false
    }

    struct Workflow {
        var id: Int; var name, path: String; var state = "active"
        func json(_ fullName: String) -> [String: Any] {
            ["id": id, "name": name, "path": path, "state": state, "html_url": "https://github.com/\(fullName)/actions/workflows/\((path as NSString).lastPathComponent)"]
        }
    }

    struct WorkflowRun {
        var id: Int; var name, displayTitle, status: String; var conclusion: String?
        var event = "workflow_dispatch", branch = "main", sha = "abcdef1234567890"
        var workflowID: Int?
        var workflowFile: String?
        func json(_ fullName: String) -> [String: Any] {
            var obj: [String: Any] = [
                "id": id, "name": name, "display_title": displayTitle, "status": status,
                "event": event, "head_branch": branch, "head_sha": sha,
                "html_url": "https://github.com/\(fullName)/actions/runs/\(id)",
                "created_at": "2026-04-01T10:00:00Z", "updated_at": "2026-04-01T10:05:00Z",
            ]
            if let conclusion {
                obj["conclusion"] = conclusion
            }
            return obj
        }
    }

    struct Asset {
        var id: Int; var name: String; var state = "uploaded", contentType = "application/octet-stream"
        var bytes: Data; var digested = true
        var json: [String: Any] {
            [
                "id": id, "name": name, "state": state, "size": bytes.count, "content_type": contentType,
                "digest": digested ? DistributionService.digest(bytes) as Any : NSNull(),
                "url": "https://api.github.com/repos/x/y/releases/assets/\(id)",
                "browser_download_url": "https://github.com/x/y/releases/download/v/\(name)",
            ]
        }
    }

    struct Release {
        var id: Int; var tag, target: String; var name, body, makeLatest: String?
        var draft: Bool; var prerelease = false; var immutable: Bool?; var assets: [Asset] = []
        var uploadHost = "uploads.github.com"

        func json(_ fullName: String) -> [String: Any] {
            var object: [String: Any] = [
                "id": id, "tag_name": tag, "target_commitish": target, "name": name as Any? ?? NSNull(),
                "body": body as Any? ?? NSNull(), "draft": draft, "prerelease": prerelease,
                "html_url": draft ? "https://github.com/\(fullName)/releases/tag/untagged-\(id)" : "https://github.com/\(fullName)/releases/tag/\(tag)",
                "upload_url": "https://\(uploadHost)/repos/\(fullName)/releases/\(id)/assets{?name,label}",
                "url": "https://api.github.com/repos/\(fullName)/releases/\(id)", "assets": assets.map(\.json),
            ]
            if let immutable {
                object["immutable"] = immutable
            }
            return object
        }
    }

    private let lock = NSLock()
    var expectedToken = FakeGitHub.defaultToken, login = "someone", forcedMessage = "Bad credentials"
    var organizations: [String: Bool] = [:], repositories: [String: [String: Any]] = [:], pages: [String: [String: Any]] = [:]
    var refusePages = false; var starred: Set<String> = []; var issues: [String: [Int: Issue]] = [:]
    var nextIssue = 42; var nextComment = 900; var tags: [String: (type: String, sha: String)] = [:]; var tagObjects: [String: String] = [:]
    var workflows: [String: [Workflow]] = [:]; var workflowRuns: [String: [WorkflowRun]] = [:]
    var releases: [Release] = []; var latestTag: String?; var forcedStatus: Int?; var forcedErrors: [[String: String]] = []
    private var nextID = 100
    private(set) var requests: [Request] = [], downloads: [Int] = []

    var changes: [String] {
        requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.path)" }
    }

    var edits: [[String: String]] {
        requests.filter { $0.method == "PATCH" }.compactMap { $0.body as? [String: String] }
    }

    var exchange: GitHubAPI.Exchange {
        { try self.answer($0) }
    }

    func wire(_ service: inout DistributionService) {
        service.exchange = exchange; service.upload = { try self.receive($0, $1) }; service.download = { try self.send($0) }
    }

    func asset(_ name: String, _ bytes: Data, digested: Bool = true, state: String = "uploaded") -> Asset {
        nextID += 1; return Asset(id: nextID, name: name, state: state, bytes: bytes, digested: digested)
    }

    @discardableResult
    func addRepo(_ name: String, owner: String? = nil, defaultBranch: String = "main", push: Bool = true, isPrivate: Bool = false, description: Any? = nil) -> [String: Any] {
        let owner = owner ?? login
        let repo: [String: Any] = [
            "name": name, "full_name": "\(owner)/\(name)", "owner": ["login": owner], "private": isPrivate,
            "description": description ?? NSNull(), "html_url": "https://github.com/\(owner)/\(name)",
            "clone_url": "https://github.com/\(owner)/\(name).git", "default_branch": defaultBranch,
            "has_pages": false, "permissions": ["push": push],
        ]
        repositories["\(owner)/\(name)"] = repo; return repo
    }

    private func reply(_ request: URLRequest, _ status: Int, _ object: Any = [String: Any]()) -> (Data, HTTPURLResponse) {
        let data = status == 204 ? Data() : try! JSONSerialization.data(withJSONObject: object)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    private func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedToken)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-GitHub-Api-Version"), "2022-11-28")
        XCTAssertEqual(request.url?.host, "api.github.com")
        let method = request.httpMethod ?? "GET", path = request.url!.path
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return lock.withLock {
            requests.append(Request(method: method, path: path, url: request.url!, rawBody: request.httpBody, body: body))
            let notFound = reply(request, 404, ["message": "Not Found"])
            if let status = forcedStatus {
                let obj: [String: Any] = forcedErrors.isEmpty ? ["message": forcedMessage] : ["message": forcedMessage, "errors": forcedErrors]
                return reply(request, status, obj)
            }
            func createRepo(owner: String) -> (Data, HTTPURLResponse) {
                let name = body?["name"] as? String ?? ""
                guard repositories["\(owner)/\(name)"] == nil else {
                    return reply(request, 422, ["message": "Repository creation failed.", "errors": [["resource": "Repository", "field": "name", "message": "name already exists on this account"]]])
                }
                return reply(request, 201, addRepo(name, owner: owner, isPrivate: body?["private"] as? Bool ?? false, description: body?["description"]))
            }
            let parts = path.split(separator: "/").map(String.init), p = parts + ["", "", "", ""]
            switch (method, parts.count, p[0], p[1], p[2], p[3]) {
            case ("GET", 1, "user", _, _, _): return reply(request, 200, ["login": login])
            case ("GET", 2, "user", "repos", _, _): return reply(request, 200, Array(repositories.values))
            case ("GET", 2, "user", "orgs", _, _): return reply(request, 200, organizations.keys.sorted().map { ["login": $0] })
            case ("POST", 2, "user", "repos", _, _): return createRepo(owner: login)
            case let ("POST", 3, "orgs", org, "repos", _):
                guard let mayCreate = organizations[org] else { return notFound }
                return mayCreate ? createRepo(owner: org) : reply(request, 403, ["message": "You need admin access to the organization before adding a repository to it."])
            case let ("GET", 4, "user", "starred", owner, repo): return starred.contains("\(owner)/\(repo)") ? reply(request, 204) : notFound
            case let ("PUT", 4, "user", "starred", owner, repo): starred.insert("\(owner)/\(repo)"); return reply(request, 204)
            default: break
            }
            guard parts.count >= 3, parts[0] == "repos" else { return notFound }
            let fullName = "\(parts[1])/\(parts[2])", sub = Array(parts.dropFirst(3)), s = sub + ["", "", ""]
            switch (method, sub.count, s[0], s[1], s[2]) {
            case ("POST", 1, "issues", _, _):
                let n = nextIssue; nextIssue += 1
                issues[fullName, default: [:]][n] = Issue(title: body?["title"] as? String ?? "", body: body?["body"] as? String, author: login.lowercased())
                return reply(request, 201, ["number": n, "html_url": "https://github.com/\(fullName)/issues/\(n)"])
            case let ("GET", 2, "issues", raw, _), let ("PATCH", 2, "issues", raw, _):
                guard let n = Int(raw), var issue = issues[fullName]?[n] else { return notFound }
                if method == "PATCH", let fields = body as? [String: String] {
                    issue.title = fields["title"] ?? issue.title; issue.body = fields["body"] ?? issue.body; issues[fullName]?[n] = issue
                }
                var object: [String: Any] = [
                    "number": n, "title": issue.title, "body": issue.body.map { $0 as Any } ?? NSNull(),
                    "state": issue.state, "user": ["login": issue.author],
                    "html_url": issue.htmlURL ?? "https://github.com/\(fullName)/\(issue.isPullRequest ? "pull" : "issues")/\(n)",
                ]
                if issue.isPullRequest {
                    object["pull_request"] = ["url": "https://api.github.com/repos/\(fullName)/pulls/\(n)"]
                }
                return reply(request, 200, object)
            case let ("POST", 3, "issues", raw, "comments"):
                guard let n = Int(raw) else { return notFound }
                let id = nextComment; nextComment += 1
                return reply(request, 201, ["id": id, "html_url": "https://github.com/\(fullName)/issues/\(n)#issuecomment-\(id)"])
            case (_, _, "issues", _, _): return notFound
            case ("POST", 1, "forks", _, _):
                guard let source = repositories[fullName] else { return notFound }
                let targetOwner = (body?["organization"] as? String) ?? login
                let targetName = (body?["name"] as? String) ?? (source["name"] as? String ?? parts[2])
                let defaultBranch = source["default_branch"] as? String ?? "main"
                let isPrivate = source["private"] as? Bool ?? false
                let forked = addRepo(targetName, owner: targetOwner, defaultBranch: defaultBranch, isPrivate: isPrivate)
                return reply(request, 202, forked)
            case ("GET", 2, "actions", "workflows", _):
                guard let list = workflows[fullName] else { return notFound }
                return reply(request, 200, ["total_count": list.count, "workflows": list.map { $0.json(fullName) }])
            case let ("POST", 4, "actions", "workflows", wf) where sub[3] == "dispatches":
                guard let list = workflows[fullName],
                      list.contains(where: { String($0.id) == wf || ($0.path as NSString).lastPathComponent == wf })
                else { return notFound }
                return reply(request, 204)
            case ("GET", 2, "actions", "runs", _):
                guard let list = workflowRuns[fullName] else { return notFound }
                let branchFilter = query.first { $0.name == "branch" }?.value
                let limit = Int(query.first { $0.name == "per_page" }?.value ?? "30") ?? 30
                let filtered = list.filter { branchFilter == nil || $0.branch == branchFilter }.prefix(limit)
                return reply(request, 200, ["total_count": filtered.count, "workflow_runs": filtered.map { $0.json(fullName) }])
            case let ("GET", 4, "actions", "workflows", wf) where sub[3] == "runs":
                guard let list = workflowRuns[fullName] else { return notFound }
                let branchFilter = query.first { $0.name == "branch" }?.value
                let limit = Int(query.first { $0.name == "per_page" }?.value ?? "30") ?? 30
                let filtered = list.filter {
                    (branchFilter == nil || $0.branch == branchFilter)
                        && ($0.workflowFile == wf || $0.workflowID.map(String.init) == wf)
                }.prefix(limit)
                return reply(request, 200, ["total_count": filtered.count, "workflow_runs": filtered.map { $0.json(fullName) }])
            default: break
            }
            guard let repo = repositories[fullName] else { return notFound }
            let page = Int(query.first { $0.name == "page" }?.value ?? "1") ?? 1, perPage = Int(query.first { $0.name == "per_page" }?.value ?? "30") ?? 30
            let site = ["html_url": "https://\(parts[1].lowercased()).github.io/\(parts[2])/", "build_type": body?["build_type"] as? String ?? "workflow"]
            switch (method, sub.count, s[0], s[1], s[2]) {
            case ("GET", 0, _, _, _): return reply(request, 200, repo)
            case ("GET", 1, "pages", _, _): return pages[fullName].map { reply(request, 200, $0) } ?? notFound
            case ("POST", 1, "pages", _, _):
                guard !refusePages else { return reply(request, 422, ["message": "Your current plan does not support GitHub Pages for this repository."]) }
                pages[fullName] = site; return reply(request, 201, site)
            case ("PUT", 1, "pages", _, _): pages[fullName] = site; return reply(request, 204)
            case ("GET", _, "git", "ref", "tags") where sub.count >= 4:
                let tag = sub.dropFirst(3).joined(separator: "/")
                guard let target = tags[tag] else { return notFound }
                return reply(request, 200, ["ref": "refs/tags/\(tag)", "node_id": "n", "object": ["type": target.type, "sha": target.sha, "url": "u"]])
            case let ("GET", 3, "git", "tags", sha):
                guard let commit = tagObjects[sha] else { return notFound }
                return reply(request, 200, ["sha": sha, "tag": "t", "object": ["type": "commit", "sha": commit, "url": "u"]])
            case ("GET", 2, "releases", "latest", _):
                guard let latestTag, let rel = releases.first(where: { $0.tag == latestTag }) else { return notFound }
                return reply(request, 200, rel.json(fullName))
            case ("GET", _, "releases", "tags", _) where sub.count >= 3:
                let tag = sub.dropFirst(2).joined(separator: "/")
                guard let rel = releases.first(where: { $0.tag == tag && !$0.draft }) else { return notFound }
                return reply(request, 200, rel.json(fullName))
            case ("GET", 1, "releases", _, _): return reply(request, 200, releases.dropFirst((page - 1) * perPage).prefix(perPage).map { $0.json(fullName) })
            case ("POST", 1, "releases", _, _):
                guard let tag = body?["tag_name"] as? String else { return reply(request, 422, ["message": "Validation Failed"]) }
                guard !releases.contains(where: { $0.tag == tag && !$0.draft }) else {
                    return reply(request, 422, ["message": "Validation Failed", "errors": [["resource": "Release", "code": "already_exists", "field": "tag_name"]]])
                }
                nextID += 1
                let rel = Release(id: nextID, tag: tag, target: body?["target_commitish"] as? String ?? "main", name: body?["name"] as? String, body: body?["body"] as? String, draft: body?["draft"] as? Bool ?? false, prerelease: body?["prerelease"] as? Bool ?? false)
                releases.append(rel); return reply(request, 201, rel.json(fullName))
            case let ("PATCH", 2, "releases", raw, _):
                guard let id = Int(raw), let i = releases.firstIndex(where: { $0.id == id }) else { return notFound }
                releases[i].draft = body?["draft"] as? Bool ?? releases[i].draft; releases[i].prerelease = body?["prerelease"] as? Bool ?? releases[i].prerelease
                releases[i].target = body?["target_commitish"] as? String ?? releases[i].target; releases[i].body = body?["body"] as? String ?? releases[i].body
                releases[i].makeLatest = body?["make_latest"] as? String
                if !releases[i].draft, tags[releases[i].tag] == nil {
                    tags[releases[i].tag] = ("commit", releases[i].target)
                }
                return reply(request, 200, releases[i].json(fullName))
            case let ("GET", 3, "releases", raw, "assets"):
                guard let id = Int(raw), let rel = releases.first(where: { $0.id == id }) else { return notFound }
                return reply(request, 200, page == 1 ? rel.assets.map(\.json) : [])
            case let ("DELETE", 3, "releases", "assets", raw):
                guard let id = Int(raw) else { return notFound }
                releases.indices.forEach { releases[$0].assets.removeAll { $0.id == id } }; return reply(request, 204)
            default: return notFound
            }
        }
    }

    private func receive(_ request: URLRequest, _ file: URL) throws -> (Data, HTTPURLResponse) {
        XCTAssertEqual(request.httpMethod, "POST"); XCTAssertEqual(request.url?.host, "uploads.github.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedToken)"); XCTAssertNotNil(request.value(forHTTPHeaderField: "Content-Type"))
        let bytes = try Data(contentsOf: file), path = request.url!.path
        let name = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "name" }?.value ?? ""
        return lock.withLock {
            requests.append(Request(method: "UPLOAD", path: path + "?name=" + name, url: request.url!))
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 6, let id = Int(parts[4]), let i = releases.firstIndex(where: { $0.id == id }) else { return reply(request, 404, ["message": "Not Found"]) }
            guard !releases[i].assets.contains(where: { $0.name == name }) else {
                return reply(request, 422, ["message": "Validation Failed", "errors": [["resource": "ReleaseAsset", "code": "already_exists", "field": "name"]]])
            }
            nextID += 1
            let asset = Asset(id: nextID, name: name, contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "", bytes: bytes)
            releases[i].assets.append(asset); return reply(request, 201, asset.json)
        }
    }

    private func send(_ request: URLRequest) throws -> (digest: String, size: Int) {
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/octet-stream")
        let id = Int(request.url!.lastPathComponent) ?? 0
        return try lock.withLock {
            downloads.append(id)
            guard let asset = releases.flatMap(\.assets).first(where: { $0.id == id }) else { throw ApelinError(.unavailable, "GitHub answered 404 for a release file.") }
            return (DistributionService.digest(asset.bytes), asset.bytes.count)
        }
    }
}

// MARK: - GitHubService tests

final class GitHubServiceTests: XCTestCase {
    private static let footer = "Sent with Apelin 0.2.7 (18) · iOS 17.3.1 · rootless"

    private func service(_ home: TemporaryHome, github: FakeGitHub, signedIn: Bool = true, os: String = "17.3.1") throws -> GitHubService {
        let store = MemoryGitCredentialStore()
        if signedIn {
            try store.save(GitCredential(username: "someone", token: FakeGitHub.defaultToken), forHost: "github.com")
        }
        var service = GitHubService(layout: home.layout, credentials: store)
        service.exchange = github.exchange; service.report.hostName = "Adas-iPhone"; service.report.osVersion = os
        return service
    }

    private func seedFeedback(_ github: FakeGitHub, number: Int = 12, author: String = "someone") {
        github.issues[FeedbackRules.repository, default: [:]][number] = .init(title: "The build log stops early", body: FeedbackRules.issueBody("It ends before the link step.", footer: Self.footer), author: author)
    }

    private func editReq(title: String? = nil, body: String? = nil, number: Int = 12) -> FeedbackEditRequest {
        FeedbackEditRequest(number: number, title: title, body: body, expectedTitle: "The build log stops early", expectedBody: "It ends before the link step.")
    }

    func testFeedbackSendAndFooter() async throws {
        let home = try TemporaryHome(self); try installApp(home.layout.installRoot); let github = FakeGitHub()
        let response = try await service(home, github: github).sendFeedback(.init(title: "  The build log stops early ", body: "It ends before the link step.\n\n"))
        XCTAssertEqual(response, .init(number: 42, url: "https://github.com/owngoal-dev/Apelin/issues/42")); XCTAssertEqual(github.requests.count, 1)
        let sent = try XCTUnwrap(github.requests.first)
        XCTAssertEqual(sent.method, "POST"); XCTAssertEqual(sent.url.absoluteString, "https://api.github.com/repos/owngoal-dev/Apelin/issues")
        XCTAssertEqual(try XCTUnwrap(sent.body as? [String: String]), ["title": "The build log stops early", "body": "It ends before the link step.\n\n---\n" + Self.footer])

        let roothide = try TemporaryHome(self, roothide: true), svc = try service(roothide, github: github, signedIn: false, os: "26.0")
        XCTAssertEqual(svc.report.footer(), "Sent with Apelin (version unknown) · iOS 26.0 · roothide")
        try installApp(roothide.layout.installRoot, version: "0.2.7 on Adas-iPhone", build: 18)
        XCTAssertEqual(svc.report.footer(), "Sent with Apelin (version unknown) · iOS 26.0 · roothide")
        try installApp(roothide.layout.installRoot, version: "0.2.8", build: "19")
        let footer = svc.report.footer()
        XCTAssertEqual(footer, "Sent with Apelin 0.2.8 (19) · iOS 26.0 · roothide")
        var machine = [CChar](repeating: 0, count: 256), size = machine.count
        if sysctlbyname("hw.machine", &machine, &size, nil, 0) == 0 {
            XCTAssertFalse(footer.contains(String(cString: machine)))
        }
    }

    func testFeedbackReadEditAndConflicts() async throws {
        let home = try TemporaryHome(self); try installApp(home.layout.installRoot, version: "0.3.0", build: "23")
        let github = FakeGitHub(); github.login = "Someone"; seedFeedback(github)
        github.issues[FeedbackRules.repository]?[13] = .init(title: "Crash on launch", body: nil, author: "other", state: "closed")
        github.issues[FeedbackRules.repository]?[5] = .init(title: "Fix the build", body: "Diff", isPullRequest: true)
        github.issues[FeedbackRules.repository]?[6] = .init(title: "Moved", body: "Body", htmlURL: "https://github.com/someone/elsewhere/issues/1")
        let svc = try service(home, github: github, os: "26.0")

        let read = try await svc.readFeedback(.init(number: 12)), theirs = try await svc.readFeedback(.init(number: 13))
        XCTAssertEqual(read, .init(number: 12, url: "https://github.com/owngoal-dev/Apelin/issues/12", title: "The build log stops early", body: "It ends before the link step.", footer: Self.footer, author: "someone", state: "open", isAuthor: true))
        XCTAssertEqual(theirs, .init(number: 13, url: "https://github.com/owngoal-dev/Apelin/issues/13", title: "Crash on launch", body: "", footer: nil, author: "other", state: "closed", isAuthor: false))
        XCTAssertEqual(Set(github.requests.prefix(2).map(\.url.absoluteString)), ["https://api.github.com/repos/owngoal-dev/Apelin/issues/12", "https://api.github.com/user"])

        for (number, words) in [(5, "pull request"), (6, "no longer an issue"), (7, "has no issue #7")] {
            await assertApelinErrorAsync(.notFound, containing: words) { try await svc.readFeedback(.init(number: number)) }
            await assertApelinErrorAsync(.notFound) { try await svc.editFeedback(editReq(body: "New", number: number)) }
        }
        XCTAssertTrue(github.edits.isEmpty); XCTAssertTrue(github.requests.filter { $0.path != "/user" }.allSatisfy { $0.path.hasPrefix("/repos/owngoal-dev/Apelin/issues/") })

        // Partial edits send only changed fields and keep the original footer.
        let broadened = try await svc.editFeedback(editReq(body: "It ends before the link step, on roothide and rootless.\n"))
        XCTAssertEqual(broadened, .init(number: 12, url: "https://github.com/owngoal-dev/Apelin/issues/12", title: "The build log stops early", body: "It ends before the link step, on roothide and rootless."))
        XCTAssertEqual(github.edits, [["body": "It ends before the link step, on roothide and rootless.\n\n---\n" + Self.footer]])
        let retitled = try await svc.editFeedback(.init(number: 12, title: "  The build log stops before linking ", body: broadened.body, expectedTitle: "The build log stops early", expectedBody: broadened.body))
        XCTAssertEqual(retitled.title, "The build log stops before linking"); XCTAssertEqual(github.edits.last, ["title": "The build log stops before linking"])
        XCTAssertEqual(github.issues[FeedbackRules.repository]?[12]?.body, "It ends before the link step, on roothide and rootless.\n\n---\n" + Self.footer)

        // Concurrent body or title change on GitHub triggers conflict without overwriting.
        let remoteBody = "It ends before the link step.\r\nAlso on iOS 26.\r\n\r\n---\r\n" + Self.footer
        github.issues[FeedbackRules.repository]?[12] = .init(title: "The build log stops early", body: remoteBody)
        await assertApelinErrorAsync(.conflict, containing: "read it again") { try await svc.editFeedback(editReq(body: "Broadened.")) }
        XCTAssertEqual(github.issues[FeedbackRules.repository]?[12]?.body, remoteBody)
        let fresh = try await svc.readFeedback(.init(number: 12))
        XCTAssertEqual(fresh.body, "It ends before the link step.\r\nAlso on iOS 26.")
        _ = try await svc.editFeedback(.init(number: 12, title: nil, body: fresh.body + "\r\nAnd on 17.", expectedTitle: fresh.title, expectedBody: fresh.body))
        XCTAssertEqual(github.edits.last, ["body": fresh.body + "\r\nAnd on 17.\r\n\r\n---\r\n" + Self.footer])
        github.issues[FeedbackRules.repository]?[12]?.title = "Renamed on GitHub"
        await assertApelinErrorAsync(.conflict) { try await svc.editFeedback(.init(number: 12, title: "Mine", body: nil, expectedTitle: fresh.title, expectedBody: fresh.body + "\r\nAnd on 17.")) }

        seedFeedback(github, number: 14, author: "other")
        await assertApelinErrorAsync(.denied, containing: "other") { try await svc.editFeedback(editReq(body: "Broadened.", number: 14)) }
        XCTAssertEqual(github.edits.count, 3)
    }

    func testStarsRepositoryAndIssueCreation() async throws {
        let home = try TemporaryHome(self); try installApp(home.layout.installRoot, version: "0.3.0", build: "23")
        let github = FakeGitHub(); github.organizations = ["OwnGoal": true]; let svc = try service(home, github: github)

        let unstarred = try await svc.starState(.init()), starred = try await svc.star(.init()), checked = try await svc.starState(.init())
        XCTAssertEqual([unstarred, starred, checked], [.init(repository: FeedbackRules.repository, starred: false), .init(repository: FeedbackRules.repository, starred: true), .init(repository: FeedbackRules.repository, starred: true)])
        XCTAssertEqual(github.requests.map { "\($0.method) \($0.url.absoluteString)" }, [
            "GET https://api.github.com/user/starred/owngoal-dev/Apelin", "PUT https://api.github.com/user/starred/owngoal-dev/Apelin", "GET https://api.github.com/user/starred/owngoal-dev/Apelin",
        ])
        XCTAssertEqual(github.requests[1].rawBody, Data())

        let created = try await svc.createRepository(.init(name: "clock-tweak", visibility: .private, description: "A clock in the status bar"))
        XCTAssertEqual(created, .init(fullName: "someone/clock-tweak", cloneURL: "https://github.com/someone/clock-tweak.git", url: "https://github.com/someone/clock-tweak"))
        let createBody = try XCTUnwrap(github.requests.last?.body)
        XCTAssertEqual(github.requests.last?.path, "/user/repos"); XCTAssertEqual(Set(createBody.keys), ["name", "private", "auto_init", "description"])
        XCTAssertEqual(createBody["private"] as? Bool, true); XCTAssertEqual(createBody["auto_init"] as? Bool, false); XCTAssertEqual(createBody["description"] as? String, "A clock in the status bar")

        let orgRepo = try await svc.createRepository(.init(name: "tools", visibility: .public, owner: "OwnGoal")), ownRepo = try await svc.createRepository(.init(name: "tools", visibility: .public, owner: "Someone"))
        XCTAssertEqual([orgRepo.fullName, ownRepo.fullName], ["OwnGoal/tools", "someone/tools"])
        let repoPosts = github.requests.filter { $0.method == "POST" && $0.path.hasSuffix("/repos") }
        XCTAssertEqual(repoPosts.map(\.path), ["/user/repos", "/orgs/OwnGoal/repos", "/user/repos"]); XCTAssertEqual(repoPosts.dropFirst().compactMap { $0.body?["private"] as? Bool }, [false, false])

        github.nextIssue = 7
        let issue = try await svc.createIssue(.init(repository: "Lakr233/Irisin", title: "  The installer stops at 90% ", body: "Installing a package from the inbox stops at 90%.\n"))
        XCTAssertEqual(issue, .init(number: 7, url: "https://github.com/Lakr233/Irisin/issues/7", repository: "Lakr233/Irisin"))
        let sent = try XCTUnwrap(github.requests.last)
        XCTAssertEqual(sent.url.absoluteString, "https://api.github.com/repos/Lakr233/Irisin/issues")
        XCTAssertEqual(try XCTUnwrap(sent.body as? [String: String]), ["title": "The installer stops at 90%", "body": "Installing a package from the inbox stops at 90%.\n\n---\nSent with Apelin 0.3.0 (23) · iOS 17.3.1 · rootless"])
    }

    func testSignedOutAndValidationRefusalsReachNobody() async throws {
        let home = try TemporaryHome(self); let github = FakeGitHub(); seedFeedback(github)
        let signedOut = try service(home, github: github, signedIn: false)
        let signedOutOps: [() async throws -> Any] = [
            { try await signedOut.sendFeedback(.init(title: "Title", body: "Body")) }, { try await signedOut.readFeedback(.init(number: 12)) }, { try await signedOut.editFeedback(self.editReq(body: "Broadened.")) },
            { try await signedOut.starState(.init()) }, { try await signedOut.star(.init()) }, { try await signedOut.createRepository(.init(name: "tools", visibility: .private)) }, { try await signedOut.createIssue(.init(repository: "Lakr233/Irisin", title: "Title", body: "Body")) },
        ]
        for op in signedOutOps {
            await assertApelinErrorAsync(.denied, reason: .authenticationRequired, containing: "Settings ▸ Git") { try await op() }
        }

        let badTexts: [(String, String)] = [
            ("", "Body"), ("Two\nlines", "Body"), (String(repeating: "a", count: 121), "Body"), ("Title", " \n"), ("Title", String(repeating: "a", count: 16 * 1024 + 1)),
            ("Title", "Saved in /var/mobile/Documents/wiki.qaq.apelin/Projects/Secret"), ("Title", "Saved in \(home.home.path)/Projects"), ("Title", "Built under \(home.layout.installRoot)/usr/lib"),
            ("Title", "From 192.168.1.20"), ("Title", "It is Adas-iPhone that fails"), ("Title", "UDID 00008030-00112233445566AA"), ("Title", "token ghp_" + String(repeating: "A1b2", count: 9)), ("Title", "the saved one, \(FakeGitHub.defaultToken)"),
        ]
        for (title, body) in badTexts {
            let e1 = await assertApelinErrorAsync(.badRequest) { try await signedOut.sendFeedback(.init(title: title, body: body)) }
            let e2 = await assertApelinErrorAsync(.badRequest) { try await signedOut.createIssue(.init(repository: "Lakr233/Irisin", title: title, body: body)) }
            [e1?.message, e2?.message].compactMap(\.self).forEach { XCTAssertFalse($0.contains("Adas-iPhone") || $0.contains("192.168"), $0) }
        }
        for badRepo in ["Irisin", "Lakr233/Irisin/issues", "-bad/Irisin", "Lakr233/.."] {
            await assertApelinErrorAsync(.badRequest) { try await signedOut.createIssue(.init(repository: badRepo, title: "Title", body: "Body")) }
        }
        let badEdits = [
            editReq(title: ""), editReq(title: "Two\nlines"), editReq(body: " \n"), editReq(body: "From 192.168.1.20"), editReq(body: "Saved in \(home.home.path)/Projects"), editReq(body: "It is Adas-iPhone that fails"),
            editReq(body: "token ghp_" + String(repeating: "A1b2", count: 9)), editReq(body: FeedbackRules.issueBody("Body", footer: Self.footer)), editReq(), editReq(title: "  The build log stops early ", body: "It ends before the link step."), editReq(body: "New", number: 0),
        ]
        for req in badEdits {
            let err = await assertApelinErrorAsync(.badRequest) { try await signedOut.editFeedback(req) }
            XCTAssertFalse((err?.message ?? "").contains("Adas-iPhone") || (err?.message ?? "").contains("192.168"))
        }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.readFeedback(.init(number: 0)) }
        for req in [
            GitRepositoryCreateRequest(name: "not a name", visibility: .private), .init(name: "", visibility: .private), .init(name: "tools.git", visibility: .private),
            .init(name: "tools", visibility: .private, owner: "-OwnGoal"), .init(name: "tools", visibility: .private, description: "Two\nlines"), .init(name: "tools", visibility: .private, description: String(repeating: "a", count: 351)),
        ] {
            await assertApelinErrorAsync(.badRequest) { try await signedOut.createRepository(req) }
        }
        XCTAssertTrue(github.requests.isEmpty)
    }

    func testGitHubRefusalsAndTokenNeverLeaks() async throws {
        let home = try TemporaryHome(self); let github = FakeGitHub(); let svc = try service(home, github: github)
        let issueReq = GitIssueCreateRequest(repository: "Lakr233/Irisin", title: "Title", body: "Body")
        func check(_ code: ApelinError.Code, reason: ApelinError.Reason? = nil, words: [String] = [], _ op: () async throws -> Any) async {
            let err = await assertApelinErrorAsync(code, reason: reason) { try await op() }
            XCTAssertEqual(err?.reason, reason)
            words.forEach { XCTAssertTrue(err?.message.contains($0) == true, "\($0) not in \(err?.message ?? "")") }
            XCTAssertFalse((err?.description ?? "").contains(FakeGitHub.defaultToken))
        }

        github.forcedStatus = 401
        for op in [
            { try await svc.sendFeedback(.init(title: "Title", body: "Body")) }, { try await svc.starState(.init()) },
            { try await svc.star(.init()) }, { try await svc.createIssue(issueReq) },
        ] as [() async throws -> Any] {
            await check(.denied, reason: .authenticationRequired) { try await op() }
        }

        github.forcedStatus = 403; github.forcedMessage = "Resource not accessible by integration"
        await check(.denied, words: ["Resource not accessible"]) { try await svc.star(.init()) }

        let issueCases: [(Int, String, [[String: String]], ApelinError.Code, [String])] = [
            (404, "Not Found", [], .notFound, ["no repository Lakr233/Irisin", "cannot see it"]),
            (410, "Issues are disabled for this repo", [], .denied, ["Issues are turned off on Lakr233/Irisin", "Issues are disabled for this repo"]),
            (403, "Repository was archived so is read-only.", [], .denied, ["does not let the signed-in account", "archived"]),
            (422, "Validation Failed", [["message": "title is too long"]], .conflict, ["refused the issue on Lakr233/Irisin", "Validation Failed", "title is too long"]),
        ]
        for (status, message, errors, code, words) in issueCases {
            github.forcedStatus = status; github.forcedMessage = message; github.forcedErrors = errors
            await check(code, words: words) { try await svc.createIssue(issueReq) }
        }
        XCTAssertEqual(Set(github.requests.filter { $0.path.hasPrefix("/repos/Lakr233") }.map(\.path)), ["/repos/Lakr233/Irisin/issues"])
        github.forcedStatus = 410; github.forcedMessage = "Issues are disabled for this repo"; github.forcedErrors = []
        await check(.denied, words: ["Issues are disabled"]) { try await svc.sendFeedback(.init(title: "Title", body: "Body")) }

        github.forcedStatus = nil; github.addRepo("clock-tweak"); github.organizations = ["ReadOnly": false]
        let repoCases: [(GitRepositoryCreateRequest, ApelinError.Code, String)] = [
            (.init(name: "clock-tweak", visibility: .public), .conflict, "name already exists on this account"),
            (.init(name: "tools", visibility: .private, owner: "Nowhere"), .notFound, "no organization Nowhere"),
            (.init(name: "tools", visibility: .private, owner: "ReadOnly"), .denied, "admin access to the organization"),
        ]
        for (req, code, words) in repoCases {
            await check(code, words: [words]) { try await svc.createRepository(req) }
        }
    }

    func testForkCommentAndActionsWorkflows() async throws {
        let home = try TemporaryHome(self); try installApp(home.layout.installRoot, version: "0.3.0", build: "23")
        let github = FakeGitHub()
        github.addRepo("Irisin", owner: "Lakr233", defaultBranch: "main", isPrivate: false)
        github.workflows["owngoal-dev/Apelin"] = [
            .init(id: 101, name: "CI", path: ".github/workflows/ci.yml"),
            .init(id: 102, name: "Release", path: ".github/workflows/release.yml", state: "disabled_manually"),
        ]
        github.workflowRuns["owngoal-dev/Apelin"] = [
            .init(id: 5001, name: "CI", displayTitle: "Add actions tools", status: "completed", conclusion: "success", event: "push", branch: "main", sha: "1111111", workflowID: 101, workflowFile: "ci.yml"),
            .init(id: 5002, name: "Release", displayTitle: "Manual release", status: "in_progress", conclusion: nil, event: "workflow_dispatch", branch: "release", sha: "2222222", workflowID: 102, workflowFile: "release.yml"),
        ]
        let svc = try service(home, github: github)

        // Fork to personal account and to organization with custom name & default_branch_only
        let personalFork = try await svc.forkRepository(.init(repository: "Lakr233/Irisin"))
        XCTAssertEqual(personalFork, .init(fullName: "someone/Irisin", url: "https://github.com/someone/Irisin", cloneURL: "https://github.com/someone/Irisin.git", defaultBranch: "main", isPrivate: false))
        XCTAssertEqual(github.requests.last?.path, "/repos/Lakr233/Irisin/forks")
        XCTAssertEqual(github.requests.last?.body?.isEmpty, true)

        let orgFork = try await svc.forkRepository(.init(repository: "Lakr233/Irisin", organization: "OwnGoal", name: "Irisin-Custom", defaultBranchOnly: true))
        XCTAssertEqual(orgFork.fullName, "OwnGoal/Irisin-Custom")
        let forkBody = try XCTUnwrap(github.requests.last?.body)
        XCTAssertEqual(forkBody["organization"] as? String, "OwnGoal")
        XCTAssertEqual(forkBody["name"] as? String, "Irisin-Custom")
        XCTAssertEqual(forkBody["default_branch_only"] as? Bool, true)

        // Issue comment appends Apelin footer
        let comment = try await svc.commentIssue(.init(repository: "owngoal-dev/Apelin", issueNumber: 93, body: "Implemented in this branch.\n"))
        XCTAssertEqual(comment, .init(id: 900, url: "https://github.com/owngoal-dev/Apelin/issues/93#issuecomment-900", repository: "owngoal-dev/Apelin", issueNumber: 93))
        XCTAssertEqual(github.requests.last?.path, "/repos/owngoal-dev/Apelin/issues/93/comments")
        XCTAssertEqual(github.requests.last?.body as? [String: String], ["body": "Implemented in this branch.\n\n---\nSent with Apelin 0.3.0 (23) · iOS 17.3.1 · rootless"])

        // List workflows
        let listed = try await svc.listWorkflows(.init(repository: "owngoal-dev/Apelin"))
        XCTAssertEqual(listed.workflows.count, 2)
        XCTAssertEqual(listed.workflows[0].path, ".github/workflows/ci.yml")
        XCTAssertEqual(github.requests.last?.url.absoluteString, "https://api.github.com/repos/owngoal-dev/Apelin/actions/workflows?per_page=100")

        // Dispatch workflow (without inputs omits inputs key; with inputs sends inputs; handles 204 No Content)
        let dispatched1 = try await svc.runWorkflow(.init(repository: "owngoal-dev/Apelin", workflow: "ci.yml", ref: "main"))
        XCTAssertEqual(dispatched1, .init(repository: "owngoal-dev/Apelin", workflow: "ci.yml", ref: "main", dispatched: true, actionsURL: "https://github.com/owngoal-dev/Apelin/actions"))
        XCTAssertEqual(github.requests.last?.path, "/repos/owngoal-dev/Apelin/actions/workflows/ci.yml/dispatches")
        let dispatchBody = try XCTUnwrap(github.requests.last?.body)
        XCTAssertEqual(Set(dispatchBody.keys), ["ref"])

        _ = try await svc.runWorkflow(.init(repository: "owngoal-dev/Apelin", workflow: "102", ref: "release", inputs: ["flavor": "roothide"]))
        XCTAssertEqual(github.requests.last?.path, "/repos/owngoal-dev/Apelin/actions/workflows/102/dispatches")
        XCTAssertEqual(github.requests.last?.body?["inputs"] as? [String: String], ["flavor": "roothide"])

        // List workflow runs (all, filtered by workflow & branch, clamped limits)
        let allRuns = try await svc.listWorkflowRuns(.init(repository: "owngoal-dev/Apelin", limit: 99))
        XCTAssertEqual(allRuns.runs.map(\.id), [5001, 5002])
        XCTAssertTrue(github.requests.last?.url.absoluteString.contains("per_page=30") == true)

        let filteredRuns = try await svc.listWorkflowRuns(.init(repository: "owngoal-dev/Apelin", workflow: "ci.yml", branch: "main", limit: 0))
        XCTAssertEqual(filteredRuns.runs.map(\.id), [5001])
        XCTAssertEqual(github.requests.last?.path, "/repos/owngoal-dev/Apelin/actions/workflows/ci.yml/runs")
        XCTAssertTrue(github.requests.last?.url.absoluteString.contains("per_page=1") == true)
        XCTAssertTrue(github.requests.last?.url.absoluteString.contains("branch=main") == true)

        // Signed-out and validation refusals reach nobody
        let signedOutGitHub = FakeGitHub()
        let signedOut = try service(home, github: signedOutGitHub, signedIn: false)
        for op in [
            { try await signedOut.forkRepository(.init(repository: "Lakr233/Irisin")) },
            { try await signedOut.commentIssue(.init(repository: "Lakr233/Irisin", issueNumber: 1, body: "Hello")) },
            { try await signedOut.listWorkflows(.init(repository: "Lakr233/Irisin")) },
            { try await signedOut.runWorkflow(.init(repository: "Lakr233/Irisin", workflow: "ci.yml", ref: "main")) },
            { try await signedOut.listWorkflowRuns(.init(repository: "Lakr233/Irisin")) },
        ] as [() async throws -> Any] {
            await assertApelinErrorAsync(.denied, reason: .authenticationRequired, containing: "Settings ▸ Git") { try await op() }
        }
        // Invalid inputs rejected before reading credentials
        await assertApelinErrorAsync(.badRequest) { try await signedOut.forkRepository(.init(repository: "bad")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.forkRepository(.init(repository: "Lakr233/Irisin", organization: "-bad")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.forkRepository(.init(repository: "Lakr233/Irisin", name: "bad.git")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.commentIssue(.init(repository: "Lakr233/Irisin", issueNumber: 0, body: "Hi")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.commentIssue(.init(repository: "Lakr233/Irisin", issueNumber: 1, body: " \n ")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.commentIssue(.init(repository: "Lakr233/Irisin", issueNumber: 1, body: "On Adas-iPhone at 192.168.1.20")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.commentIssue(.init(repository: "Lakr233/Irisin", issueNumber: 1, body: "token ghp_" + String(repeating: "A1b2", count: 9))) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.runWorkflow(.init(repository: "Lakr233/Irisin", workflow: "../secret.yml", ref: "main")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.runWorkflow(.init(repository: "Lakr233/Irisin", workflow: "a/b.yml", ref: "main")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.runWorkflow(.init(repository: "Lakr233/Irisin", workflow: "ci.yml", ref: "bad ref")) }
        await assertApelinErrorAsync(.badRequest) { try await signedOut.listWorkflowRuns(.init(repository: "Lakr233/Irisin", workflow: "../ci.yml")) }
        XCTAssertTrue(signedOutGitHub.requests.isEmpty)

        // Worker serves all 5 new operations
        let worker = EnvironmentWorker(layout: home.layout, backend: FakeBackend(), installer: FakeInstaller()) { _, _, _ in }
        worker.github = svc
        func send<R: OperationRequest>(_ req: R) async throws -> R.Response {
            let (reply, _) = try await worker.handle(ChannelRequest(request: WireRequest(req), descriptors: [], taskID: nil))
            return try JSONCoding.decode(R.Response.self, from: reply.result.get())
        }
        let wFork = try await send(GitRepositoryForkRequest(repository: "Lakr233/Irisin"))
        let wComment = try await send(GitIssueCommentRequest(repository: "owngoal-dev/Apelin", issueNumber: 93, body: "Done"))
        let wWorkflows = try await send(GitWorkflowListRequest(repository: "owngoal-dev/Apelin"))
        let wDispatch = try await send(GitWorkflowRunRequest(repository: "owngoal-dev/Apelin", workflow: "ci.yml", ref: "main"))
        let wRuns = try await send(GitWorkflowRunListRequest(repository: "owngoal-dev/Apelin"))
        XCTAssertEqual(wFork.fullName, "someone/Irisin")
        XCTAssertEqual(wComment.issueNumber, 93)
        XCTAssertEqual(wWorkflows.workflows.count, 2)
        XCTAssertTrue(wDispatch.dispatched)
        XCTAssertEqual(wRuns.runs.count, 2)
    }

    func testWorkerServesAllOperationsAndWireRules() async throws {
        let home = try TemporaryHome(self); let github = FakeGitHub(); seedFeedback(github)
        let worker = EnvironmentWorker(layout: home.layout, backend: FakeBackend(), installer: FakeInstaller()) { _, _, _ in }
        worker.github = try service(home, github: github)
        func send<R: OperationRequest>(_ req: R) async throws -> R.Response {
            let (reply, _) = try await worker.handle(ChannelRequest(request: WireRequest(req), descriptors: [], taskID: nil))
            return try JSONCoding.decode(R.Response.self, from: reply.result.get())
        }
        let sent = try await send(FeedbackSendRequest(title: "Title", body: "Body")), read = try await send(FeedbackReadRequest(number: 12))
        let edited = try await send(editReq(body: "Broadened.")), before = try await send(FeedbackStarStateRequest()), after = try await send(FeedbackStarRequest())
        let repo = try await send(GitRepositoryCreateRequest(name: "tools", visibility: .private)), issue = try await send(GitIssueCreateRequest(repository: "Lakr233/Irisin", title: "Title", body: "Body"))
        XCTAssertEqual(sent.number, 42); XCTAssertEqual(read.footer, Self.footer); XCTAssertEqual(edited.body, "Broadened."); XCTAssertEqual(github.edits.count, 1)
        XCTAssertFalse(before.starred); XCTAssertTrue(after.starred); XCTAssertEqual(repo.cloneURL, "https://github.com/someone/tools.git"); XCTAssertEqual(issue.number, 43)

        XCTAssertThrowsError(try JSONCoding.decode(GitRepositoryCreateRequest.self, from: Data(#"{"name": "tools"}"#.utf8)))
        XCTAssertThrowsError(try JSONCoding.decode(GitRepositoryCreateRequest.self, from: Data(#"{"name": "tools", "visibility": "internal"}"#.utf8)))
        XCTAssertEqual(try JSONCoding.decode(GitRepositoryCreateRequest.self, from: Data(#"{"name": "tools", "visibility": "public"}"#.utf8)).visibility, .public)
        XCTAssertTrue(GitHubName.isFullName("Lakr233/Irisin") && GitHubName.isFullName("owngoal-dev/iOS-SDKs"))
        ["", "Irisin", "/Irisin", "Lakr233/", "a/b/c", "Lakr233/Irisin.git", "under_score/repo", "Lakr233/Iri sin"].forEach { XCTAssertFalse(GitHubName.isFullName($0), $0) }
    }
}
