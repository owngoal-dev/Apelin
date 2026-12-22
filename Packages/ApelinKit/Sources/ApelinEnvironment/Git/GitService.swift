import ApelinCore
import ApelinGit
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

/// Git operations on the wire (each scoped to one project), remotes, history
/// squash, and author/credential settings.
public struct GitService: Sendable {
    public let layout: EnvironmentLayout
    let projects: ProjectLocator
    let credentials: any GitCredentialStore
    /// Allows local path remotes in tests against bare repos on disk; never set in the worker.
    var acceptsLocalRemotes = false

    static let initialBranch = "main"
    static let cloneTaskKey = "apelin.cloneTask"
    static let apelinFiles = ["/apelin-project.json", "/apelin-icon.png"] + ProjectExcludes.apelinFiles

    public init(layout: EnvironmentLayout, credentials: any GitCredentialStore = MemoryGitCredentialStore()) {
        self.layout = layout
        self.credentials = credentials
        projects = ProjectLocator(layout: layout)
    }

    // MARK: Working tree, commits & init

    public func status(_ request: GitStatusRequest) throws -> GitStatusResponse {
        let repository = try open(request.projectID).repository
        let head = repository.head()
        let entries = try Self.mapping { try repository.status() }
        return GitStatusResponse(branch: head.branch, head: head.commit, entries: entries.map { GitStatusEntry(path: $0.path, index: $0.index, worktree: $0.worktree) })
    }

    public func diff(_ request: GitDiffRequest) throws -> GitDiffResponse {
        let (project, repository) = try open(request.projectID)
        let path = try request.path.map { try projects.checkRelative($0, in: project) }
        return try GitDiffResponse(diff: Self.mapping { try repository.diff(path: path, staged: request.staged) })
    }

    public func stage(_ request: GitStageRequest) throws -> Acknowledged {
        let (project, repository) = try open(request.projectID)
        let paths = try checkedPaths(request.paths, in: project)
        try Self.mapping { try repository.stage(paths) }
        return Acknowledged()
    }

    public func unstage(_ request: GitUnstageRequest) throws -> Acknowledged {
        let (project, repository) = try open(request.projectID)
        let paths = try checkedPaths(request.paths, in: project)
        try Self.mapping { try repository.unstage(paths) }
        return Acknowledged()
    }

    public func commit(_ request: GitCommitRequest) throws -> GitCommitResponse {
        let repository = try open(request.projectID).repository
        let author = try author(name: request.authorName, email: request.authorEmail, repository: repository)
        return try GitCommitResponse(commitID: Self.mapping {
            if request.all == true {
                try repository.stageAll()
            }
            return try repository.commit(message: request.message, author: author)
        })
    }

    public func initialize(_ request: GitInitRequest) throws -> GitInitResponse {
        let project = try projects.locate(request.projectID)
        var metadata = stat()
        guard lstat(project.root.appendingPathComponent(".git").path, &metadata) != 0 else {
            throw ApelinError(.conflict, "\(project.name) already has a repository")
        }
        let repository = try Self.mapping {
            let repository = try GitRepository.create(at: project.root, initialBranch: Self.initialBranch)
            try repository.addExcludes(ProjectExcludes.apelinFiles)
            return repository
        }
        return GitInitResponse(branch: repository.head().branch ?? Self.initialBranch)
    }

    // MARK: Remotes (issue #32)

    public func remotes(_ request: GitRemoteListRequest) throws -> GitRemoteListResponse {
        let repository = try open(request.projectID).repository
        return try GitRemoteListResponse(remotes: Self.mapping { try repository.remotes() }.map(Self.remoteSummary))
    }

    public func setRemote(_ request: GitRemoteSetRequest) throws -> GitRemoteSetResponse {
        let repository = try open(request.projectID).repository
        if let problem = GitRemoteName.problem(request.name) {
            throw ApelinError(.badRequest, problem)
        }
        guard GitRepository.isValidRemoteName(request.name) else {
            throw ApelinError(.badRequest, "\(request.name.debugDescription) is not a remote name")
        }
        if !(acceptsLocalRemotes && request.url.hasPrefix("/")), let problem = GitRemoteURL.problem(request.url) {
            throw ApelinError(.badRequest, problem)
        }
        try checkRemoteURL(request.url)
        let previous = repository.remoteURL(request.name)
        try Self.mapping {
            if previous == nil {
                try repository.addRemote(request.name, url: request.url)
            } else {
                try repository.setRemoteURL(request.name, url: request.url)
            }
        }
        let entry = try Self.mapping { try repository.remotes() }.first { $0.name == request.name }
            ?? GitRemoteEntry(name: request.name, url: request.url)
        return GitRemoteSetResponse(remote: Self.remoteSummary(entry), previousURL: previous.flatMap { GitRemoteURL.shown($0).url })
    }

    public func removeRemote(_ request: GitRemoteRemoveRequest) throws -> Acknowledged {
        let repository = try open(request.projectID).repository
        if let problem = GitRemoteName.existingProblem(request.name) {
            throw ApelinError(.badRequest, problem)
        }
        guard GitRepository.isValidRemoteName(request.name), repository.remoteURL(request.name) != nil else {
            throw ApelinError(.notFound, "no remote \(request.name.debugDescription)", reason: .noSuchRemote)
        }
        try Self.mapping { try repository.removeRemote(request.name) }
        return Acknowledged()
    }

    private static func remoteSummary(_ entry: GitRemoteEntry) -> GitRemoteSummary {
        let fetch = entry.url.map(GitRemoteURL.shown)
        let push = entry.pushURL.map(GitRemoteURL.shown)
        return GitRemoteSummary(name: entry.name, url: fetch?.url, pushURL: push?.url, hidesCredential: (fetch?.hidden == true || push?.hidden == true) ? true : nil)
    }

    // MARK: History squash

    public func squash(_ request: GitSquashRequest) throws -> GitSquashResponse {
        let repository = try open(request.projectID).repository
        guard request.preview == true else {
            guard let base = request.base, let expectedHead = request.expectedHead, request.count == nil else {
                throw ApelinError(.badRequest, "A squash names its base and the expected head as full commit IDs, which a preview answers.")
            }
            guard let message = request.message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ApelinError(.badRequest, "A squash needs the message of the commit it makes.")
            }
            let author = try author(name: nil, email: nil, repository: repository)
            let result = try Self.mapping { try repository.squash(base: base, expectedHead: expectedHead, message: message, author: author) }
            return Self.squashResponse(result.plan, commit: result.commit)
        }
        let base: GitSquashBase = switch (request.base, request.count) {
        case let (commit?, nil): .commit(commit)
        case let (nil, count?): .count(count)
        default: throw ApelinError(.badRequest, "Name the commits to squash by base or by count, one of the two.")
        }
        // Fail early during preview if no commit author is configured.
        _ = try author(name: nil, email: nil, repository: repository)
        return try Self.squashResponse(Self.mapping { try repository.squashPlan(base) }, commit: nil)
    }

    private static func squashResponse(_ plan: GitSquashPlan, commit: String?) -> GitSquashResponse {
        GitSquashResponse(
            branch: plan.branch, previousHead: plan.head, base: plan.base,
            commits: plan.commits.map { GitCommitSummary(commit: $0.commit, subject: $0.subject) },
            count: plan.count, upstream: plan.upstream, published: plan.published, commit: commit,
        )
    }

    // MARK: Clone & clone-into

    private struct CloneResult: Encodable { let projectName, branch, commit: String }
    private struct CloneIntoResult: Encodable {
        let branch, commit: String
        let projectFile: GitProjectFile
        let projectID: String?
    }

    public func checkClone(_ request: GitCloneRequest) throws -> URL {
        try Self.checkRemote(url: request.url, branch: request.branch)
        return try projects.newProjectRoot(named: request.projectName)
    }

    static func checkRemote(url: String, branch: String) throws {
        guard GitClone.isAcceptedRemote(url) else {
            throw ApelinError(.badRequest, "Enter an HTTPS link to the repository.")
        }
        guard !branch.isEmpty else { throw ApelinError(.badRequest, "no branch") }
    }

    /// Returns the result of an already-completed clone resumed after restart
    /// (matched via `apelin.cloneTask` in `.git/config`), else nil.
    public func finishedClone(_ request: GitCloneRequest, taskID: TaskID) -> JSONValue? {
        guard let root = existingProjectFolder(named: request.projectName),
              let repository = try? GitRepository(at: root),
              repository.localConfigValue(Self.cloneTaskKey) == taskID.rawValue,
              repository.remoteURL() == request.url
        else { return nil }
        let head = repository.head()
        guard head.branch == request.branch, let commit = head.commit else { return nil }
        return try? JSONValue(encoding: CloneResult(projectName: request.projectName, branch: request.branch, commit: commit))
    }

    public func clone(_ request: GitCloneRequest, into root: URL, taskID: TaskID? = nil, reporter: TaskReporter) throws -> JSONValue {
        let marker = try taskID.map { try markClone(root, taskID: $0) }
        defer { marker.map { try? FileManager.default.removeItem(at: $0) } }
        reporter.stage("fetching")
        do {
            let result = try GitClone.shallow(url: request.url, branch: request.branch, into: root, credentials: credentialLookup, progress: Self.fetchProgress(reporter))
            // Record task ID before removing marker so interrupted clones are swept instead of mistaken for finished.
            if let taskID {
                try GitRepository(at: root).setLocalConfigValue(taskID.rawValue, for: Self.cloneTaskKey)
            }
            return try JSONValue(encoding: CloneResult(projectName: request.projectName, branch: request.branch, commit: result.commit))
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw Self.apelinError(error)
        }
    }

    /// Sweeps project folders left by interrupted clones at worker start.
    public func sweepInterruptedClones() {
        let markers = (try? FileManager.default.contentsOfDirectory(at: layout.cloneMarkers, includingPropertiesForKeys: nil)) ?? []
        for marker in markers {
            defer { try? FileManager.default.removeItem(at: marker) }
            guard let data = FileManager.default.contents(atPath: marker.path),
                  let name = String(data: data, encoding: .utf8),
                  let root = existingProjectFolder(named: name)
            else { continue }
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            guard entries.isEmpty || entries.contains(".git") else { continue }
            try? FileManager.default.removeItem(at: root)
        }
    }

    public func checkCloneInto(_ request: GitCloneIntoRequest) throws -> URL {
        let project = try projects.locate(request.projectID)
        guard project.kind == "workspace" else {
            throw ApelinError(.badRequest, "only a workspace takes a repository, and \(project.name) is \(project.kind.map { "a \($0) project" } ?? "not one")")
        }
        var metadata = stat()
        if lstat(project.root.appendingPathComponent(".git").path, &metadata) == 0 {
            guard let repository = try? GitRepository(at: project.root), repository.isUntouched else {
                throw ApelinError(.conflict, "\(project.name) already has a repository")
            }
        }
        try checkRemoteURL(request.url)
        if let branch = request.branch {
            try Self.checkBranchName(branch)
        }
        return project.root
    }

    public func cloneInto(_ request: GitCloneIntoRequest, into root: URL, reporter: TaskReporter) throws -> JSONValue {
        reporter.stage("fetching")
        let manifest = RepositoryManifest.forImport(into: root, projects: projects)
        let result = try Self.mapping {
            try GitClone.into(
                root, url: request.url, branch: request.branch, excluding: Self.apelinFiles,
                replacing: manifest.map { [$0.replacement] } ?? [], credentials: credentialLookup,
                progress: Self.fetchProgress(reporter),
            )
        }
        let projectID = manifest?.projectID ?? (try? ProjectFiles.read(RepositoryManifest.fileName, in: root)).flatMap(ProjectManifestIdentity.projectID(in:))
        return try JSONValue(encoding: CloneIntoResult(branch: result.branch, commit: result.commit, projectFile: manifest?.file ?? .project, projectID: projectID))
    }

    // MARK: Fetch, pull & push

    public struct RemoteTarget: Sendable {
        let project: ProjectLocator.Project
        let repository: GitRepository
        let remote: String
        let branch: String?
        let url: String
        var lease: GitLease?
    }

    private struct FetchUpdate: Encodable { let ref: String; let from: String?; let to: String }
    private struct FetchResult: Encodable { let remote: String; let updated: [FetchUpdate]; let comparison: GitBranchComparison? }
    private struct PullResult: Encodable { let branch: String; let from: String?; let to: String; let upToDate: Bool }
    private struct PushResult: Encodable { let remote, branch, commit: String; let from: String?; let forced: Bool? }
    private struct LeaseEvent: Encodable { let branch: String?; let expectedCommit: String; let localCommit, found: String?; let held: Bool }

    public func prepareFetch(_ request: GitFetchRequest) throws -> RemoteTarget {
        let (project, repository) = try open(request.projectID)
        if let branch = request.branch {
            try Self.checkBranchName(branch)
            guard repository.commit(ofBranch: branch) != nil else {
                throw ApelinError(.notFound, "There is no branch \(branch) with a commit to compare.")
            }
        }
        return try remoteTarget(project: project, repository: repository, remote: request.remote ?? "origin", branch: request.branch)
    }

    public func preparePull(_ request: GitPullRequest) throws -> RemoteTarget {
        let (project, repository) = try open(request.projectID)
        guard let branch = repository.head().branch else {
            throw ApelinError(.badRequest, "The repository is not on a branch. Switch to a branch and try again.")
        }
        let remote = request.remote ?? repository.localConfigValue("branch.\(branch).remote") ?? "origin"
        return try remoteTarget(project: project, repository: repository, remote: remote, branch: branch)
    }

    public func preparePush(_ request: GitPushRequest) throws -> RemoteTarget {
        let (project, repository) = try open(request.projectID)
        guard let branch = request.branch ?? repository.head().branch else {
            throw ApelinError(.badRequest, "The repository is not on a branch. Switch to a branch and try again.")
        }
        try Self.checkBranchName(branch)
        if let lease = request.forceWithLease {
            if let problem = lease.problem {
                throw ApelinError(.badRequest, problem)
            }
            if let approved = lease.localCommit, let commit = repository.commit(ofBranch: branch), approved != commit {
                throw ApelinError(.conflict, "\(branch) is at \(commit) now, not \(approved), the commit this push was to send: nothing was pushed.", reason: .localChanged)
            }
        }
        let remote = request.remote ?? "origin"
        let added = try request.url.map { try addRemote(remote, url: $0, to: repository) } ?? false
        do {
            // Also validate `pushurl` / `pushInsteadOf`, which libgit2 actually pushes to.
            if let pushURL = repository.remotePushURL(remote) {
                try checkRemoteURL(pushURL)
            }
            var target = try remoteTarget(project: project, repository: repository, remote: remote, branch: branch)
            target.lease = request.forceWithLease.map { GitLease(expectedCommit: $0.expectedCommit, localCommit: $0.localCommit) }
            return target
        } catch {
            if added {
                try? repository.removeRemote(remote)
            }
            throw error
        }
    }

    private func addRemote(_ remote: String, url: String, to repository: GitRepository) throws -> Bool {
        try checkRemoteURL(url)
        if let existing = repository.remoteURL(remote) {
            guard existing == url else {
                // Never quote an existing URL that may carry an embedded credential.
                let shown = GitClone.isAcceptedRemote(existing) ? " \(existing)" : " another URL"
                throw ApelinError(.conflict, "\(remote) already points to\(shown). Push to it without a URL, or name another remote.", reason: .remoteURLDiffers)
            }
            return false
        }
        try Self.mapping { try repository.addRemote(remote, url: url) }
        return true
    }

    public func fetch(_ target: RemoteTarget, reporter: TaskReporter) throws -> JSONValue {
        reporter.stage("fetching")
        let result = try Self.mapping {
            try target.repository.fetch(remote: target.remote, comparing: target.branch, credentials: credentialLookup, progress: Self.fetchProgress(reporter))
        }
        let comparison = result.comparison.map { compared in
            // Only show a validated push URL (guaranteed credential-free) on approval cards.
            let pushURL = target.repository.remotePushURL(target.remote).flatMap { (try? checkRemoteURL($0)) == nil ? nil : $0 }
            return GitBranchComparison(
                branch: compared.branch, local: compared.local, localSubject: compared.localSubject,
                remote: compared.remote, pushURL: pushURL,
                remoteOnly: compared.remoteOnly.map { GitCommitSummary(commit: $0.commit, subject: $0.subject) },
                remoteOnlyCount: compared.remoteOnlyCount,
            )
        }
        return try JSONValue(encoding: FetchResult(
            remote: result.remote,
            updated: result.updated.map { FetchUpdate(ref: $0.ref, from: $0.from, to: $0.to) },
            comparison: comparison,
        ))
    }

    public func pull(_ target: RemoteTarget, reporter: TaskReporter) throws -> JSONValue {
        reporter.stage("fetching")
        let result = try Self.mapping {
            try target.repository.pull(remote: target.remote, credentials: credentialLookup, progress: Self.fetchProgress(reporter))
        }
        return try JSONValue(encoding: PullResult(branch: result.branch, from: result.from, to: result.to, upToDate: result.upToDate))
    }

    public func push(_ target: RemoteTarget, reporter: TaskReporter) throws -> JSONValue {
        try reporter.checkCancelled()
        reporter.stage("pushing")
        let progress = Self.throttledProgress("pushing", reporter)
        let result = try Self.mapping {
            try target.repository.push(
                remote: target.remote, branch: target.branch, lease: target.lease, credentials: credentialLookup,
                remoteCommit: { found in
                    guard let lease = target.lease,
                          let event = try? JSONValue(encoding: LeaseEvent(branch: target.branch, expectedCommit: lease.expectedCommit, localCommit: lease.localCommit, found: found, held: found == lease.expectedCommit))
                    else { return }
                    reporter.emit("lease", event)
                },
                progress: { progress($0.current, $0.total, $0.bytes) },
            )
        }
        return try JSONValue(encoding: PushResult(remote: result.remote, branch: result.branch, commit: result.commit, from: result.from, forced: result.forced ? true : nil))
    }

    // MARK: Settings & credentials

    private struct SettingsFile: Codable { var authorName, authorEmail: String? }

    public func settings() throws -> GitSettingsResponse {
        let file = (try? JSONFile.read(SettingsFile.self, at: layout.gitSettings)) ?? nil
        return try GitSettingsResponse(authorName: file?.authorName, authorEmail: file?.authorEmail, credentials: credentials.summaries().sorted { $0.host < $1.host })
    }

    public func setAuthor(_ request: GitAuthorSetRequest) throws -> Acknowledged {
        let file = try SettingsFile(authorName: Self.authorField(request.authorName, "authorName"), authorEmail: Self.authorField(request.authorEmail, "authorEmail"))
        try layout.make(layout.settings)
        do { try JSONFile.write(file, to: layout.gitSettings) }
        catch { throw ApelinError(.unavailable, "cannot write Settings/git.json: \(error)") }
        return Acknowledged()
    }

    public func setCredential(_ request: GitCredentialSetRequest) throws -> Acknowledged {
        let host = try Self.credentialHost(request.host)
        let username = request.username
        guard !username.trimmingCharacters(in: .whitespaces).isEmpty,
              !username.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !username.contains(":")
        else { throw ApelinError(.badRequest, "Enter a username. It cannot contain a colon or control characters.") }
        guard !request.token.isEmpty else { throw ApelinError(.badRequest, "Enter a token.") }
        guard request.token.utf8.count <= 4096 else {
            throw ApelinError(.badRequest, "The token is too long. Check the token and try again.")
        }
        guard !request.token.contains(where: \.isNewline), !request.token.utf8.contains(0) else {
            throw ApelinError(.badRequest, "The token contains a line break or an invalid character. Paste the token again.")
        }
        try credentials.save(GitCredential(username: username, token: request.token), forHost: host)
        return Acknowledged()
    }

    public func removeCredential(_ request: GitCredentialRemoveRequest) throws -> Acknowledged {
        try credentials.remove(host: Self.credentialHost(request.host))
        return Acknowledged()
    }

    static func credentialHost(_ raw: String) throws -> String {
        let host = raw.lowercased()
        let refusal = ApelinError(.badRequest, "\(raw.debugDescription) is not a valid host. Enter a name such as github.com, adding :port if the URL has one.")
        guard !host.isEmpty, !host.contains("/"), !host.contains("@"), !host.utf8.contains(0),
              !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        else { throw refusal }
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let name = parts.first, !name.isEmpty else { throw refusal }
        guard parts.count == 2 else { return host }
        guard let digits = parts.last, !digits.isEmpty, digits.allSatisfy({ ("0" ... "9").contains($0) }),
              let port = Int(digits), (1 ... 65535).contains(port)
        else { throw ApelinError(.badRequest, "The port in \(raw.debugDescription) is not valid. Check the port number and try again.") }
        return "\(name):\(port)"
    }

    private static func authorField(_ value: String?, _ name: String) throws -> String? {
        let limit = 256
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        guard value.count <= limit, !value.contains("<"), !value.contains(">"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw ApelinError(.badRequest, "\(name) is longer than \(limit) characters or has <, > or a control character") }
        return value
    }

    // MARK: Shared helpers

    var credentialLookup: GitCredentialLookup {
        let store = credentials
        return { url in
            guard let host = GitCredentialHost.key(of: url) else { return nil }
            return try? store.credential(forHost: host)
        }
    }

    static func fetchProgress(_ reporter: TaskReporter) -> (GitCloneProgress) -> Bool {
        let report = throttledProgress("fetching", reporter)
        return { report($0.indexedObjects, $0.totalObjects, $0.receivedBytes) }
    }

    private static func throttledProgress(_ stage: String, _ reporter: TaskReporter) -> (Int, Int, Int) -> Bool {
        let throttle = ProgressThrottle()
        return { current, total, bytes in
            if throttle.shouldEmit(force: total > 0 && current == total) {
                reporter.progress(stage, completed: Int64(current), total: Int64(total), detail: "\(bytes) bytes")
            }
            return !reporter.isCancelled
        }
    }

    static func checkBranchName(_ branch: String) throws {
        guard GitRepository.isValidBranchName(branch) else {
            throw ApelinError(.badRequest, "\(branch.debugDescription) is not a branch name")
        }
    }

    func checkRemoteURL(_ url: String) throws {
        guard !(acceptsLocalRemotes && url.hasPrefix("/")) else { return }
        guard GitClone.isAcceptedRemote(url) else {
            throw ApelinError(.badRequest, "Apelin supports only HTTPS remotes. Use an HTTPS remote URL.")
        }
    }

    func remoteTarget(projectID: String, remote: String, branch: String?) throws -> RemoteTarget {
        let (project, repository) = try open(projectID)
        if let branch {
            try Self.checkBranchName(branch)
        }
        return try remoteTarget(project: project, repository: repository, remote: remote, branch: branch)
    }

    func remoteTarget(project: ProjectLocator.Project, repository: GitRepository, remote: String, branch: String?) throws -> RemoteTarget {
        if let problem = GitRemoteName.existingProblem(remote) {
            throw ApelinError(.badRequest, problem)
        }
        guard let url = repository.remoteURL(remote) else {
            throw ApelinError(.notFound, "no remote \(remote.debugDescription)", reason: .noSuchRemote)
        }
        try checkRemoteURL(url)
        return RemoteTarget(project: project, repository: repository, remote: remote, branch: branch, url: GitRemoteURL.shown(url).url ?? url)
    }

    private func existingProjectFolder(named name: String) -> URL? {
        guard ProjectName.validate(name) == nil, let projects = projects.canonicalProjects() else { return nil }
        let root = URL(fileURLWithPath: projects, isDirectory: true).appendingPathComponent(name, isDirectory: true)
        var metadata = stat()
        guard lstat(root.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else { return nil }
        return root
    }

    private func markClone(_ root: URL, taskID: TaskID) throws -> URL {
        try layout.make(layout.cloneMarkers)
        guard CanonicalPath.isPlainRelative(taskID.rawValue), !taskID.rawValue.contains("/") else {
            throw ApelinError(.badRequest, "not a task ID")
        }
        let marker = layout.cloneMarkers.appendingPathComponent(taskID.rawValue)
        do { try Data(root.lastPathComponent.utf8).write(to: marker, options: .atomic) }
        catch { throw ApelinError(.unavailable, "cannot mark the clone: \(error)") }
        return marker
    }

    func open(_ projectID: String) throws -> (project: ProjectLocator.Project, repository: GitRepository) {
        let project = try projects.locate(projectID)
        let repository: GitRepository
        do {
            repository = try GitRepository(at: project.root)
        } catch let error as GitError where error.kind == .notFound {
            throw ApelinError(.notFound, "project \(project.name) is not a git repository", reason: .notARepository)
        } catch {
            throw Self.apelinError(error)
        }
        // Backfill Apelin excludes on older repositories once an Attachments/ folder appears.
        var metadata = stat()
        if lstat(project.root.appendingPathComponent("Attachments").path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR {
            try? repository.addExcludes(ProjectExcludes.apelinFiles)
        }
        return (project, repository)
    }

    private func checkedPaths(_ paths: [String], in project: ProjectLocator.Project) throws -> [String] {
        guard !paths.isEmpty else { throw ApelinError(.badRequest, "no paths") }
        return try paths.map { try projects.checkRelative($0, in: project) }
    }

    func author(name: String?, email: String?, repository: GitRepository) throws -> GitSignature {
        let settings = (try? JSONFile.read(SettingsFile.self, at: layout.gitSettings)) ?? nil
        let configured = repository.configuredSignature()
        let name = [name, settings?.authorName, configured?.name].compactMap(\.self).first { !$0.isEmpty }
        let email = [email, settings?.authorEmail, configured?.email].compactMap(\.self).first { !$0.isEmpty }
        guard let name, let email else {
            throw ApelinError(.badRequest, "Set an author name and email in Settings ▸ Git, then try again.")
        }
        return GitSignature(name: name, email: email)
    }

    static func mapping<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw apelinError(error) }
    }

    static func apelinError(_ error: Error) -> ApelinError {
        if let error = error as? ApelinError {
            return error
        }
        guard let error = error as? GitError else { return ApelinError(.internal, String(describing: error)) }
        let (code, reason): (ApelinError.Code, ApelinError.Reason?) = switch error.kind {
        case .cancelled: (.cancelled, nil)
        case .notFound: (.notFound, nil)
        case .invalid: (.badRequest, nil)
        case .conflict: (.conflict, nil)
        case .notFastForward: (.conflict, .notFastForward)
        case .rejected: (.conflict, .rejected)
        case .remoteChanged: (.conflict, .remoteChanged)
        case .localChanged: (.conflict, .localChanged)
        case .headChanged: (.conflict, .headChanged)
        case .uncommitted: (.conflict, .uncommittedChanges)
        case .authenticationFailed: (.denied, .authenticationRequired)
        case .failed: (.internal, nil)
        }
        return ApelinError(code, error.message, reason: reason)
    }
}

extension ApelinError.Reason {
    static let rejected = Self(rawValue: "rejected")
    static let notFastForward = Self(rawValue: "notFastForward")
}
