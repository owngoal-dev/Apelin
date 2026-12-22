internal import GitKit
import Foundation

public struct GitRemoteBranches: Sendable, Equatable {
    public var name: String
    public var branches: [String]

    public init(name: String, branches: [String]) {
        self.name = name
        self.branches = branches
    }
}

public struct GitBranchList: Sendable, Equatable {
    public var head: GitHead
    public var local: [String]
    /// What the last fetch of each remote brought, without its symbolic `HEAD`.
    public var remotes: [GitRemoteBranches]
}

/// Where a switch goes from and to, read before anything changes.
public struct GitSwitchPlan: Sendable, Equatable {
    public var branch: String
    public var commit: String
    public var head: GitHead
    /// The remote a new local branch follows; nil when the local branch is there already.
    public var tracking: String?
}

/// What a switch does with a file at the root of the project that Apelin keeps in its own way.
public enum GitSettlement: Sendable, Equatable {
    case asCheckout
    /// Leaves the folder's file alone, excluding it from git when the branch has none.
    case keep
    /// Puts these bytes in place of what the caller read in the folder and knows to be recorded in git;
    /// nil for no file. Anything else found there by then refuses the switch.
    case write(Data, over: Data?)
}

/// Branches of a chat's project (issue #121): every switch is a safe checkout that refuses, and names
/// the files, rather than lose what is not committed.
public extension GitRepository {
    func branches() throws -> GitBranchList {
        let remotes = try remotes().map(\.name)
        var local: [String] = []
        var remote: [String: [String]] = [:]
        try eachBranch { name, isLocal, _ in
            if isLocal {
                local.append(name)
            } else if let owner = remotes.filter({ name.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) {
                remote[owner, default: []].append(String(name.dropFirst(owner.count + 1)))
            }
        }
        return GitBranchList(head: head(), local: local.sorted(), remotes: remotes.compactMap { name in
            remote[name].map { GitRemoteBranches(name: name, branches: $0.sorted()) }
        })
    }

    /// The commits that local and remote-tracking branches are at.
    func branchTips() throws -> Set<String> {
        var tips: Set<String> = []
        try eachBranch { _, _, reference in
            if let id = git_reference_target(reference) {
                tips.insert(Self.hex(id))
            }
        }
        return tips
    }

    /// Switches to a local branch, or with `remote` to the local branch of the same name, which is made
    /// to follow the remote's when there is none. `settling` answers for root files by name.
    func switchBranch(to branch: String, remote: String? = nil, settling: (GitSwitchPlan) throws -> [String: GitSettlement] = { _ in [:] }) throws -> GitHead {
        try Self.checkBranchName(branch)
        if let remote {
            try withRemote(remote) { _ in }
        }
        let current = head()
        if current.branch == branch, remote == nil || current.commit != nil {
            try checkFollows(branch, remote)
            return current
        }
        let plan = try switchPlan(to: branch, remote: remote, from: current)
        try checkNothingUnderWay()
        try checkDetachedCommitsAreKept(current)
        let settlements = try settling(plan).filter { $0.value != .asCheckout }
        try checkUncommittedFilesSurvive(plan, settled: Set(settlements.keys))

        let ref = "refs/heads/" + branch
        if plan.tracking != nil {
            try checkBranchIsNew(branch)
        }
        // The new branch waits for the checkout: on an unborn HEAD of the same name it would become what the folder is compared with.
        let kept = try checkOut(plan, settlements)
        if let tracking = plan.tracking {
            try createReference(ref, target: oid(from: plan.commit, "read \(branch)"), force: false, log: "branch: Created from \(tracking)/\(branch)", "make the branch \(branch)")
        }
        try GitError.check(git_repository_set_head(pointer, ref), "point HEAD at \(branch)")
        if let tracking = plan.tracking {
            try setUpstream(branch: branch, remote: tracking)
        }
        try addExcludes(kept.map { "/" + $0 })
        return head()
    }

    /// Makes a branch where HEAD is and switches to it; the folder and the index stay as they are.
    func startBranch(_ branch: String) throws -> GitHead {
        try Self.checkBranchName(branch)
        try checkNothingUnderWay()
        let current = head()
        guard current.branch != branch else { throw GitError(.conflict, "there is a branch \(branch) already") }
        try checkBranchIsNew(branch)
        if let commit = current.commit {
            try createBranch(branch, at: commit)
        }
        try GitError.check(git_repository_set_head(pointer, "refs/heads/" + branch), "point HEAD at \(branch)")
        return head()
    }
}

// MARK: - Checks before a switch

private extension GitRepository {
    /// Leaves out the symbolic `HEAD` of a remote.
    func eachBranch(_ body: (_ name: String, _ isLocal: Bool, _ reference: OpaquePointer) -> Void) throws {
        try Self.withHandle({ git_branch_iterator_new($0, pointer, GIT_BRANCH_ALL) }, free: git_branch_iterator_free, "list the branches") { iterator in
            while true {
                var next: OpaquePointer?
                var type = GIT_BRANCH_LOCAL
                let code = git_branch_next(&next, &type, iterator)
                guard code != GIT_ITEROVER.rawValue else { return }
                try GitError.check(code, "list the branches")
                guard let reference = next else { return }
                defer { git_reference_free(reference) }
                guard type == GIT_BRANCH_LOCAL || git_reference_type(reference) != GIT_REFERENCE_SYMBOLIC else { continue }
                body(String(cString: git_reference_shorthand(reference)), type == GIT_BRANCH_LOCAL, reference)
            }
        }
    }

    func switchPlan(to branch: String, remote: String?, from head: GitHead) throws -> GitSwitchPlan {
        if let commit = commit(ofBranch: branch) {
            try checkFollows(branch, remote)
            guard !isCheckedOutElsewhere(branch) else {
                throw GitError(.conflict, "\(branch) is checked out in another folder of this repository")
            }
            return GitSwitchPlan(branch: branch, commit: commit, head: head)
        }
        guard let remote else { throw GitError(.notFound, "no branch \(branch)") }
        guard let target = refOID("refs/remotes/\(remote)/\(branch)") else {
            throw GitError(.notFound, "\(remote) has no branch \(branch): fetch it first")
        }
        return GitSwitchPlan(branch: branch, commit: Self.hex(of: target), head: head, tracking: remote)
    }

    /// A local branch stands for a remote's of the same name unless it follows another remote.
    @objc dynamic func checkFollows(_ branch: String, _ remote: String?) throws {
        guard let remote, let followed = localConfigValue("branch.\(branch).remote"), followed != remote, followed != "." else { return }
        throw GitError(.conflict, "the branch \(branch) here follows \(followed), not \(remote): rename it, or switch to it as it is")
    }

    @objc dynamic func isCheckedOutElsewhere(_ branch: String) -> Bool {
        var reference: OpaquePointer?
        defer { git_reference_free(reference) }
        return git_branch_lookup(&reference, pointer, branch, GIT_BRANCH_LOCAL) == 0
            && git_branch_is_head(reference) != 1 && git_branch_is_checked_out(reference) == 1
    }

    @objc dynamic func checkNothingUnderWay() throws {
        let unfinished: String? = switch git_repository_state_t(UInt32(bitPattern: git_repository_state(pointer))) {
        case GIT_REPOSITORY_STATE_NONE: nil
        case GIT_REPOSITORY_STATE_MERGE: "merge"
        case GIT_REPOSITORY_STATE_REVERT, GIT_REPOSITORY_STATE_REVERT_SEQUENCE: "revert"
        case GIT_REPOSITORY_STATE_CHERRYPICK, GIT_REPOSITORY_STATE_CHERRYPICK_SEQUENCE: "cherry-pick"
        case GIT_REPOSITORY_STATE_BISECT: "bisect"
        default: "rebase"
        }
        guard let unfinished else { return }
        throw GitError(.conflict, "a \(unfinished) is under way: finish or abort it before switching branches")
    }

    /// Commits made on a detached HEAD are on no branch, so nothing would lead back to them.
    func checkDetachedCommitsAreKept(_ head: GitHead) throws {
        guard head.branch == nil, let commit = head.commit else { return }
        var id = try oid(from: commit, "read HEAD")
        var tips: [git_oid] = []
        try Self.withHandle({ git_reference_iterator_new($0, pointer) }, free: git_reference_iterator_free, "list the references") { iterator in
            var reference: OpaquePointer?
            while git_reference_next(&reference, iterator) == 0 {
                defer { git_reference_free(reference) }
                var peeled: OpaquePointer?
                defer { git_object_free(peeled) }
                if git_reference_peel(&peeled, reference, GIT_OBJECT_COMMIT) == 0, let tip = git_object_id(peeled) {
                    tips.append(tip.pointee)
                }
            }
        }
        let reachable = git_graph_reachable_from_any(pointer, &id, &tips, tips.count)
        try GitError.check(reachable, "find the branches that hold \(commit.prefix(7))")
        guard reachable == 0 else { return }
        throw GitError(.conflict, "HEAD is detached at \(commit.prefix(7)), which is on no branch and would be lost: make a branch for it first")
    }

    /// Names everything uncommitted the switch would touch before it changes anything. libgit2's safe checkout is
    /// not enough: it does not see a change that is in the index alone, and where a folder makes way for a file it
    /// removes the untracked files inside. The folder's copies of `settled` files are the caller's to answer for.
    func checkUncommittedFilesSurvive(_ plan: GitSwitchPlan, settled: Set<String>) throws {
        let items = try status()
        let unmerged = items.filter { $0.index == "U" }.map(\.path)
        guard unmerged.isEmpty else {
            throw GitError(.conflict, "these files have conflicts to resolve before switching branches: \(Self.briefList(unmerged))")
        }
        let target = try oid(from: plan.commit, "read \(plan.branch)")
        let kept = try Set(treeFiles(of: target))
        let changed = try changedFiles(from: plan.head.commit, to: plan.commit)
        let folders = Set(changed.flatMap(Self.folders(of:)))
        var lost = try Set(untrackedFilesReplaced(by: target)).subtracting(settled)
        for item in items where item.index != "?" {
            let path = item.path
            guard changed.contains(path) || folders.contains(path) || Self.folders(of: path).contains(where: changed.contains) else { continue }
            let isStaged = item.index != " "
            // A file the user deleted is no loss when the branch does not have it either.
            let isGoneFromBoth = item.worktree == "D" && !kept.contains(path) && !folders.contains(path)
            if isStaged || !settled.contains(path) && !isGoneFromBoth {
                lost.insert(path)
            }
        }
        guard lost.isEmpty else {
            throw GitError(.uncommitted, "switching to \(plan.branch) would overwrite changes that are not committed: \(Self.briefList(lost.sorted()))")
        }
    }

    @objc dynamic static func folders(of path: String) -> [String] {
        let components = path.split(separator: "/")
        return (1 ..< max(components.count, 1)).map { components.prefix($0).joined(separator: "/") }
    }

    func changedFiles(from old: String?, to new: String) throws -> Set<String> {
        func diff(_ base: OpaquePointer?) throws -> Set<String> {
            try withCommit(new) { commit in
                try withTree(of: commit) { tree in
                    try Self.withHandle({ git_diff_tree_to_tree($0, pointer, base, tree, nil) }, free: git_diff_free, "compare the branches") { diff in
                        var paths: Set<String> = []
                        for position in 0 ..< git_diff_num_deltas(diff) {
                            guard let delta = git_diff_get_delta(diff, position)?.pointee else { continue }
                            for path in [delta.old_file.path, delta.new_file.path] {
                                path.map { _ = paths.insert(String(cString: $0)) }
                            }
                        }
                        return paths
                    }
                }
            }
        }
        guard let old else { return try diff(nil) }
        return try withCommit(old) { try withTree(of: $0) { try diff($0) } }
    }

    @objc dynamic func checkBranchIsNew(_ branch: String) throws {
        let local = try branches().local
        guard !local.contains(branch) else { throw GitError(.conflict, "there is a branch \(branch) already") }
        if let beside = local.first(where: { $0.hasPrefix(branch + "/") || branch.hasPrefix($0 + "/") }) {
            throw GitError(.conflict, "\(branch) cannot be made while there is a branch \(beside): one name cannot be the folder of the other")
        }
    }
}

// MARK: - The checkout

private extension GitRepository {
    /// Checks out the plan's commit. A settled file is written with the rest, from trees made for this
    /// checkout, so that the folder never holds the branch's own copy of it. Returns the files the branch
    /// does not have that stay in the folder.
    func checkOut(_ plan: GitSwitchPlan, _ settlements: [String: GitSettlement]) throws -> [String] {
        try withCommit(plan.commit, "read \(plan.branch)'s commit") { commit in
            try withTree(of: commit) { theirs in
                // A folder of that name on the branch is git's to refuse.
                let settled = settlements.filter { rootEntry($0.key, in: theirs)?.mode != GIT_FILEMODE_TREE.rawValue }
                guard !settled.isEmpty else {
                    try safeCheckout(plan) { git_checkout_tree(pointer, commit, &$0) }
                    return []
                }
                var written: [String: git_oid?] = [:]
                var replaced: [String: git_oid?] = [:]
                for (path, settlement) in settled {
                    if case let .write(bytes, over: known) = settlement {
                        try written.updateValue(blob(bytes), forKey: path)
                        try replaced.updateValue(known.map(blob), forKey: path)
                    } else {
                        written.updateValue(nil, forKey: path)
                        replaced.updateValue(nil, forKey: path)
                    }
                }
                let target = try tree(theirs, changing: written)
                let baseline = try withHeadTree(plan.head) { try tree($0, changing: replaced) }
                try withTree(target) { target in
                    try withTree(baseline) { baseline in
                        try safeCheckout(plan) {
                            $0.baseline = baseline
                            return git_checkout_tree(pointer, target, &$0)
                        }
                    }
                }
                return try withIndex { index in
                    var kept: [String] = []
                    for path in settled.keys.sorted() {
                        if let entry = rootEntry(path, in: theirs) {
                            try setIndexEntry(path, entry, in: index)
                        } else {
                            let code = git_index_remove(index, path, 0)
                            guard code == 0 || code == GIT_ENOTFOUND.rawValue else { throw GitError.last(code, "match the index") }
                            kept.append(path)
                        }
                    }
                    try GitError.check(git_index_write(index), "write the index")
                    return kept
                }
            }
        }
    }

    func safeCheckout(_ plan: GitSwitchPlan, _ body: (inout git_checkout_options) -> Int32) throws {
        let checkout = CheckoutRecord()
        let code = checkout.run(body)
        guard code != 0 else { return }
        let failure = checkout.failure(code, "switching to \(plan.branch)")
        throw failure.kind == .conflict ? GitError(.uncommitted, failure.message) : failure
    }

    func withHeadTree<T>(_ head: GitHead, _ body: (OpaquePointer?) throws -> T) throws -> T {
        guard let commit = head.commit else { return try body(nil) }
        return try withCommit(commit, "read HEAD") { try withTree(of: $0) { try body($0) } }
    }

    func rootEntry(_ name: String, in tree: OpaquePointer) -> (id: git_oid, mode: UInt32)? {
        guard let entry = git_tree_entry_byname(tree, name), let id = git_tree_entry_id(entry) else { return nil }
        return (id.pointee, git_tree_entry_filemode(entry).rawValue)
    }

    /// `source` with these root files replaced, or taken out where the blob is nil.
    func tree(_ source: OpaquePointer?, changing files: [String: git_oid?]) throws -> git_oid {
        try Self.withHandle({ git_treebuilder_new($0, pointer, source) }, free: git_treebuilder_free, "prepare the checkout") { builder in
            for (name, blob) in files {
                if var blob {
                    try GitError.check(git_treebuilder_insert(nil, builder, name, &blob, GIT_FILEMODE_BLOB), "prepare \(name)")
                } else if git_treebuilder_get(builder, name) != nil {
                    try GitError.check(git_treebuilder_remove(builder, name), "prepare \(name)")
                }
            }
            var id = git_oid()
            try GitError.check(git_treebuilder_write(&id, builder), "prepare the checkout")
            return id
        }
    }

    func blob(_ bytes: Data) throws -> git_oid {
        var id = git_oid()
        try bytes.withUnsafeBytes { buffer in
            try GitError.check(git_blob_create_from_buffer(&id, pointer, buffer.baseAddress, buffer.count), "prepare the checkout")
        }
        return id
    }

    /// Without the file's times and size, git compares the folder's copy the next time it looks.
    func setIndexEntry(_ path: String, _ source: (id: git_oid, mode: UInt32), in index: OpaquePointer) throws {
        var entry = git_index_entry()
        entry.id = source.id
        entry.mode = source.mode
        try path.withCString { name in
            entry.path = name
            try GitError.check(git_index_add(index, &entry), "match the index")
        }
    }
}
