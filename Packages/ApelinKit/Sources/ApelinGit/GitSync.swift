internal import GitKit
import Darwin
import Foundation

public struct GitPushProgress: Sendable, Equatable {
    public var current: Int
    public var total: Int
    public var bytes: Int
}

/// One reference a fetch moved; `from` is nil when created.
public struct GitRefUpdate: Sendable, Equatable {
    public var ref: String
    public var from: String?
    public var to: String
}

public struct GitFetchResult: Sendable, Equatable {
    public var remote: String
    public var updated: [GitRefUpdate]
    public var comparison: GitRemoteComparison?
}

public struct GitLogEntry: Sendable, Equatable {
    public var commit: String
    public var subject: String
}

/// Local branch beside the same-named branch the remote advertised to a fetch.
public struct GitRemoteComparison: Sendable, Equatable {
    public var branch: String
    public var local: String
    public var localSubject: String
    public var remote: String?
    public var remoteOnly: [GitLogEntry] = []
    public var remoteOnlyCount = 0
}

public struct GitPullResult: Sendable, Equatable {
    public var branch: String
    public var from: String?
    public var to: String
    public var upToDate: Bool
}

public struct GitPushResult: Sendable, Equatable {
    public var remote: String
    public var branch: String
    public var commit: String
    public var from: String?
    public var forced = false
}

/// Force-with-lease guard: overwrite only while the remote is at `expectedCommit` (and local at `localCommit`).
public struct GitLease: Sendable, Equatable {
    public var expectedCommit: String
    public var localCommit: String?

    public init(expectedCommit: String, localCommit: String? = nil) {
        self.expectedCommit = expectedCommit
        self.localCommit = localCommit
    }
}

public extension GitRepository {
    func fetch(remote name: String = "origin", comparing branch: String? = nil, listing: Int = 10, credentials: GitCredentialLookup? = nil, progress: @escaping (GitCloneProgress) -> Bool = { _ in true }) throws -> GitFetchResult {
        var local: String?
        if let branch {
            try Self.checkBranchName(branch)
            local = commit(ofBranch: branch)
            guard local != nil else { throw GitError(.notFound, "no branch \(branch) with a commit") }
        }
        return try withRemote(name) { remote in
            let updated = try fetchRemote(remote, label: name, credentials: credentials, progress: progress)
            var result = GitFetchResult(remote: name, updated: updated)
            if let branch, let local {
                let advertised = try Self.remoteHeads(of: remote).first { $0.name == "refs/heads/" + branch }.map { Self.hex(of: $0.oid) }
                result.comparison = try compare(branch: branch, local: local, remote: advertised, remoteName: name, listing: listing)
            }
            return result
        }
    }

    /// Remote branches at `url` that hold `commit` (sorted with `first` leading). Downloads objects
    /// without adding a remote or updating any refs, tags, or FETCH_HEAD.
    func branches(at url: String, holding commit: String, first: String? = nil, credentials: GitCredentialLookup? = nil, progress: @escaping (GitCloneProgress) -> Bool = { _ in true }) throws -> [String] {
        guard Self.isCommitID(commit) else { throw GitError(.invalid, "\(commit.debugDescription) is not a commit ID") }
        var target = try oid(from: commit, "read \(commit)")
        return try Self.withHandle({ git_remote_create_anonymous($0, pointer, url) }, free: git_remote_free, "reach \(url)") { remote in
            defer { git_remote_disconnect(remote) }
            // Destination ref is never written since we only download without updating tips.
            try fetchRemote(remote, label: url, refspecs: ["+refs/heads/*:refs/apelin/unwritten/*"], downloadOnly: true, credentials: credentials, progress: progress)
            let holding = try Self.remoteHeads(of: remote).compactMap { ref, oid -> String? in
                guard ref.hasPrefix("refs/heads/") else { return nil }
                var tip = oid
                // 1 is "is a descendant"; an error (a tip never fetched) holds nothing.
                return git_oid_cmp(&tip, &target) == 0 || git_graph_descendant_of(pointer, &tip, &target) == 1
                    ? String(ref.dropFirst("refs/heads/".count)) : nil
            }
            return holding.sorted { $0 == first || ($1 != first && $0 < $1) }
        }
    }

    @objc dynamic func commit(ofBranch branch: String) -> String? {
        guard Self.isValidBranchName(branch), let id = refOID("refs/heads/" + branch) else { return nil }
        return Self.hex(of: id)
    }

    private func compare(branch: String, local: String, remote: String?, remoteName: String, listing: Int) throws -> GitRemoteComparison {
        let base = try oid(from: local, "read \(branch)")
        var comparison = try GitRemoteComparison(branch: branch, local: local, localSubject: summary(of: base).subject, remote: remote)
        guard let remote, remote != local else { return comparison }
        let tip = try oid(from: remote, "read \(remoteName)'s \(branch)")
        let oids = try walkCommits(from: tip, hiding: base, missingStart: "the fetch did not bring \(remoteName)'s \(branch): its refspec leaves it out", "walk \(branch)")
        comparison.remoteOnlyCount = oids.count
        comparison.remoteOnly = try oids.prefix(listing).map(summary(of:))
        return comparison
    }

    /// Fast-forward-only pull of the checked-out branch from its upstream or `remote`.
    func pull(remote: String? = nil, credentials: GitCredentialLookup? = nil, progress: @escaping (GitCloneProgress) -> Bool = { _ in true }) throws -> GitPullResult {
        guard let branch = head().branch else { throw GitError(.invalid, "HEAD is not on a branch") }
        let local = "refs/heads/" + branch
        let configured = localConfigValue("branch.\(branch).remote")
        let remoteName = remote ?? configured ?? "origin"
        let upstream = configured == remoteName && localConfigValue("branch.\(branch).merge") != nil
            ? try upstreamRef(of: branch)
            : "refs/remotes/\(remoteName)/\(branch)"

        _ = try fetch(remote: remoteName, credentials: credentials, progress: progress)

        guard var target = refOID(upstream) else {
            throw GitError(.notFound, "\(remoteName) has no branch for \(branch) (\(upstream))")
        }
        let to = Self.hex(&target)
        let from = head().commit
        guard from != to else { return GitPullResult(branch: branch, from: from, to: to, upToDate: true) }

        let analysis: UInt32 = try Self.withHandle({ git_annotated_commit_lookup($0, pointer, &target) }, free: git_annotated_commit_free, "read \(upstream)") { annotated in
            var analysis = git_merge_analysis_t(rawValue: 0)
            var preference = git_merge_preference_t(rawValue: 0)
            var heads: [OpaquePointer?] = [annotated]
            try GitError.check(git_merge_analysis(&analysis, &preference, pointer, &heads, 1), "compare \(branch) with \(upstream)")
            return analysis.rawValue
        }
        guard analysis & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue == 0 else {
            return GitPullResult(branch: branch, from: from, to: from ?? to, upToDate: true)
        }
        guard analysis & (GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue | GIT_MERGE_ANALYSIS_UNBORN.rawValue) != 0 else {
            throw GitError(.notFastForward, "\(branch) and \(upstream) have diverged: a pull only fast-forwards, so merge or rebase them first")
        }

        try withCommit(target, "read \(upstream)'s commit") { commit in
            let checkout = CheckoutRecord()
            let code = checkout.run { git_checkout_tree(pointer, commit, &$0) }
            guard code == 0 else { throw checkout.failure(code, "fast-forward \(branch)") }
        }

        let message = "pull: fast-forward to \(upstream)"
        let matching = try from.map { try oid(from: $0, "read \(branch)") }
        try createReference(local, target: target, force: matching != nil, matching: matching, log: message, matching == nil ? "make \(branch)" : "move \(branch)")
        return GitPullResult(branch: branch, from: from, to: to, upToDate: false)
    }

    /// Pushes `branch` (default: checked-out) and records its upstream. Never forced without `lease`;
    /// with a lease, libgit2 sends the negotiated remote commit as old-value so the remote enforces CAS too.
    func push(remote name: String = "origin", branch: String? = nil, lease: GitLease? = nil, credentials: GitCredentialLookup? = nil, remoteCommit: @escaping (String?) -> Void = { _ in }, progress: @escaping (GitPushProgress) -> Bool = { _ in true }) throws -> GitPushResult {
        guard let branch = branch ?? head().branch else {
            throw GitError(.invalid, "HEAD is not on a branch: name the branch to push")
        }
        try Self.checkBranchName(branch)
        let local = "refs/heads/" + branch
        guard let commit = commit(ofBranch: branch) else {
            throw GitError(.notFound, "no branch \(branch) with a commit to push")
        }
        if let lease {
            guard Self.isCommitID(lease.expectedCommit), lease.localCommit.map(Self.isCommitID) ?? true else {
                throw GitError(.invalid, "a lease names full commit IDs")
            }
            if let approved = lease.localCommit, approved != commit {
                throw GitError(.localChanged, "\(branch) is at \(commit) now, not \(approved), the commit this push was to send: nothing was pushed")
            }
        }
        let callbacks = RemoteCallbacks(credentials: credentials)
        callbacks.pushProgress = progress
        callbacks.lease = lease.map { (ref: local, expectedCommit: $0.expectedCommit) }
        callbacks.remoteCommit = { ref, found in
            if ref == local {
                remoteCommit(found)
            }
        }
        let code = try withRemote(name) { remote in
            var options = git_push_options()
            git_push_options_init(&options, UInt32(GIT_PUSH_OPTIONS_VERSION))
            callbacks.install(&options.callbacks)
            let refspec = (lease == nil ? "" : "+") + "\(local):\(local)"
            return withExtendedLifetime(callbacks) {
                Self.withStrings([refspec]) { git_remote_push(remote, &$0, &options) }
            }
        }
        if let lease, let refusal = callbacks.leaseRefusal {
            let state = refusal.found.map { "is at \($0) now, not \(lease.expectedCommit)" } ?? "is gone, so it is not at \(lease.expectedCommit)"
            throw GitError(.remoteChanged, "\(name)'s \(branch) \(state), the commit this push was to replace: it changed since, so nothing was pushed")
        }
        guard code != GIT_ENONFASTFORWARD.rawValue else {
            throw GitError(.rejected, "\(name)'s \(branch) has commits this one does not: pull first")
        }
        guard code == 0 else { throw callbacks.failure(code, "push \(branch) to \(name)") }
        if let rejected = callbacks.rejections.first {
            throw GitError(.rejected, "\(name) refused \(rejected.ref): \(rejected.status)")
        }
        try setUpstream(branch: branch, remote: name)
        return GitPushResult(remote: name, branch: branch, commit: commit, from: callbacks.negotiated.first { $0.ref == local }?.from, forced: lease != nil)
    }

    @objc dynamic func addExcludes(_ patterns: [String]) throws {
        guard !patterns.contains(where: { $0.isEmpty || $0.contains("\n") || $0.utf8.contains(0) }) else {
            throw GitError(.invalid, "bad exclude pattern")
        }
        guard let path = git_repository_path(pointer) else { throw GitError(.notFound, "no git directory") }
        let info = URL(fileURLWithPath: String(cString: path), isDirectory: true).appendingPathComponent("info", isDirectory: true)
        if mkdir(info.path, 0o755) != 0, errno != EEXIST {
            throw GitError(.failed, "make .git/info: \(String(cString: strerror(errno)))")
        }
        let file = info.appendingPathComponent("exclude")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let present = Set(text.split(separator: "\n").map(String.init))
        let missing = patterns.filter { !present.contains($0) }
        guard !missing.isEmpty else { return }
        let prefix = text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
        try Self.writeFile(Data((prefix + missing.joined(separator: "\n") + "\n").utf8), to: file, "write .git/info/exclude")
    }
}

/// Safe checkout that overwrites neither tracked changes nor ignored files, recording conflicts and written paths for rollback.
final class CheckoutRecord {
    private(set) var conflicts: [String] = []
    private(set) var written: [String] = []

    func run(_ body: (inout git_checkout_options) -> Int32) -> Int32 {
        var options = git_checkout_options()
        git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        options.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED.rawValue
        options.notify_flags = GIT_CHECKOUT_NOTIFY_CONFLICT.rawValue
        let payload = Unmanaged.passUnretained(self).toOpaque()
        options.notify_payload = payload
        options.notify_cb = { _, path, _, _, _, payload in
            if let path, let payload {
                Unmanaged<CheckoutRecord>.fromOpaque(payload).takeUnretainedValue().conflicts.append(String(cString: path))
            }
            return 0
        }
        options.progress_payload = payload
        options.progress_cb = { path, _, _, payload in
            if let path, let payload {
                Unmanaged<CheckoutRecord>.fromOpaque(payload).takeUnretainedValue().written.append(String(cString: path))
            }
        }
        return withExtendedLifetime(self) { body(&options) }
    }

    func failure(_ code: Int32, _ what: String) -> GitError {
        guard code == GIT_ECONFLICT.rawValue || !conflicts.isEmpty else { return GitError.last(code, what) }
        let paths = conflicts.isEmpty ? "" : ": \(GitRepository.briefList(conflicts))"
        return GitError(.conflict, "\(what) would overwrite what is in the folder\(paths)")
    }
}
