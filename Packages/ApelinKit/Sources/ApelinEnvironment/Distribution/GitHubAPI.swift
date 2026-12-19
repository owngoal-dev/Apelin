import ApelinCore
import ApelinProtocol
import Foundation

/// GitHub REST API (2022-11-28) client using the user's github.com credential.
/// The token goes only in `Authorization` to api.github.com and uploads.github.com;
/// no error message quotes it.
struct GitHubAPI: Sendable {
    static let host = "github.com"
    static let base = URL(string: "https://api.github.com")!
    static let uploadHost = "uploads.github.com"
    /// Lists are read 100 at a time, at most 10 pages (a release holds at most 1,000 files).
    static let maximumPages = 10

    typealias Exchange = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    typealias Upload = @Sendable (URLRequest, URL) async throws -> (Data, HTTPURLResponse)
    typealias Download = @Sendable (URLRequest) async throws -> (digest: String, size: Int)

    let token: String
    let exchange: Exchange
    var upload: Upload = GitHubAPI.liveUpload
    var download: Download = GitHubAPI.liveDownload

    static func signedIn(_ credentials: any GitCredentialStore, exchange: @escaping Exchange, upload: @escaping Upload = GitHubAPI.liveUpload, download: @escaping Download = GitHubAPI.liveDownload) throws -> GitHubAPI {
        guard let credential = try credentials.credential(forHost: host), !credential.token.isEmpty else {
            throw ApelinError(.denied, "Sign in with GitHub in Settings ▸ Git first.", reason: .authenticationRequired)
        }
        return GitHubAPI(token: credential.token, exchange: exchange, upload: upload, download: download)
    }

    static let live: Exchange = { try await httpResponse(URLSession.shared.data(for: $0)) }
    static let liveUpload: Upload = { try await httpResponse(URLSession.shared.upload(for: $0, fromFile: $1)) }

    /// Downloads and hashes a release asset. GitHub answers 200 or 302 to a signed
    /// storage URL; hold the redirect so the Authorization header is never sent there.
    static let liveDownload: Download = { request in
        let held = URLSession(configuration: .ephemeral, delegate: GitHubRedirectHold(), delegateQueue: nil)
        defer { held.finishTasksAndInvalidate() }
        var (file, response) = try await held.download(for: request)
        if let redirect = response as? HTTPURLResponse, (300 ..< 400).contains(redirect.statusCode) {
            try? FileManager.default.removeItem(at: file)
            guard let location = redirect.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: location, relativeTo: request.url)?.absoluteURL,
                  target.scheme?.lowercased() == "https"
            else { throw ApelinError(.unavailable, "GitHub sent a release file to an address Apelin does not follow.") }
            var plain = URLRequest(url: target)
            plain.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            (file, response) = try await URLSession.shared.download(for: plain)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let answer = response as? HTTPURLResponse, (200 ..< 300).contains(answer.statusCode) else {
            throw ApelinError(.unavailable, "GitHub answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for a release file.")
        }
        let (hex, size) = try TransferDigest.file(file)
        return ("sha256:" + hex, Int(size))
    }

    private static func httpResponse(_ result: (Data, URLResponse)) throws -> (Data, HTTPURLResponse) {
        guard let response = result.1 as? HTTPURLResponse else {
            throw ApelinError(.unavailable, "GitHub's answer could not be read.")
        }
        return (result.0, response)
    }

    // MARK: Models (decoded with .convertFromSnakeCase)

    struct Owner: Decodable, Sendable { let login: String }
    struct Pages: Decodable, Sendable { let htmlUrl, buildType: String? }
    struct Issue: Decodable, Sendable { let number: Int; let htmlUrl: String }
    struct IssueComment: Decodable, Sendable { let id: Int; let htmlUrl: String }
    struct Asset: Decodable, Sendable { let id, size: Int; let name, state: String; let digest: String? }
    private struct ObjectRef: Decodable { let object: Target }
    private struct Target: Decodable { let type, sha: String }

    struct WorkflowList: Decodable, Sendable { let workflows: [Workflow] }
    struct Workflow: Decodable, Sendable {
        let id: Int
        let name, path, state: String
        let htmlUrl: String?
    }

    struct WorkflowRunList: Decodable, Sendable { let workflowRuns: [WorkflowRun] }
    struct WorkflowRun: Decodable, Sendable {
        let id: Int
        let name, displayTitle, status, conclusion, event, headBranch, headSha: String?
        let htmlUrl: String
        let createdAt, updatedAt: String?
    }

    struct Repository: Decodable, Sendable {
        let name, fullName, htmlUrl, cloneUrl: String
        let owner: Owner
        let `private`: Bool
        let description, defaultBranch: String?
        let hasPages: Bool?
        let permissions: Permissions?
        struct Permissions: Decodable, Sendable { let push: Bool? }
    }

    struct IssueDetail: Decodable, Sendable {
        let number: Int
        let htmlUrl, title, state: String
        let body: String?
        let user: Owner?
        let pullRequest: PullRequestMark?
        struct PullRequestMark: Decodable, Sendable {}
    }

    struct Release: Decodable, Sendable {
        let id: Int
        let tagName, htmlUrl, uploadUrl: String
        let name, body: String?
        let draft, prerelease: Bool
        let immutable: Bool?
    }

    // MARK: Account, repositories, issues & stars

    func login() async throws -> String {
        try await send("GET", "/user", as: Owner.self).login
    }

    func repositories() async throws -> [Repository] {
        try await send("GET", "/user/repos?affiliation=owner,organization_member&sort=updated&per_page=100", as: [Repository].self)
    }

    func organizations() async throws -> [String] {
        try await send("GET", "/user/orgs?per_page=100", as: [Owner].self).map(\.login)
    }

    func repository(_ fullName: String) async throws -> Repository {
        try await send("GET", "/repos/\(fullName)", as: Repository.self)
    }

    func pushableRepository(_ fullName: String) async throws -> Repository {
        guard let repository = try await sendOptional("/repos/\(fullName)", as: Repository.self) else {
            throw ApelinError(.notFound, "GitHub shows the signed-in account no repository \(fullName): its owner or name is not one GitHub has, or the account cannot see it.")
        }
        guard repository.permissions?.push != false else {
            throw ApelinError(.denied, "The signed-in account cannot push to \(repository.fullName), so it cannot make a release there.")
        }
        return repository
    }

    func createRepository(name: String, description: String?, isPrivate: Bool, organization: String? = nil, features: [String: Bool] = [:]) async throws -> Repository {
        var body: [String: Any] = ["name": name, "private": isPrivate, "auto_init": false]
        for (feature, isOn) in features {
            body[feature] = isOn
        }
        if let description {
            body["description"] = description
        }
        return try await send("POST", organization.map { "/orgs/\($0)/repos" } ?? "/user/repos", body: body, as: Repository.self)
    }

    func forkRepository(_ fullName: String, organization: String? = nil, name: String? = nil, defaultBranchOnly: Bool? = nil) async throws -> Repository {
        let path = "/repos/\(fullName)/forks"
        var body: [String: Any] = [:]
        if let organization {
            body["organization"] = organization
        }
        if let name {
            body["name"] = name
        }
        if let defaultBranchOnly {
            body["default_branch_only"] = defaultBranchOnly
        }
        let (data, response) = try await exchange(request("POST", path, body: body))
        switch response.statusCode {
        case 404:
            let orgNote = organization.map { " or organization \($0)" } ?? ""
            throw ApelinError(.notFound, "GitHub shows the signed-in account no repository \(fullName)\(orgNote), or the account cannot see it.")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account fork \(fullName): \(Self.words(response, data))")
        case 422: throw ApelinError(.conflict, "GitHub refused to fork \(fullName): \(Self.words(response, data))")
        default: try Self.check(response, data)
        }
        return try Self.decode(Repository.self, data, "POST", path)
    }

    func pages(_ fullName: String) async throws -> Pages? {
        try await sendOptional("/repos/\(fullName)/pages", as: Pages.self)
    }

    func enableWorkflowPages(_ fullName: String) async throws -> Pages? {
        let body = ["build_type": "workflow"]
        switch try await pages(fullName) {
        case nil: _ = try await send("POST", "/repos/\(fullName)/pages", body: body, as: Pages.self)
        case let site? where site.buildType != "workflow":
            let (data, response) = try await exchange(request("PUT", "/repos/\(fullName)/pages", body: body))
            try Self.check(response, data)
        default: break
        }
        return try await pages(fullName)
    }

    func createIssue(_ fullName: String, title: String, body: String) async throws -> Issue {
        let path = "/repos/\(fullName)/issues"
        let (data, response) = try await exchange(request("POST", path, body: ["title": title, "body": body]))
        switch response.statusCode {
        case 404: throw ApelinError(.notFound, "GitHub shows the signed-in account no repository \(fullName): its owner or name is not one GitHub has, or the account cannot see it.")
        case 410: throw ApelinError(.denied, "Issues are turned off on \(fullName), so it takes none (GitHub: \(Self.words(response, data))).")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account open an issue on \(fullName): \(Self.words(response, data))")
        case 422: throw ApelinError(.conflict, "GitHub refused the issue on \(fullName): \(Self.words(response, data))")
        default: try Self.check(response, data)
        }
        return try Self.decode(Issue.self, data, "POST", path)
    }

    func commentIssue(_ fullName: String, number: Int, body: String) async throws -> IssueComment {
        let path = "/repos/\(fullName)/issues/\(number)/comments"
        let (data, response) = try await exchange(request("POST", path, body: ["body": body]))
        switch response.statusCode {
        case 404: throw ApelinError(.notFound, "GitHub shows the signed-in account no issue #\(number) on \(fullName), or the account cannot see that repository.")
        case 410: throw ApelinError(.denied, "Issues are turned off on \(fullName), so it takes no comments (GitHub: \(Self.words(response, data))).")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account comment on #\(number) of \(fullName): \(Self.words(response, data))")
        case 422: throw ApelinError(.conflict, "GitHub refused the comment on #\(number) of \(fullName): \(Self.words(response, data))")
        default: try Self.check(response, data)
        }
        return try Self.decode(IssueComment.self, data, "POST", path)
    }

    // MARK: Actions workflows & runs

    func listWorkflows(_ fullName: String) async throws -> [Workflow] {
        let path = "/repos/\(fullName)/actions/workflows?per_page=100"
        let (data, response) = try await exchange(request("GET", path))
        switch response.statusCode {
        case 404: throw ApelinError(.notFound, "GitHub shows the signed-in account no repository \(fullName), or Actions is unavailable there.")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account list workflows on \(fullName): \(Self.words(response, data))")
        default: try Self.check(response, data)
        }
        return try Self.decode(WorkflowList.self, data, "GET", path).workflows
    }

    func dispatchWorkflow(_ fullName: String, workflow: String, ref: String, inputs: [String: String]? = nil) async throws {
        let segment = try Self.encodedPathSegment(workflow)
        let path = "/repos/\(fullName)/actions/workflows/\(segment)/dispatches"
        var body: [String: Any] = ["ref": ref]
        if let inputs, !inputs.isEmpty {
            body["inputs"] = inputs
        }
        let (data, response) = try await exchange(request("POST", path, body: body))
        switch response.statusCode {
        case 404: throw ApelinError(.notFound, "GitHub found no workflow \(workflow) on \(fullName), or the signed-in account lacks permission to dispatch it (GitHub: \(Self.words(response, data))).")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account run workflow \(workflow) on \(fullName): \(Self.words(response, data))")
        case 422: throw ApelinError(.conflict, "GitHub refused to run workflow \(workflow) on \(fullName) at \(ref): \(Self.words(response, data))")
        default: try Self.check(response, data)
        }
    }

    func listWorkflowRuns(_ fullName: String, workflow: String? = nil, branch: String? = nil, limit: Int = 10) async throws -> [WorkflowRun] {
        let basePath = try workflow.map { try "/repos/\(fullName)/actions/workflows/\(Self.encodedPathSegment($0))/runs" }
            ?? "/repos/\(fullName)/actions/runs"
        var components = URLComponents(string: Self.base.absoluteString + basePath)
        var queryItems = [URLQueryItem(name: "per_page", value: String(limit))]
        if let branch {
            queryItems.append(URLQueryItem(name: "branch", value: branch))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { throw ApelinError(.badRequest, "bad GitHub path") }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        authorize(&req)
        let (data, response) = try await exchange(req)
        switch response.statusCode {
        case 404: throw ApelinError(.notFound, "GitHub found no workflow runs for \(fullName)\(workflow.map { " (\($0))" } ?? ""), or the signed-in account cannot see it.")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account read workflow runs on \(fullName): \(Self.words(response, data))")
        default: try Self.check(response, data)
        }
        return try Self.decode(WorkflowRunList.self, data, "GET", basePath).workflowRuns
    }

    static func encodedPathSegment(_ segment: String) throws -> String {
        guard GitHubName.isWorkflow(segment) else {
            throw ApelinError(.badRequest, "\(segment) is not a valid GitHub workflow name or id.")
        }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#%"))
        guard let encoded = segment.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            throw ApelinError(.badRequest, "\(segment) cannot be named in a GitHub path.")
        }
        return encoded
    }

    func issue(_ fullName: String, number: Int) async throws -> IssueDetail {
        try await send("GET", "/repos/\(fullName)/issues/\(number)", as: IssueDetail.self)
    }

    func editIssue(_ fullName: String, number: Int, title: String?, body: String?) async throws -> IssueDetail {
        let fields = ["title": title, "body": body].compactMapValues(\.self)
        return try await send("PATCH", "/repos/\(fullName)/issues/\(number)", body: fields, as: IssueDetail.self)
    }

    func isStarred(_ fullName: String) async throws -> Bool {
        let (data, response) = try await exchange(request("GET", "/user/starred/\(fullName)"))
        guard response.statusCode != 404 else { return false }
        try Self.check(response, data)
        return true
    }

    func star(_ fullName: String) async throws {
        var put = try request("PUT", "/user/starred/\(fullName)")
        // GitHub requires Content-Length: 0 on this PUT, which an empty body sends.
        put.httpBody = Data()
        let (data, response) = try await exchange(put)
        try Self.check(response, data)
    }

    // MARK: Releases & assets

    /// Commit `tag` names on GitHub (following annotated tags); nil when absent.
    func tagCommit(_ fullName: String, tag: String) async throws -> String? {
        // 404: ref absent; 409: empty repository.
        guard var target = try await sendOptional("/repos/\(fullName)/git/ref/tags/\(tag)", nilOn: [404, 409], as: ObjectRef.self)?.object else { return nil }
        var hops = 0
        while target.type == "tag", hops < 4 {
            target = try await send("GET", "/repos/\(fullName)/git/tags/\(target.sha)", as: ObjectRef.self).object
            hops += 1
        }
        guard target.type == "commit" else {
            throw ApelinError(.conflict, "The tag \(tag) on \(fullName) names a \(target.type), not a commit. A tag is never moved: release another version.")
        }
        return target.sha
    }

    /// Published release by tag, else the unique draft naming it (multiple drafts conflict).
    func release(_ fullName: String, tag: String) async throws -> Release? {
        if let published = try await sendOptional("/repos/\(fullName)/releases/tags/\(tag)", as: Release.self) {
            return published
        }
        let drafts = try await paginated("/repos/\(fullName)/releases", as: Release.self).filter { $0.draft && $0.tagName == tag }
        guard drafts.count <= 1 else {
            throw ApelinError(.conflict, "\(fullName) has \(drafts.count) draft releases of \(tag). Delete all but one on GitHub, then release again.")
        }
        return drafts.first
    }

    func assets(_ fullName: String, release id: Int) async throws -> [Asset] {
        try await paginated("/repos/\(fullName)/releases/\(id)/assets", as: Asset.self)
    }

    func createDraftRelease(_ fullName: String, tag: String, commit: String, notes: String?) async throws -> Release {
        var fields: [String: Any] = ["tag_name": tag, "target_commitish": commit, "name": tag, "draft": true, "prerelease": false]
        if let notes {
            fields["body"] = notes
        }
        return try await sendRelease("POST", "/repos/\(fullName)/releases", body: fields, doing: "make the release \(tag)", on: fullName)
    }

    func updateRelease(_ fullName: String, id: Int, _ fields: [String: Any], doing what: String) async throws -> Release {
        try await sendRelease("PATCH", "/repos/\(fullName)/releases/\(id)", body: fields, doing: what, on: fullName)
    }

    func latestRelease(_ fullName: String) async throws -> Release? {
        try await sendOptional("/repos/\(fullName)/releases/latest", as: Release.self)
    }

    func deleteAsset(_ fullName: String, _ asset: Asset) async throws {
        let (data, response) = try await exchange(request("DELETE", "/repos/\(fullName)/releases/assets/\(asset.id)"))
        guard response.statusCode != 404 else { return }
        try Self.releaseCheck(response, data, doing: "remove \(asset.name) from the release", on: fullName)
    }

    func uploadAsset(_ fullName: String, release: Release, name: String, contentType: String, file: URL) async throws -> Asset {
        let template = String(release.uploadUrl.prefix { $0 != "{" })
        guard var components = URLComponents(string: template), components.scheme?.lowercased() == "https",
              components.host?.lowercased() == Self.uploadHost, components.port == nil, components.query == nil
        else { throw ApelinError(.unavailable, "GitHub named an address for the release's files that Apelin does not send the sign-in to.") }
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        guard let url = components.url else { throw ApelinError(.badRequest, "\(name) cannot be named in an upload.") }
        var sending = URLRequest(url: url)
        sending.httpMethod = "POST"
        authorize(&sending)
        sending.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await upload(sending, file)
        if response.statusCode == 422 {
            throw ApelinError(.conflict, "GitHub refused \(name) on the release \(release.tagName) of \(fullName): a file of that name is there already (GitHub: \(Self.words(response, data))).")
        }
        try Self.releaseCheck(response, data, doing: "upload \(name)", on: fullName)
        return try Self.decode(Asset.self, data, "POST", "/repos/\(fullName)/releases/\(release.id)/assets")
    }

    func digest(of asset: Asset, in fullName: String) async throws -> String {
        if let digest = asset.digest?.lowercased(), DistributionPublishRequest.isDigest(digest) {
            return digest
        }
        var asking = try request("GET", "/repos/\(fullName)/releases/assets/\(asset.id)")
        asking.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        return try await download(asking).digest
    }

    // MARK: Requests & error handling

    func request(_ method: String, _ path: String, body: Any? = nil) throws -> URLRequest {
        guard let url = URL(string: Self.base.absoluteString + path) else { throw ApelinError(.badRequest, "bad GitHub path") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        authorize(&request)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        }
        return request
    }

    func authorize(_ request: inout URLRequest) {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    }

    func send<T: Decodable>(_ method: String, _ path: String, body: Any? = nil, as _: T.Type) async throws -> T {
        let (data, response) = try await exchange(request(method, path, body: body))
        try Self.check(response, data)
        return try Self.decode(T.self, data, method, path)
    }

    private func sendOptional<T: Decodable>(_ path: String, nilOn statuses: Set<Int> = [404], as _: T.Type) async throws -> T? {
        let (data, response) = try await exchange(request("GET", path))
        guard !statuses.contains(response.statusCode) else { return nil }
        try Self.check(response, data)
        return try Self.decode(T.self, data, "GET", path)
    }

    private func sendRelease(_ method: String, _ path: String, body: Any?, doing what: String, on fullName: String) async throws -> Release {
        let (data, response) = try await exchange(request(method, path, body: body))
        try Self.releaseCheck(response, data, doing: what, on: fullName)
        return try Self.decode(Release.self, data, method, path)
    }

    private func paginated<T: Decodable>(_ path: String, as _: T.Type) async throws -> [T] {
        var items: [T] = []
        for page in 1 ... Self.maximumPages {
            let batch = try await send("GET", "\(path)?per_page=100&page=\(page)", as: [T].self)
            items += batch
            guard batch.count == 100 else { break }
        }
        return items
    }

    static func decode<T: Decodable>(_: T.Type, _ data: Data, _ method: String, _ path: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(T.self, from: data) }
        catch { throw ApelinError(.unavailable, "GitHub's answer to \(method) \(path.prefix { $0 != "?" }) could not be read.") }
    }

    static func words(_ response: HTTPURLResponse, _ data: Data) -> String {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        var message = object?["message"] as? String ?? "HTTP \(response.statusCode)"
        if let errors = object?["errors"] as? [[String: Any]] {
            let details = errors.compactMap { error -> String? in
                if let text = error["message"] as? String {
                    return text
                }
                let named = [error["field"] as? String, error["code"] as? String].compactMap(\.self)
                return named.isEmpty ? nil : named.joined(separator: " ")
            }
            if !details.isEmpty {
                message += ": " + details.joined(separator: "; ")
            }
        }
        return message
    }

    static func check(_ response: HTTPURLResponse, _ data: Data) throws {
        guard !(200 ..< 300).contains(response.statusCode) else { return }
        let message = words(response, data)
        switch response.statusCode {
        case 401: throw ApelinError(.denied, "GitHub refused the saved sign-in. Sign in with GitHub again in Settings ▸ Git.", reason: .authenticationRequired)
        case 403: throw ApelinError(.denied, "GitHub refused: \(message)")
        case 404: throw ApelinError(.notFound, "GitHub has no such repository, or the sign-in cannot see it.")
        case 409, 422: throw ApelinError(.conflict, "GitHub refused: \(message)")
        default: throw ApelinError(.unavailable, "GitHub answered \(response.statusCode): \(message)")
        }
    }

    static func releaseCheck(_ response: HTTPURLResponse, _ data: Data, doing what: String, on fullName: String) throws {
        guard !(200 ..< 300).contains(response.statusCode) else { return }
        let message = words(response, data)
        switch response.statusCode {
        case 404:
            // GitHub also answers 404 when a commit touches .github/workflows without workflow scope.
            throw ApelinError(.notFound, "GitHub did not let the signed-in account \(what) on \(fullName): it cannot see what that names, or the commit changes a file in .github/workflows, which a sign-in without workflow access may not release (GitHub: \(message)).")
        case 403: throw ApelinError(.denied, "GitHub does not let the signed-in account \(what) on \(fullName): \(message)")
        case 422: throw ApelinError(.conflict, "GitHub refused to \(what) on \(fullName): \(message)")
        default: try check(response, data)
        }
    }
}

/// Holds redirects unfollowed so `liveDownload` follows them without the sign-in header.
private final class GitHubRedirectHold: NSObject, URLSessionTaskDelegate, Sendable {
    @objc dynamic func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? {
        nil
    }
}
