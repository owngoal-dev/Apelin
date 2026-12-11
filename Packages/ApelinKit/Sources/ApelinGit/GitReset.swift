internal import GitKit
import Darwin
import Foundation

public struct GitResetPlan: Sendable, Equatable {
    public var remote: String
    public var branch: String
    public var remoteCommit: String
    public var remoteSubject: String?
    public var head: String?
    public var currentBranch: String?
    public var unrelatedHistories: Bool
    public var lostCommitCount: Int
    public var lostCommits: [GitLogEntry]
    public var changedFiles: [GitStatusItem]
    public var overwrittenFiles: [String]
    public var upToDate: Bool
}

public struct GitResetResult: Sendable, Equatable {
    public var branch: String
    public var commit: String
    public var previousHead: String?
    public var backupBranch: String?
}

/// "Remote wins" (issue #32): resets a branch and work tree to `<remote>/<branch>` after saving
/// anything that would be lost on `apelin-backup/<yyyyMMdd-HHmmss>`. Works across unrelated histories.
extension GitRepository {
    public func fetchBranch(remote name: String, branch: String?, credentials: GitCredentialLookup? = nil, progress: @escaping (GitCloneProgress) -> Bool = { _ in true }) throws -> String {
        if let branch {
            try Self.checkBranchName(branch)
        }
        return try withRemote(name) { remote in
            let refspec = branch.map { "+refs/heads/\($0):refs/remotes/\(name)/\($0)" } ?? "+refs/heads/*:refs/remotes/\(name)/*"
            try fetchRemote(remote, label: name, refspecs: [refspec], credentials: credentials, progress: progress)
            return try branch ?? Self.defaultBranch(of: remote, missing: "\(name) names no default branch: name the branch")
        }
    }

    public func resetPlan(remote: String, branch: String) throws -> GitResetPlan {
        try Self.checkBranchName(branch)
        guard var target = refOID("refs/remotes/\(remote)/\(branch)") else {
            throw GitError(.notFound, "\(remote) has no branch \(branch)")
        }
        let remoteCommit = Self.hex(&target)
        let current = head()
        let onBranch = current.branch == branch
        if !onBranch, var local = refOID("refs/heads/\(branch)"),
           git_oid_equal(&local, &target) == 0, git_graph_descendant_of(pointer, &target, &local) != 1
        {
            throw GitError(.conflict, "the branch \(branch) is not the one checked out (\(current.branch ?? "HEAD is detached")) and has commits \(remote)/\(branch) does not: they would be lost")
        }

        var unrelated = false
        var lost: (count: Int, shown: [GitLogEntry]) = (0, [])
        if let commit = current.commit, commit != remoteCommit {
            var headID = try oid(from: commit, "read HEAD")
            var base = git_oid()
            let related = git_merge_base(&base, pointer, &headID, &target) == 0
            unrelated = !related
            if onBranch || current.branch == nil {
                let oids = try walkCommits(from: headID, hiding: related ? target : nil)
                lost = (oids.count, oids.prefix(10).map { (try? summary(of: $0)) ?? GitLogEntry(commit: Self.hex(of: $0), subject: "") })
            }
        }
        let changed = try status().filter { !($0.index == "?" && $0.worktree == "?") }
        let overwritten = try untrackedFilesReplaced(by: target)
        return GitResetPlan(
            remote: remote, branch: branch, remoteCommit: remoteCommit, remoteSubject: (try? summary(of: target))?.subject,
            head: current.commit, currentBranch: current.branch, unrelatedHistories: unrelated,
            lostCommitCount: lost.count, lostCommits: lost.shown, changedFiles: changed, overwrittenFiles: overwritten,
            upToDate: onBranch && current.commit == remoteCommit && changed.isEmpty && overwritten.isEmpty,
        )
    }

    public func reset(toRemote remote: String, branch: String, expectedRemoteCommit: String, expectedHead: String?, backupAuthor: GitSignature, now: Date = Date(), settled: [String: Data] = [:], excluding patterns: [String] = []) throws -> GitResetResult {
        let plan = try resetPlan(remote: remote, branch: branch)
        guard plan.remoteCommit == expectedRemoteCommit else {
            throw GitError(.conflict, "\(remote)/\(branch) is at \(plan.remoteCommit.prefix(7)) now, not \(expectedRemoteCommit.prefix(7)) as shown: it moved, and nothing was changed")
        }
        guard plan.head == expectedHead else {
            throw GitError(.conflict, "HEAD is at \(plan.head.map { String($0.prefix(7)) } ?? "no commit") now, not \(expectedHead.map { String($0.prefix(7)) } ?? "no commit") as shown: it moved, and nothing was changed")
        }
        let backupBranch = try backupCommit(plan, author: backupAuthor).map { try makeBackupBranch($0, now: now) }
        let kept = backupBranch.map { " (what was there is on \($0))" } ?? ""

        let target = try oid(from: plan.remoteCommit, "read \(remote)/\(branch)")
        try withCommit(target, "read \(remote)/\(branch)'s commit") { commit in
            var options = git_checkout_options()
            git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            options.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
            try GitError.check(git_checkout_tree(pointer, commit, &options), "check out \(remote)/\(branch)\(kept)")
            try createReference("refs/heads/\(branch)", target: target, force: true, log: "reset: moving to \(remote)/\(branch)", "move \(branch)\(kept)")
            try GitError.check(git_repository_set_head(pointer, "refs/heads/\(branch)"), "point HEAD at \(branch)\(kept)")
            try withTree(of: commit, "read \(remote)/\(branch)'s tree") { tree in
                try withIndex { index in
                    try GitError.check(git_index_read_tree(index, tree), "match the index\(kept)")
                    try GitError.check(git_index_write(index), "write the index\(kept)")
                }
            }
        }
        git_repository_state_cleanup(pointer)
        try setUpstream(branch: branch, remote: remote)
        try addExcludes(patterns)
        for (path, bytes) in settled.sorted(by: { $0.key < $1.key }) {
            let file = try workdir.appendingPathComponent(Self.checked([path])[0])
            guard FileManager.default.contents(atPath: file.path) != bytes else { continue }
            try Self.writeFile(bytes, to: file, "write \(path)\(kept)")
        }
        return GitResetResult(branch: branch, commit: plan.remoteCommit, previousHead: plan.head, backupBranch: backupBranch)
    }

    // MARK: Helpers

    private func untrackedFilesReplaced(by commit: git_oid) throws -> [String] {
        let tracked: Set<String> = try withIndex { index in
            Set((0 ..< git_index_entrycount(index)).compactMap {
                git_index_get_byindex(index, $0).map { String(cString: $0.pointee.path) }
            })
        }
        var replaced: Set<String> = []
        for path in try treeFiles(of: commit) where !tracked.contains(path) {
            var folder = ""
            for component in path.split(separator: "/").dropLast() {
                folder = folder.isEmpty ? String(component) : folder + "/" + component
                if !tracked.contains(folder), let metadata = Self.statEntry(workdir.appendingPathComponent(folder).path), metadata.st_mode & S_IFMT != S_IFDIR {
                    replaced.insert(folder)
                }
            }
            guard let metadata = Self.statEntry(workdir.appendingPathComponent(path).path) else { continue }
            if metadata.st_mode & S_IFMT == S_IFDIR {
                replaced.formUnion(untrackedFiles(under: path, tracked: tracked))
            } else {
                replaced.insert(path)
            }
        }
        return replaced.sorted()
    }

    private func treeFiles(of commit: git_oid) throws -> [String] {
        try withCommit(commit) { object in
            try withTree(of: object) { tree in
                var paths: [String] = []
                let code = withUnsafeMutablePointer(to: &paths) { payload in
                    git_tree_walk(tree, GIT_TREEWALK_PRE, { root, entry, payload in
                        guard let root, let entry, let payload, git_tree_entry_type(entry) == GIT_OBJECT_BLOB else { return 0 }
                        payload.assumingMemoryBound(to: [String].self).pointee
                            .append(String(cString: root) + String(cString: git_tree_entry_name(entry)))
                        return 0
                    }, payload)
                }
                try GitError.check(code, "read a commit's tree")
                return paths
            }
        }
    }

    @objc private dynamic func untrackedFiles(under path: String, tracked: Set<String>) -> [String] {
        guard let walk = FileManager.default.enumerator(atPath: workdir.appendingPathComponent(path).path) else { return [] }
        var files: [String] = []
        while let relative = walk.nextObject() as? String {
            if (walk.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory {
                if (relative as NSString).lastPathComponent.lowercased() == ".git" {
                    walk.skipDescendants()
                }
                continue
            }
            let full = path + "/" + relative
            if !tracked.contains(full) {
                files.append(full)
            }
        }
        return files
    }

    private func backupCommit(_ plan: GitResetPlan, author: GitSignature) throws -> String? {
        guard !plan.changedFiles.isEmpty || !plan.overwrittenFiles.isEmpty else { return plan.head }
        var treeID = git_oid()
        try withIndex { current in
            try Self.withHandle({ git_index_new($0) }, free: git_index_free, "make the backup's index") { saved in
                let fromWorkTree = Set(plan.changedFiles.map(\.path)).union(plan.overwrittenFiles)
                for position in 0 ..< git_index_entrycount(current) {
                    guard var entry = git_index_get_byindex(current, position)?.pointee,
                          !fromWorkTree.contains(String(cString: entry.path)),
                          (entry.flags & UInt16(GIT_INDEX_ENTRY_STAGEMASK)) == 0
                    else { continue }
                    try GitError.check(git_index_add(saved, &entry), "save the index")
                }
                for path in fromWorkTree.sorted() {
                    try addWorkTreeFile(path, to: saved)
                }
                try GitError.check(git_index_write_tree_to(&treeID, saved, pointer), "save the work tree")
            }
        }
        return try withTree(treeID, "save the work tree") { tree in
            let message = "Saved by Apelin before resetting to \(plan.remote)/\(plan.branch)\n\nThe uncommitted changes and the files the reset replaced, on top of the commit HEAD was at.\n"
            let commitID = try plan.head.map {
                try withCommit($0, "read HEAD") { try createCommit(ref: nil, tree: tree, parents: [$0], message: message, author: author, "save the work tree") }
            } ?? createCommit(ref: nil, tree: tree, parents: [], message: message, author: author, "save the work tree")
            return Self.hex(of: commitID)
        }
    }

    @objc private dynamic func addWorkTreeFile(_ path: String, to index: OpaquePointer?) throws {
        guard let metadata = Self.statEntry(workdir.appendingPathComponent(path).path) else { return }
        let kind = metadata.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFLNK else { return }
        var blob = git_oid()
        try GitError.check(git_blob_create_from_workdir(&blob, pointer, path), "save \(path)")
        var entry = git_index_entry()
        entry.mode = kind == S_IFLNK ? 0o120000 : (metadata.st_mode & 0o111 != 0 ? 0o100755 : 0o100644)
        entry.id = blob
        entry.file_size = UInt32(truncatingIfNeeded: metadata.st_size)
        try path.withCString { name in
            entry.path = name
            try GitError.check(git_index_add(index, &entry), "save \(path)")
        }
    }

    @objc private dynamic func makeBackupBranch(_ commit: String, now: Date) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = "apelin-backup/" + formatter.string(from: now)
        var target = try oid(from: commit, "read the backup")
        for attempt in 1 ... 100 {
            let name = attempt == 1 ? stamp : "\(stamp)-\(attempt)"
            var reference: OpaquePointer?
            let code = git_reference_create(&reference, pointer, "refs/heads/" + name, &target, 0, "reset: saved before it")
            git_reference_free(reference)
            guard code != 0 else { return name }
            guard code == GIT_EEXISTS.rawValue else { throw GitError.last(code, "make the backup branch") }
        }
        throw GitError(.conflict, "no free name for the backup branch \(stamp)")
    }
}
