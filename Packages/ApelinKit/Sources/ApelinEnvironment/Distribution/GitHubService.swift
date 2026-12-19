import ApelinCore
import ApelinProtocol
import Foundation

/// GitHub operations served with the user's github.com sign-in: feedback on
/// Apelin's repository (file, read, edit, star), creating an empty repository,
/// and opening an issue on a chosen repository. Public issue text is checked
/// against `IssueReport` before reading the sign-in so refused text reaches nobody.
public struct GitHubService: Sendable {
    let credentials: any GitCredentialStore
    var exchange: GitHubAPI.Exchange = GitHubAPI.live
    var report: IssueReport

    public init(layout: EnvironmentLayout, credentials: any GitCredentialStore) {
        self.credentials = credentials
        report = IssueReport(layout: layout)
    }

    public func sendFeedback(_ request: FeedbackSendRequest) async throws -> FeedbackSendResponse {
        let issue = try await fileIssue(on: FeedbackRules.repository, title: request.title, body: request.body)
        return FeedbackSendResponse(number: issue.number, url: issue.htmlUrl)
    }

    public func readFeedback(_ request: FeedbackReadRequest) async throws -> FeedbackReadResponse {
        try Self.checkNumber(request.number)
        let (_, issue, login, author) = try await loadFeedback(request.number)
        let body = FeedbackRules.split(issueBody: issue.body ?? "")
        return FeedbackReadResponse(
            number: issue.number, url: issue.htmlUrl, title: issue.title, body: body.text,
            footer: body.footer, author: author, state: issue.state,
            isAuthor: author.lowercased() == login.lowercased(),
        )
    }

    public func editFeedback(_ request: FeedbackEditRequest) async throws -> FeedbackEditResponse {
        try Self.checkNumber(request.number)
        let title = request.title.map { $0.trimmingCharacters(in: .whitespaces) }
        let newTitle = title == request.expectedTitle ? nil : title
        let newBody = request.body == request.expectedBody ? nil : request.body
        if let problem = report.editProblem(title: newTitle, body: newBody) {
            throw ApelinError(.badRequest, problem)
        }
        let (api, issue, login, author) = try await loadFeedback(request.number)
        guard author.lowercased() == login.lowercased() else {
            throw ApelinError(.denied, "#\(request.number) on \(FeedbackRules.repository) was opened by \(author), not by the signed-in account \(login): only an issue the account opened is edited.")
        }
        let current = FeedbackRules.split(issueBody: issue.body ?? "")
        guard issue.title == request.expectedTitle, current.text == request.expectedBody else {
            throw ApelinError(.conflict, "#\(request.number) on \(FeedbackRules.repository) changed on GitHub since it was read, so nothing was written: read it again and make the edit against what it says now.")
        }
        let edited = try await api.editIssue(FeedbackRules.repository, number: request.number, title: newTitle, body: newBody.map(current.replacingText))
        return FeedbackEditResponse(number: edited.number, url: edited.htmlUrl, title: edited.title, body: FeedbackRules.split(issueBody: edited.body ?? "").text)
    }

    public func starState(_: FeedbackStarStateRequest) async throws -> FeedbackStarResponse {
        try await FeedbackStarResponse(repository: FeedbackRules.repository, starred: api().isStarred(FeedbackRules.repository))
    }

    public func star(_: FeedbackStarRequest) async throws -> FeedbackStarResponse {
        try await api().star(FeedbackRules.repository)
        return FeedbackStarResponse(repository: FeedbackRules.repository, starred: true)
    }

    public func createRepository(_ request: GitRepositoryCreateRequest) async throws -> GitRepositoryCreateResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let api = try api()
        var organization: String?
        if let owner = request.owner, try await owner.lowercased() != api.login().lowercased() {
            organization = owner
        }
        let created: GitHubAPI.Repository
        do {
            created = try await api.createRepository(name: request.name, description: request.description, isPrivate: request.visibility == .private, organization: organization)
        } catch let error as ApelinError where error.code == .notFound {
            // GitHub returns 404 for an organization the account cannot see.
            guard let organization else { throw error }
            throw ApelinError(.notFound, "GitHub has no organization \(organization) that the signed-in account can create repositories in.")
        }
        return GitRepositoryCreateResponse(fullName: created.fullName, cloneURL: created.cloneUrl, url: created.htmlUrl)
    }

    public func createIssue(_ request: GitIssueCreateRequest) async throws -> GitIssueCreateResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let issue = try await fileIssue(on: request.repository, title: request.title, body: request.body)
        return GitIssueCreateResponse(number: issue.number, url: issue.htmlUrl, repository: request.repository)
    }

    public func forkRepository(_ request: GitRepositoryForkRequest) async throws -> GitRepositoryForkResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let forked = try await api().forkRepository(
            request.repository,
            organization: request.organization,
            name: request.name,
            defaultBranchOnly: request.defaultBranchOnly,
        )
        return GitRepositoryForkResponse(
            fullName: forked.fullName,
            url: forked.htmlUrl,
            cloneURL: forked.cloneUrl,
            defaultBranch: forked.defaultBranch,
            isPrivate: forked.private,
        )
    }

    public func commentIssue(_ request: GitIssueCommentRequest) async throws -> GitIssueCommentResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        if let problem = report.editProblem(title: nil, body: request.body) {
            throw ApelinError(.badRequest, problem)
        }
        let comment = try await api().commentIssue(
            request.repository,
            number: request.issueNumber,
            body: FeedbackRules.issueBody(request.body, footer: report.footer()),
        )
        return GitIssueCommentResponse(
            id: comment.id,
            url: comment.htmlUrl,
            repository: request.repository,
            issueNumber: request.issueNumber,
        )
    }

    public func listWorkflows(_ request: GitWorkflowListRequest) async throws -> GitWorkflowListResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let workflows = try await api().listWorkflows(request.repository)
        return GitWorkflowListResponse(
            repository: request.repository,
            workflows: workflows.map {
                GitWorkflowSummary(
                    id: $0.id,
                    name: $0.name,
                    path: $0.path,
                    state: $0.state,
                    url: $0.htmlUrl ?? "https://github.com/\(request.repository)/actions",
                )
            },
        )
    }

    public func runWorkflow(_ request: GitWorkflowRunRequest) async throws -> GitWorkflowRunResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        try await api().dispatchWorkflow(request.repository, workflow: request.workflow, ref: request.ref, inputs: request.inputs)
        return GitWorkflowRunResponse(
            repository: request.repository,
            workflow: request.workflow,
            ref: request.ref,
            dispatched: true,
            actionsURL: "https://github.com/\(request.repository)/actions",
        )
    }

    public func listWorkflowRuns(_ request: GitWorkflowRunListRequest) async throws -> GitWorkflowRunListResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let limit = min(GitWorkflowRunListRequest.maximumLimit, max(1, request.limit ?? GitWorkflowRunListRequest.defaultLimit))
        let runs = try await api().listWorkflowRuns(request.repository, workflow: request.workflow, branch: request.branch, limit: limit)
        return GitWorkflowRunListResponse(
            repository: request.repository,
            runs: runs.map {
                GitWorkflowRunSummary(
                    id: $0.id,
                    name: $0.name ?? "",
                    displayTitle: $0.displayTitle,
                    status: $0.status ?? "unknown",
                    conclusion: $0.conclusion,
                    event: $0.event ?? "",
                    branch: $0.headBranch,
                    sha: $0.headSha ?? "",
                    url: $0.htmlUrl,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt,
                )
            },
        )
    }

    private func api() throws -> GitHubAPI {
        try GitHubAPI.signedIn(credentials, exchange: exchange)
    }

    private func fileIssue(on repository: String, title rawTitle: String, body: String) async throws -> GitHubAPI.Issue {
        let title = rawTitle.trimmingCharacters(in: .whitespaces)
        if let problem = report.problem(title: title, body: body) {
            throw ApelinError(.badRequest, problem)
        }
        return try await api().createIssue(repository, title: title, body: FeedbackRules.issueBody(body, footer: report.footer()))
    }

    /// Fetches a non-PR, non-transferred feedback issue alongside the signed-in login.
    private func loadFeedback(_ number: Int) async throws -> (api: GitHubAPI, issue: GitHubAPI.IssueDetail, login: String, author: String) {
        let api = try api()
        let repository = FeedbackRules.repository
        let issue: GitHubAPI.IssueDetail
        do {
            issue = try await api.issue(repository, number: number)
        } catch let error as ApelinError where error.code == .notFound {
            throw ApelinError(.notFound, "\(repository) has no issue #\(number), or the sign-in cannot see it.")
        }
        guard issue.pullRequest == nil else {
            throw ApelinError(.notFound, "#\(number) on \(repository) is a pull request, not an issue.")
        }
        guard issue.number == number, issue.htmlUrl.lowercased() == "https://github.com/\(repository)/issues/\(number)".lowercased() else {
            throw ApelinError(.notFound, "#\(number) is no longer an issue on \(repository): GitHub moved it elsewhere.")
        }
        let login = try await api.login()
        return (api, issue, login, issue.user?.login ?? "ghost")
    }

    private static func checkNumber(_ number: Int) throws {
        guard number >= 1 else { throw ApelinError(.badRequest, "an issue's number is 1 or more") }
    }
}

/// Validates public issue/release text against device paths and host name, and
/// builds the non-caller-controlled footer from Apelin's Info.plist, OS and bootstrap.
struct IssueReport: Sendable {
    let layout: EnvironmentLayout
    var hostName: String? = PrivateShapes.currentHostName()
    var osVersion = Self.currentOSVersion()

    static let maximumInfoPlistBytes = 1 << 20

    func problem(title: String, body: String) -> String? {
        FeedbackRules.problem(title: title, body: body, paths: privatePaths, names: names)
    }

    func editProblem(title: String?, body: String?) -> String? {
        FeedbackRules.editProblem(title: title, body: body, paths: privatePaths, names: names)
    }

    func privateData(in text: String) -> String? {
        FeedbackRules.privateData(in: text, paths: privatePaths, names: names)
    }

    func footer() -> String {
        let version = appVersion()
        return FeedbackRules.footer(
            appVersion: version.short, appBuild: version.build, osVersion: osVersion,
            bootstrap: BuildBootstrap.resolve(installRoot: layout.installRoot, home: layout.home),
        )
    }

    private var privatePaths: [String] {
        let paths = [layout.home, layout.installRoot]
        return paths + paths.compactMap(CanonicalPath.resolve)
    }

    private var names: [String] {
        hostName.map { [$0] } ?? []
    }

    func appVersion() -> (short: String?, build: String?) {
        guard let root = CanonicalPath.resolve(layout.installRoot),
              let data = BoundedFile.read(layout.installRoot + "/Applications/Apelin.app/Info.plist", inside: root, limit: Self.maximumInfoPlistBytes),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return (nil, nil) }
        return (Self.versionText(plist["CFBundleShortVersionString"]), Self.versionText(plist["CFBundleVersion"]))
    }

    static func versionText(_ value: Any?) -> String? {
        guard let text = value as? String, (1 ... 32).contains(text.count),
              text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) })
        else { return nil }
        return text
    }

    static func currentOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
