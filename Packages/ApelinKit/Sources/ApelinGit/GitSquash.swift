internal import GitKit
import Foundation

public enum GitSquashBase: Sendable, Equatable {
    case commit(String)
    case count(Int)
}

public struct GitSquashPlan: Sendable, Equatable {
    public var branch: String
    public var head: String
    public var base: String
    public var commits: [GitLogEntry]
    public var count: Int
    public var upstream: String?
    public var published: Int
}

public struct GitSquashResult: Sendable, Equatable {
    public var plan: GitSquashPlan
    public var commit: String
}

/// Squash commits on the checked-out branch (owner, 2026-10-31): leaves work tree and index intact,
/// pushes nothing, and keeps the old HEAD in the branch reflog.
extension GitRepository {
    public func squashPlan(_ base: GitSquashBase, listing: Int = 50) throws -> GitSquashPlan {
        guard let branch = head().branch, let headID = head().commit else {
            throw GitError(.invalid, "HEAD is not on a branch with a commit: switch to the branch to squash")
        }
        var tip = try oid(from: headID, "read HEAD")
        var parent = try resolveBase(base, from: tip)
        let baseID = Self.hex(&parent)
        if git_oid_equal(&parent, &tip) == 0, git_graph_descendant_of(pointer, &tip, &parent) != 1 {
            throw GitError(.conflict, "\(baseID) is not an ancestor of \(branch)'s \(headID): nothing was squashed")
        }

        let range = try walkCommits(from: tip, hiding: parent, "walk \(branch)")
        guard range.count >= 2 else {
            throw GitError(.conflict, "\(branch) has \(range.count == 0 ? "no commit" : "one commit") after \(baseID): a squash combines two or more, so nothing was squashed")
        }
        let changed = try status().filter { $0.index != "?" }
        guard changed.isEmpty else {
            throw GitError(.conflict, "\(branch) has changes not committed (\(Self.briefList(changed.map(\.path)))): commit them or set them aside first; nothing was squashed")
        }
        let commits = try range.prefix(listing).map(summary(of:))
        let (upstream, published) = try publishedCount(branch: branch, base: parent, range: range)
        return GitSquashPlan(branch: branch, head: headID, base: baseID, commits: commits, count: range.count, upstream: upstream, published: published)
    }

    public func squash(base: String, expectedHead: String, message: String, author: GitSignature) throws -> GitSquashResult {
        guard Self.isCommitID(base), Self.isCommitID(expectedHead) else {
            throw GitError(.invalid, "a squash names full commit IDs")
        }
        let message = try Self.validatedMessage(message, author: author)
        if let current = head().commit, current != expectedHead {
            throw GitError(.headChanged, "\(head().branch ?? "HEAD") is at \(current) now, not \(expectedHead): nothing was squashed")
        }
        let plan = try squashPlan(.commit(base))
        var tip = try oid(from: plan.head, "read HEAD")
        let parent = try oid(from: plan.base, "read \(plan.base)")
        var commitID = try withCommit(tip, "read HEAD") { headCommit in
            try withTree(of: headCommit, "read HEAD's tree") { tree in
                try withCommit(parent, "read \(plan.base)") { baseCommit in
                    try createCommit(ref: nil, tree: tree, parents: [baseCommit], message: message + "\n", author: author)
                }
            }
        }
        // CAS against the head the plan read; reflog retains the old head.
        var moved: OpaquePointer?
        defer { git_reference_free(moved) }
        let log = "squash: \(plan.count) commits after \(String(plan.base.prefix(7))) into one"
        let update = git_reference_create_matching(&moved, pointer, "refs/heads/" + plan.branch, &commitID, 1, &tip, log)
        if update == GIT_EMODIFIED.rawValue {
            throw GitError(.headChanged, "\(plan.branch) moved while it was squashed: nothing was squashed")
        }
        try GitError.check(update, "move \(plan.branch)")
        return GitSquashResult(plan: plan, commit: Self.hex(&commitID))
    }

    private func resolveBase(_ base: GitSquashBase, from tip: git_oid) throws -> git_oid {
        switch base {
        case let .commit(text):
            guard (7 ... 64).contains(text.utf8.count), text.utf8.allSatisfy(Self.isLowerHex) else {
                throw GitError(.invalid, "\(text.debugDescription) is not a commit ID: give at least seven of its digits")
            }
            var prefix = git_oid()
            try GitError.check(git_oid_fromstrn(&prefix, text, text.utf8.count), "read \(text)")
            var object: OpaquePointer?
            let code = git_object_lookup_prefix(&object, pointer, &prefix, text.utf8.count, GIT_OBJECT_COMMIT)
            guard code == 0, let object else {
                throw code == GIT_EAMBIGUOUS.rawValue
                    ? GitError(.invalid, "\(text) names more than one commit: give more of its digits")
                    : GitError(.notFound, "no commit \(text)")
            }
            defer { git_object_free(object) }
            return git_object_id(object).pointee
        case let .count(count):
            guard count >= 2 else {
                throw GitError(.conflict, "a squash combines two or more commits, not \(count): nothing was squashed")
            }
            return try withCommit(tip, "read HEAD") { headCommit in
                var ancestor: OpaquePointer?
                guard git_commit_nth_gen_ancestor(&ancestor, headCommit, UInt32(count)) == 0, let ancestor else {
                    throw GitError(.conflict, "the branch has no commit \(count) back from HEAD: a squash keeps the commit before the ones it combines, so name fewer; nothing was squashed")
                }
                defer { git_commit_free(ancestor) }
                return git_commit_id(ancestor).pointee
            }
        }
    }

    private func publishedCount(branch: String, base: git_oid, range: [git_oid]) throws -> (String?, Int) {
        guard let ref = try? upstreamRef(of: branch), let upstream = refOID(ref) else { return (nil, 0) }
        let shown = ref.hasPrefix("refs/remotes/") ? String(ref.dropFirst("refs/remotes/".count)) : ref
        let wanted = Set(range.map(Self.hex(of:)))
        let published = try walkCommits(from: upstream, hiding: base, "walk \(shown)").filter { wanted.contains(Self.hex(of: $0)) }.count
        return (shown, published)
    }
}
