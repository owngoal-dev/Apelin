import ApelinCore
import ApelinGit
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

/// The user's GitHub package repository (cloned as a workspace project, indexed by
/// GitHub Actions and served by GitHub Pages, linked in `Settings/distribution.json`),
/// plus project GitHub Releases (`DistributionService+Release.swift`).
public struct DistributionService: Sendable {
    let layout: EnvironmentLayout
    let git: GitService
    let credentials: any GitCredentialStore
    var exchange: GitHubAPI.Exchange = GitHubAPI.live
    var upload: GitHubAPI.Upload = GitHubAPI.liveUpload
    var download: GitHubAPI.Download = GitHubAPI.liveDownload
    var remoteURL: @Sendable (String) -> String = { "https://github.com/\($0).git" }

    /// GitHub refuses a file over 100 MB in a push.
    static let maximumPackageBytes = 100 << 20

    public init(layout: EnvironmentLayout, git: GitService, credentials: any GitCredentialStore) {
        self.layout = layout
        self.git = git
        self.credentials = credentials
    }

    var linkFile: URL {
        layout.settings.appendingPathComponent("distribution.json")
    }

    // MARK: The link

    public func list(_ request: DistributionRepositoryListRequest) async throws -> DistributionRepositoryListResponse {
        let account = try? credentials.credential(forHost: GitHubAPI.host)
        var response = DistributionRepositoryListResponse(account: account?.username, linked: linked())
        guard request.repositories, let account else { return response }
        let api = try api()
        // Exclude read-only repositories that could never be published to.
        let repositories = try await api.repositories().filter { $0.permissions?.push != false }
        response.repositories = repositories.map {
            DistributionRepositoryCandidate(fullName: $0.fullName, isPrivate: $0.private, description: $0.description, hasPages: $0.hasPages ?? false)
        }
        let listed = await (try? api.organizations()) ?? []
        var seen = Set([account.username.lowercased()])
        response.organizations = (listed + repositories.map(\.owner.login))
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return response
    }

    func linked() -> DistributionRepository? {
        guard let record = (try? JSONFile.read(DistributionRepository.self, at: linkFile)) ?? nil,
              let project = try? git.projects.locate(record.projectID)
        else { return nil }
        var linked = record
        linked.projectName = project.name
        return linked
    }

    public func unlink() throws -> Acknowledged {
        do { try FileManager.default.removeItem(at: linkFile) } catch CocoaError.fileNoSuchFile {}
        return Acknowledged()
    }

    // MARK: Creating & linking

    public func prepareCreate(_ request: DistributionRepositoryCreateRequest) throws -> String {
        let name = request.name.trimmingCharacters(in: .whitespaces)
        guard GitHubName.isRepository(name) else {
            throw ApelinError(.badRequest, "Use letters, digits, hyphens, underscores and periods for the repository's name, at most 100.")
        }
        if let owner = request.owner, !GitHubName.isLogin(owner) {
            throw ApelinError(.badRequest, "Name the organization by its GitHub login.")
        }
        _ = try git.projects.newProjectRoot(named: name)
        _ = try api()
        return name
    }

    public func create(_ request: DistributionRepositoryCreateRequest, name: String, reporter: TaskReporter) async throws -> JSONValue {
        let api = try api()
        reporter.stage("creating")
        let login = try await api.login()
        let organization = request.owner.flatMap { $0.lowercased() == login.lowercased() ? nil : $0 }
        let created = try await api.createRepository(
            name: name, description: request.description ?? "Packages for jailbroken iOS, published with Apelin.",
            isPrivate: false, organization: organization, features: ["has_issues": true, "has_wiki": false, "has_projects": false],
        )
        do {
            try reporter.checkCancelled()
            let project = try ProjectStore(dataFolder: layout.data).createEmpty(name: name)
            let root = URL(fileURLWithPath: project.path, isDirectory: true)
            _ = try initEmptyRepository(at: root, origin: remoteURL(created.fullName))
            return try await applyTemplateAndFinish(
                api, remote: created, project: (project.projectID, project.name, root),
                login: login, overwrite: false, commitMessage: "Set up the package repository", reporter: reporter,
            )
        } catch {
            var failure = GitService.apelinError(error)
            if failure.code != .cancelled {
                failure.message += " GitHub has the repository \(created.fullName) now: Link Distribution Repository finishes setting it up."
            }
            throw failure
        }
    }

    public func prepareLink(_ request: DistributionRepositoryLinkRequest) throws {
        let parts = request.fullName.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ GitHubName.isRepository(String($0)) }) else {
            throw ApelinError(.badRequest, "Name the repository as owner/name.")
        }
        _ = try api()
    }

    public func link(_ request: DistributionRepositoryLinkRequest, reporter: TaskReporter) async throws -> JSONValue {
        let api = try api()
        reporter.stage("fetching")
        let remote = try await api.repository(request.fullName)
        guard remote.permissions?.push != false else {
            throw ApelinError(.denied, "The signed-in account cannot push to \(remote.fullName).")
        }
        let login = try await api.login()
        let url = remoteURL(remote.fullName)
        let project: (projectID: String, name: String, root: URL)
        if let existing = existingProject(origin: url) {
            project = existing
            // Fast-forward first so push succeeds; a diverged clone reports on push.
            if let target = try? git.preparePull(GitPullRequest(projectID: existing.projectID)) {
                _ = try? git.pull(target, reporter: reporter)
            }
        } else {
            let created = try ProjectStore(dataFolder: layout.data).createEmpty(name: git.projects.freeProjectName(remote.name))
            let root = URL(fileURLWithPath: created.path, isDirectory: true)
            project = (created.projectID, created.name, root)
            do {
                _ = try GitClone.into(root, url: url, excluding: GitService.apelinFiles, credentials: git.credentialLookup, progress: GitService.fetchProgress(reporter))
            } catch let error as GitError where error.kind == .notFound {
                // An empty repository has no branch to check out: initialize it locally with origin.
                _ = try initEmptyRepository(at: root, origin: url)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw GitService.apelinError(error)
            }
        }
        let message = request.overwrite
            ? "Update the package repository from Apelin's template"
            : "Add the package index and its GitHub Pages workflow"
        return try await applyTemplateAndFinish(api, remote: remote, project: project, login: login, overwrite: request.overwrite, commitMessage: message, reporter: reporter)
    }

    /// Applies the template, commits and pushes changes, enables workflow-backed
    /// GitHub Pages (treating a Pages refusal as a warning), and writes the link.
    private func applyTemplateAndFinish(_ api: GitHubAPI, remote: GitHubAPI.Repository, project: (projectID: String, name: String, root: URL), login: String, overwrite: Bool, commitMessage: String, reporter: TaskReporter) async throws -> JSONValue {
        try reporter.checkCancelled()
        reporter.stage("preparing")
        let repository = try GitRepository(at: project.root)
        let source = Self.sourceURL(owner: remote.owner.login, name: remote.name)
        let branch = repository.head().branch ?? remote.defaultBranch ?? GitService.initialBranch
        let added = try Self.addTemplate(to: project.root, repository: remote.fullName, sourceURL: source, branch: branch, overwrite: overwrite)
        if !added.isEmpty {
            try repository.stage(added)
            try repository.commit(message: commitMessage, author: author(repository, login: login))
        }
        try reporter.checkCancelled()
        reporter.stage("pushing")
        if repository.head().commit != nil {
            _ = try GitService.mapping { try repository.push(remote: "origin", branch: branch, credentials: git.credentialLookup) }
        }
        try reporter.checkCancelled()
        reporter.stage("publishing")
        var warnings: [String] = []
        var sourceURL = source
        do {
            if let site = try await api.enableWorkflowPages(remote.fullName), let address = site.htmlUrl {
                sourceURL = address.hasSuffix("/") ? address : address + "/"
            }
        } catch {
            let message = (error as? ApelinError)?.message ?? String(describing: error)
            let warning = "GitHub Pages could not be turned on (\(message)). Turn it on in the repository's settings, with GitHub Actions as its source."
            warnings.append(warning)
            reporter.warning(warning)
        }
        let linked = DistributionRepository(fullName: remote.fullName, url: remote.htmlUrl, sourceURL: sourceURL, projectID: project.projectID, projectName: project.name)
        try layout.make(layout.settings)
        try JSONFile.write(linked, to: linkFile)
        return try .object(["repository": JSONValue(encoding: linked), "warnings": .array(warnings.map(JSONValue.string))])
    }

    // MARK: Helpers

    func api() throws -> GitHubAPI {
        try GitHubAPI.signedIn(credentials, exchange: exchange, upload: upload, download: download)
    }

    private func initEmptyRepository(at root: URL, origin url: String) throws -> GitRepository {
        let repository = try GitRepository(at: root)
        try repository.addExcludes(GitService.apelinFiles)
        try repository.addRemote("origin", url: url)
        return repository
    }

    func author(_ repository: GitRepository, login: String) -> GitSignature {
        (try? git.author(name: nil, email: nil, repository: repository))
            ?? GitSignature(name: login, email: "\(login)@users.noreply.github.com")
    }

    private func existingProject(origin url: String) -> (projectID: String, name: String, root: URL)? {
        let wanted = Self.comparable(url)
        for project in git.projects.all() {
            guard let projectID = project.projectID,
                  let origin = (try? GitRepository(at: project.root))?.remoteURL(),
                  Self.comparable(origin) == wanted
            else { continue }
            return (projectID, project.name, project.root)
        }
        return nil
    }

    static func comparable(_ url: String) -> String {
        var text = url.lowercased()
        while text.hasSuffix("/") {
            text.removeLast()
        }
        if text.hasSuffix(".git") {
            text.removeLast(4)
        }
        return text
    }

    /// Creates `url` if absent and refuses non-directories (never following links).
    static func ensureDirectory(_ url: URL, label: String, conflict: String) throws {
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 {
            guard mkdir(url.path, 0o755) == 0 else {
                throw ApelinError(.internal, "could not make \(label): \(String(cString: strerror(errno)))")
            }
        } else if metadata.st_mode & S_IFMT != S_IFDIR {
            throw ApelinError(.conflict, conflict)
        }
    }

    /// Writes missing template files without following links; with `overwrite`,
    /// atomically replaces changed maintained files via sibling rename.
    static func addTemplate(to root: URL, repository: String, sourceURL: String, branch: String, overwrite: Bool = false) throws -> [String] {
        var written: [String] = []
        for file in DistributionTemplate.files(repository: repository, sourceURL: sourceURL, branch: branch) {
            let parts = file.path.split(separator: "/").map(String.init)
            var folder = root
            for part in parts.dropLast() {
                folder.appendPathComponent(part, isDirectory: true)
                try ensureDirectory(folder, label: "\(part)/", conflict: "\(part) is in the way of the template's \(file.path).")
            }
            let path = root.appendingPathComponent(file.path).path
            let mode: mode_t = file.executable ? 0o755 : 0o644
            var metadata = stat()
            if lstat(path, &metadata) == 0 {
                guard overwrite, DistributionTemplate.maintained.contains(file.path) else { continue }
                guard metadata.st_mode & S_IFMT == S_IFREG else {
                    throw ApelinError(.conflict, "\(file.path) is not a regular file, so it was not replaced.")
                }
                if FileManager.default.contents(atPath: path) == file.contents {
                    continue
                }
                let temporary = folder.appendingPathComponent(".\(parts.last ?? "file").apelin-\(UUID().uuidString)").path
                try writeNewFile(file.contents, to: temporary, mode: mode, name: file.path)
                guard rename(temporary, path) == 0 else {
                    let reason = String(cString: strerror(errno))
                    Darwin.unlink(temporary)
                    throw ApelinError(.internal, "could not replace \(file.path): \(reason)")
                }
            } else {
                try writeNewFile(file.contents, to: path, mode: mode, name: file.path)
            }
            written.append(file.path)
        }
        return written
    }

    private static func writeNewFile(_ contents: Data, to path: String, mode: mode_t, name: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else {
            throw ApelinError(.internal, "could not write \(name): \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: contents)
    }

    static func sourceURL(owner: String, name: String) -> String {
        let host = owner.lowercased() + ".github.io"
        return name.lowercased() == host ? "https://\(host)/" : "https://\(host)/\(name)/"
    }

    /// `<Package>_<Version>_<Architecture>.deb`, encoding the epoch colon as `%3a`.
    static func packageFileName(package: String, version: String, architecture: String) throws -> String {
        let name = "\(package)_\(version.replacingOccurrences(of: ":", with: "%3a"))_\(architecture).deb"
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-~_%")
        guard !package.isEmpty, !version.isEmpty, !architecture.isEmpty,
              !name.hasPrefix("."), name.count <= 255, name.dropLast(4).allSatisfy(allowed.contains)
        else { throw ApelinError(.badRequest, "\(package) \(version) cannot be named as a package file.") }
        return name
    }
}
