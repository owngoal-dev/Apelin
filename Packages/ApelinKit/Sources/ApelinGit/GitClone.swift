internal import GitKit
import Darwin
import Foundation

public struct GitCloneProgress: Sendable, Equatable {
    public var receivedObjects: Int
    public var indexedObjects: Int
    public var totalObjects: Int
    public var receivedBytes: Int
}

public struct GitCloneResult: Sendable, Equatable {
    public var commit: String
}

public struct GitCloneIntoResult: Sendable, Equatable {
    public var branch: String
    public var commit: String
    public var replaced: [String] = []
}

/// Shallow single-branch clone (`shallow`) or full clone into an existing folder (`into`).
/// Callers pass `https://` URLs (tests also use local paths).
public enum GitClone {
    public struct Replacement {
        public var path: String
        public var settle: (Data) throws -> Data

        public init(path: String, settle: @escaping (Data) throws -> Data) {
            self.path = path
            self.settle = settle
        }
    }

    public static func shallow(url: String, branch: String, into directory: URL, credentials: GitCredentialLookup? = nil, progress: @escaping (GitCloneProgress) -> Bool = { _ in true }) throws -> GitCloneResult {
        GitLibrary.ensure()
        guard !branch.isEmpty, !branch.utf8.contains(0), !branch.hasPrefix("-"), !branch.contains(".."), !url.utf8.contains(0) else {
            throw GitError(.invalid, "bad repository URL or branch")
        }
        let callbacks = RemoteCallbacks(credentials: credentials)
        callbacks.fetchProgress = progress

        var options = git_clone_options()
        git_clone_options_init(&options, UInt32(GIT_CLONE_OPTIONS_VERSION))
        options.fetch_opts.depth = 1
        options.fetch_opts.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_NONE
        callbacks.install(&options.fetch_opts.callbacks)
        // libgit2 has no single-branch flag; spell `--single-branch` via a one-branch fetchspec.
        options.remote_cb = { remote, repository, name, url, payload in
            guard let payload else { return GIT_EINVALID.rawValue }
            let branch = String(cString: payload.assumingMemoryBound(to: CChar.self))
            return git_remote_create_with_fetchspec(remote, repository, name, url, "+refs/heads/\(branch):refs/remotes/origin/\(branch)")
        }

        var repository: OpaquePointer?
        let code = withExtendedLifetime(callbacks) {
            branch.withCString { name in
                options.checkout_branch = name
                options.remote_cb_payload = UnsafeMutableRawPointer(mutating: name)
                return git_clone(&repository, url, directory.path, &options)
            }
        }
        defer { git_repository_free(repository) }
        guard code == 0 else {
            throw code == GIT_EUSER.rawValue ? GitError(.cancelled, "the clone was stopped") : callbacks.failure(code, "clone \(branch)")
        }
        return try GitRepository.withHandle({ git_repository_head($0, repository) }, free: git_reference_free, "read the cloned HEAD") { head in
            guard let target = git_reference_target(head) else { throw GitError(.failed, "the cloned HEAD is not a commit") }
            return GitCloneResult(commit: GitRepository.hex(target))
        }
    }

    /// Full clone into an existing directory with no `.git` (or an untouched one); rolls back completely on failure.
    public static func into(_ directory: URL, url: String, branch: String? = nil, excluding patterns: [String] = [], replacing replacements: [Replacement] = [], credentials: GitCredentialLookup? = nil, progress: @escaping (GitCloneProgress) -> Bool = { _ in true }) throws -> GitCloneIntoResult {
        GitLibrary.ensure()
        guard !url.utf8.contains(0) else { throw GitError(.invalid, "bad repository URL") }
        if let branch {
            try GitRepository.checkBranchName(branch)
        }
        guard let metadata = GitRepository.statEntry(directory.path), metadata.st_mode & S_IFMT == S_IFDIR else {
            throw GitError(.notFound, "no folder \(directory.lastPathComponent)")
        }
        let gitDirectory = directory.appendingPathComponent(".git", isDirectory: true)
        var replacedBranch: String?
        if GitRepository.statEntry(gitDirectory.path) != nil {
            guard let existing = try? GitRepository(at: directory), existing.isUntouched else {
                throw GitError(.conflict, "\(directory.lastPathComponent) already has a .git")
            }
            replacedBranch = existing.head().branch ?? "main"
            try FileManager.default.removeItem(at: gitDirectory)
        }

        let folders = existingFolders(in: directory)
        let checkout = CheckoutRecord()
        let replaced = ReplacementRecord()
        do {
            let repository = try GitRepository.create(at: directory)
            try repository.addRemote("origin", url: url)
            let name = try repository.withRemote("origin") { remote in
                try repository.fetchRemote(remote, label: url, credentials: credentials, progress: progress)
                return try branch ?? GitRepository.defaultBranch(of: remote, missing: "the repository has no branch to check out")
            }
            guard let target = repository.refOID("refs/remotes/origin/\(name)") else {
                throw GitError(.notFound, "the repository has no branch \(name)")
            }
            let commitID = GitRepository.hex(of: target)
            return try repository.withCommit(target, "read \(name)'s commit") { commit in
                try repository.createReference("refs/heads/\(name)", target: target, force: false, log: "clone: from \(url)", "make the branch \(name)")
                try repository.setUpstream(branch: name, remote: "origin")
                // Settle replacement files and move existing copies aside before checkout writes.
                var excluded = patterns
                var taken: [String] = []
                for replacement in replacements {
                    guard let theirs = try repository.fileContents(replacement.path, inCommit: commitID) else { continue }
                    let kept = try replacement.settle(theirs)
                    try replaced.setAside(replacement.path, in: repository.workdir, settled: kept == theirs ? nil : kept)
                    excluded.removeAll { $0 == "/" + replacement.path }
                    taken.append(replacement.path)
                }
                try repository.addExcludes(excluded)
                let checkedOut = checkout.run { git_checkout_tree(repository.pointer, commit, &$0) }
                guard checkedOut == 0 else { throw checkout.failure(checkedOut, "checking out \(name)") }
                try GitError.check(git_repository_set_head(repository.pointer, "refs/heads/\(name)"), "point HEAD at \(name)")
                try replaced.finish()
                return GitCloneIntoResult(branch: name, commit: commitID, replaced: taken)
            }
        } catch {
            undo(checkout.written, keeping: folders, in: directory)
            replaced.restore()
            try? FileManager.default.removeItem(at: gitDirectory)
            if let replacedBranch {
                _ = try? GitRepository.create(at: directory, initialBranch: replacedBranch)
            }
            throw error
        }
    }

    private static func existingFolders(in directory: URL) -> Set<String> {
        var folders: Set<String> = []
        guard let walk = FileManager.default.enumerator(atPath: directory.path) else { return folders }
        while let relative = walk.nextObject() as? String {
            if relative == ".git" {
                walk.skipDescendants()
                continue
            }
            if (walk.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory {
                folders.insert(relative)
            }
        }
        return folders
    }

    private static func undo(_ written: [String], keeping folders: Set<String>, in directory: URL) {
        var made: Set<String> = []
        for path in written {
            unlink(directory.appendingPathComponent(path).path)
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, !folders.contains(parent) {
                made.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        for folder in made.sorted(by: { $0.count > $1.count }) {
            rmdir(directory.appendingPathComponent(folder).path)
        }
    }

    public static func isAcceptedRemote(_ url: String) -> Bool {
        GitCredentialHost.key(of: url) != nil
    }
}

public enum GitRemote {
    public static func branches(url: String, prefix: String = "") throws -> [String] {
        GitLibrary.ensure()
        guard !url.utf8.contains(0) else { throw GitError(.invalid, "bad repository URL") }
        return try GitRepository.withHandle({ git_remote_create_detached($0, url) }, free: git_remote_free, "read \(url)") { remote in
            var callbacks = git_remote_callbacks()
            git_remote_init_callbacks(&callbacks, UInt32(GIT_REMOTE_CALLBACKS_VERSION))
            try GitError.check(git_remote_connect(remote, GIT_DIRECTION_FETCH, &callbacks, nil, nil), "connect to \(url)")
            defer { git_remote_disconnect(remote) }
            let wanted = "refs/heads/" + prefix
            return try GitRepository.remoteHeads(of: remote, "list \(url)")
                .filter { $0.name.hasPrefix(wanted) }
                .map { String($0.name.dropFirst("refs/heads/".count)) }
                .sorted()
        }
    }
}

/// Temporarily renames existing files out of the way for `GitClone.Replacement`, restoring them on failure.
final class ReplacementRecord {
    private var setAside: [(original: URL, moved: URL?)] = []
    private var settled: [(URL, Data)] = []

    func setAside(_ path: String, in directory: URL, settled bytes: Data?) throws {
        let original = directory.appendingPathComponent(path)
        var moved: URL?
        if GitRepository.statEntry(original.path) != nil {
            let aside = original.deletingLastPathComponent()
                .appendingPathComponent("." + original.lastPathComponent + ".apelin-replaced-" + UUID().uuidString)
            guard rename(original.path, aside.path) == 0 else {
                throw GitError(.failed, "set \(path) aside: \(String(cString: strerror(errno)))")
            }
            moved = aside
        }
        setAside.append((original, moved))
        if let bytes {
            settled.append((original, bytes))
        }
    }

    @objc dynamic func finish() throws {
        for (url, bytes) in settled {
            try GitRepository.writeFile(bytes, to: url, "write \(url.lastPathComponent)")
        }
        for case let (_, moved?) in setAside {
            unlink(moved.path)
        }
        setAside = []
    }

    @objc dynamic func restore() {
        for case let (original, moved?) in setAside.reversed() {
            unlink(original.path)
            rename(moved.path, original.path)
        }
        setAside = []
    }
}
