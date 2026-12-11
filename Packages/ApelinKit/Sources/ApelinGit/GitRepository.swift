internal import GitKit
import ApelinCore
import Darwin
import Foundation

public struct GitSignature: Sendable, Equatable {
    public var name: String
    public var email: String

    public init(name: String, email: String) {
        self.name = name
        self.email = email
    }
}

/// One changed path in `git status --porcelain` form (`?` `?` for untracked).
public struct GitStatusItem: Sendable, Equatable {
    public var path: String
    public var index: String
    public var worktree: String

    public init(path: String, index: String, worktree: String) {
        self.path = path
        self.index = index
        self.worktree = worktree
    }
}

public struct GitHead: Sendable, Equatable {
    /// Named branch even when unborn; nil when detached.
    public var branch: String?
    /// Commit HEAD points at; nil on an unborn branch.
    public var commit: String?
}

public struct GitRemoteEntry: Sendable, Equatable {
    public var name: String
    public var url: String?
    /// Non-nil only when `pushurl` or a `pushInsteadOf` rewrite differs from `url`.
    public var pushURL: String?

    public init(name: String, url: String?, pushURL: String? = nil) {
        self.name = name
        self.url = url
        self.pushURL = pushURL
    }
}

/// A repository whose work tree is exactly `workdir` — never searches upwards so a project
/// without a repository never reaches a parent folder's. All input paths are literal work-tree-relative.
public final class GitRepository: @unchecked Sendable {
    let pointer: OpaquePointer
    public let workdir: URL

    public init(at url: URL) throws {
        GitLibrary.ensure()
        var owned: OpaquePointer?
        try GitError.check(git_repository_open_ext(&owned, url.path, GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue, nil), "open \(url.lastPathComponent)")
        defer { git_repository_free(owned) }
        guard let repository = owned else { throw GitError(.notFound, "no repository at \(url.lastPathComponent)") }
        guard git_repository_is_bare(repository) == 0, let workdir = git_repository_workdir(repository) else {
            throw GitError(.invalid, "\(url.lastPathComponent) is a bare repository")
        }
        let opened = URL(fileURLWithPath: String(cString: workdir), isDirectory: true)
        guard CanonicalPath.resolve(opened.path) == CanonicalPath.resolve(url.path) else {
            throw GitError(.invalid, "\(url.lastPathComponent) is not the root of its repository")
        }
        owned = nil
        pointer = repository
        self.workdir = url
    }

    public static func create(at url: URL, initialBranch: String = "main") throws -> GitRepository {
        try makeRepository(at: url, bare: false, initialBranch: initialBranch)
        return try GitRepository(at: url)
    }

    @objc dynamic static func createBare(at url: URL, initialBranch: String = "main") throws {
        try makeRepository(at: url, bare: true, initialBranch: initialBranch)
    }

    @objc private dynamic static func makeRepository(at url: URL, bare: Bool, initialBranch: String) throws {
        GitLibrary.ensure()
        var options = git_repository_init_options()
        git_repository_init_options_init(&options, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION))
        options.flags = GIT_REPOSITORY_INIT_MKPATH.rawValue | GIT_REPOSITORY_INIT_NO_REINIT.rawValue | (bare ? GIT_REPOSITORY_INIT_BARE.rawValue : 0)
        var repository: OpaquePointer?
        let code = initialBranch.withCString { branch -> Int32 in
            options.initial_head = branch
            return git_repository_init_ext(&repository, url.path, &options)
        }
        try GitError.check(code, "create a \(bare ? "bare " : "")repository at \(url.lastPathComponent)")
        git_repository_free(repository)
    }

    deinit { git_repository_free(pointer) }

    // MARK: HEAD & Status

    public func head() -> GitHead {
        var reference: OpaquePointer?
        let code = git_repository_head(&reference, pointer)
        defer { git_reference_free(reference) }
        if code == 0, let reference {
            let branch = git_reference_is_branch(reference) != 0 ? String(cString: git_reference_shorthand(reference)) : nil
            return GitHead(branch: branch, commit: git_reference_target(reference).map { Self.hex($0) })
        }
        guard code == GIT_EUNBORNBRANCH.rawValue else { return GitHead(branch: nil, commit: nil) }
        var symbolic: OpaquePointer?
        defer { git_reference_free(symbolic) }
        guard git_reference_lookup(&symbolic, pointer, "HEAD") == 0, let target = git_reference_symbolic_target(symbolic) else {
            return GitHead(branch: nil, commit: nil)
        }
        let name = String(cString: target)
        return GitHead(branch: name.hasPrefix("refs/heads/") ? String(name.dropFirst("refs/heads/".count)) : name, commit: nil)
    }

    public func status() throws -> [GitStatusItem] {
        var options = git_status_options()
        git_status_options_init(&options, UInt32(GIT_STATUS_OPTIONS_VERSION))
        options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
        options.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue | GIT_STATUS_OPT_SORT_CASE_SENSITIVELY.rawValue
        return try Self.withHandle({ git_status_list_new($0, pointer, &options) }, free: git_status_list_free, "read the status") { list in
            (0 ..< git_status_list_entrycount(list)).compactMap { position in
                guard let entry = git_status_byindex(list, position)?.pointee else { return nil }
                let flags = entry.status.rawValue
                guard flags & GIT_STATUS_IGNORED.rawValue == 0,
                      let delta = entry.index_to_workdir ?? entry.head_to_index,
                      let path = delta.pointee.new_file.path ?? delta.pointee.old_file.path
                else { return nil }
                return GitStatusItem(path: String(cString: path), index: Self.statusLetter(flags, index: true), worktree: Self.statusLetter(flags, index: false))
            }
        }
    }

    private static let indexStatus: [(git_status_t, String)] = [(GIT_STATUS_INDEX_NEW, "A"), (GIT_STATUS_INDEX_MODIFIED, "M"), (GIT_STATUS_INDEX_DELETED, "D"), (GIT_STATUS_INDEX_RENAMED, "R"), (GIT_STATUS_INDEX_TYPECHANGE, "T")]
    private static let worktreeStatus: [(git_status_t, String)] = [(GIT_STATUS_WT_NEW, "?"), (GIT_STATUS_WT_MODIFIED, "M"), (GIT_STATUS_WT_DELETED, "D"), (GIT_STATUS_WT_RENAMED, "R"), (GIT_STATUS_WT_TYPECHANGE, "T")]

    @objc private dynamic static func statusLetter(_ flags: UInt32, index: Bool) -> String {
        guard flags & GIT_STATUS_CONFLICTED.rawValue == 0 else { return "U" }
        guard !(index && flags & GIT_STATUS_WT_NEW.rawValue != 0 && flags & GIT_STATUS_INDEX_NEW.rawValue == 0) else { return "?" }
        return (index ? indexStatus : worktreeStatus).first { flags & $0.0.rawValue != 0 }?.1 ?? " "
    }

    // MARK: Diff, Stage & Commit

    @objc public dynamic func diff(path: String? = nil, staged: Bool = false, limit: Int = 8 << 20) throws -> String {
        var options = git_diff_options()
        git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
        options.flags = GIT_DIFF_DISABLE_PATHSPEC_MATCH.rawValue
            | (staged ? 0 : GIT_DIFF_INCLUDE_UNTRACKED.rawValue | GIT_DIFF_RECURSE_UNTRACKED_DIRS.rawValue | GIT_DIFF_SHOW_UNTRACKED_CONTENT.rawValue)
        let paths = try path.map { try Self.checked([$0]) } ?? []
        var diff: OpaquePointer?
        try Self.withStrings(paths) { pathspec in
            options.pathspec = pathspec
            if staged {
                try withHeadCommit { commit in
                    if let commit {
                        try withTree(of: commit, "read HEAD's tree") { try GitError.check(git_diff_tree_to_index(&diff, pointer, $0, nil, &options), "diff the index") }
                    } else {
                        try GitError.check(git_diff_tree_to_index(&diff, pointer, nil, nil, &options), "diff the index")
                    }
                }
            } else {
                try GitError.check(git_diff_index_to_workdir(&diff, pointer, nil, &options), "diff the work tree")
            }
        }
        defer { git_diff_free(diff) }
        return try Self.withBuf { buffer in
            try GitError.check(git_diff_to_buf(&buffer, diff, GIT_DIFF_FORMAT_PATCH), "format the diff")
            guard let bytes = buffer.ptr, buffer.size > 0 else { return "" }
            let count = min(buffer.size, limit)
            let text = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
            return count < buffer.size ? text + "\n… diff cut at \(limit) bytes of \(buffer.size)\n" : text
        }
    }

    @objc public dynamic func stage(_ paths: [String]) throws {
        let paths = try Self.checked(paths)
        try withIndex { index in
            for path in paths {
                if Self.statEntry(workdir.appendingPathComponent(path).path) != nil {
                    try GitError.check(git_index_add_bypath(index, path), "stage \(path)")
                } else {
                    try GitError.check(git_index_remove_bypath(index, path), "stage the removal of \(path)")
                }
            }
            try GitError.check(git_index_write(index), "write the index")
        }
    }

    @objc public dynamic func stageAll() throws {
        try withIndex { index in
            try GitError.check(git_index_add_all(index, nil, GIT_INDEX_ADD_DEFAULT.rawValue, nil, nil), "stage every change")
            try GitError.check(git_index_update_all(index, nil, nil, nil), "stage the removed files")
            try GitError.check(git_index_write(index), "write the index")
        }
    }

    /// True when HEAD is unborn with no references, no remotes, and nothing staged.
    @objc public dynamic var isUntouched: Bool {
        guard git_repository_head_unborn(pointer) == 1 else { return false }
        func empty(_ read: (UnsafeMutablePointer<git_strarray>) -> Int32) -> Bool {
            var list = git_strarray()
            defer { git_strarray_dispose(&list) }
            return read(&list) == 0 && list.count == 0
        }
        return empty { git_reference_list($0, pointer) } && empty { git_remote_list($0, pointer) }
            && ((try? withIndex { git_index_entrycount($0) == 0 }) ?? false)
    }

    @objc public dynamic func unstage(_ paths: [String]) throws {
        let paths = try Self.checked(paths)
        try withHeadCommit { commit in
            try Self.withStrings(paths) { try GitError.check(git_reset_default(pointer, commit, &$0), "unstage") }
        }
    }

    @discardableResult
    public func commit(message: String, author: GitSignature) throws -> String {
        let message = try Self.validatedMessage(message, author: author)
        return try withIndex { index in
            var treeID = git_oid()
            try GitError.check(git_index_write_tree(&treeID, index), "write the tree")
            return try withHeadCommit { parent in
                if let parent, git_oid_equal(git_commit_tree_id(parent), &treeID) != 0 {
                    throw GitError(.invalid, "nothing to commit: the index matches HEAD")
                }
                if parent == nil, git_index_entrycount(index) == 0 {
                    throw GitError(.invalid, "nothing to commit: the index is empty")
                }
                return try withTree(treeID) { tree in
                    let id = try createCommit(ref: "HEAD", tree: tree, parents: parent.map { [$0] } ?? [], message: message + "\n", author: author)
                    return Self.hex(of: id)
                }
            }
        }
    }

    public func configuredSignature() -> GitSignature? {
        var signature: UnsafeMutablePointer<git_signature>?
        guard git_signature_default(&signature, pointer) == 0, let signature else { return nil }
        defer { git_signature_free(signature) }
        return GitSignature(name: String(cString: signature.pointee.name), email: String(cString: signature.pointee.email))
    }

    public func fileContents(_ path: String, inCommit commit: String, limit: Int = 8 << 20) throws -> Data? {
        let path = try Self.checked([path])[0]
        return try withCommit(commit, "read \(commit)") { object in
            try withTree(of: object, "read \(commit)'s tree") { tree in
                var entry: OpaquePointer?
                let found = git_tree_entry_bypath(&entry, tree, path)
                guard found != GIT_ENOTFOUND.rawValue else { return nil }
                try GitError.check(found, "find \(path) in \(commit)")
                defer { git_tree_entry_free(entry) }
                guard git_tree_entry_type(entry) == GIT_OBJECT_BLOB else { return nil }
                return try Self.withHandle({ git_blob_lookup($0, pointer, git_tree_entry_id(entry)) }, free: git_blob_free, "read \(path)") { blob in
                    let size = Int(git_blob_rawsize(blob))
                    guard size <= limit else { throw GitError(.invalid, "\(path) in \(commit) is larger than \(limit) bytes") }
                    guard size > 0, let bytes = git_blob_rawcontent(blob) else { return Data() }
                    return Data(bytes: bytes, count: size)
                }
            }
        }
    }

    // MARK: Remotes, Branches & Config

    public func remotes() throws -> [GitRemoteEntry] {
        var names = git_strarray()
        try GitError.check(git_remote_list(&names, pointer), "list the remotes")
        defer { git_strarray_dispose(&names) }
        return (0 ..< names.count).compactMap { position in
            guard let raw = names.strings[position] else { return nil }
            let name = String(cString: raw)
            let url = remoteURL(name)
            let push = remotePushURL(name)
            return GitRemoteEntry(name: name, url: url, pushURL: push == url ? nil : push)
        }.sorted { $0.name < $1.name }
    }

    @objc public dynamic func remoteURL(_ name: String = "origin") -> String? {
        remoteAddress(name, push: false)
    }

    @objc public dynamic func remotePushURL(_ name: String = "origin") -> String? {
        remoteAddress(name, push: true)
    }

    @objc private dynamic func remoteAddress(_ name: String, push: Bool) -> String? {
        var remote: OpaquePointer?
        guard !name.utf8.contains(0), git_remote_lookup(&remote, pointer, name) == 0, let remote else { return nil }
        defer { git_remote_free(remote) }
        return ((push ? git_remote_pushurl(remote) : nil) ?? git_remote_url(remote)).map { String(cString: $0) }
    }

    @objc public dynamic func addRemote(_ name: String, url: String) throws {
        guard !name.utf8.contains(0), !url.utf8.contains(0) else { throw GitError(.invalid, "bad remote") }
        var remote: OpaquePointer?
        try GitError.check(git_remote_create(&remote, pointer, name, url), "add the remote \(name)")
        git_remote_free(remote)
    }

    @objc public dynamic func setRemoteURL(_ name: String, url: String) throws {
        try withRemote(name) { _ in }
        guard !url.utf8.contains(0) else { throw GitError(.invalid, "bad remote URL") }
        try GitError.check(git_remote_set_url(pointer, name, url), "point \(name) at the address")
        if localConfigValue("remote.\(name).pushurl") != nil {
            try GitError.check(git_remote_set_pushurl(pointer, name, nil), "clear \(name)'s push address")
        }
    }

    @objc public dynamic func removeRemote(_ name: String) throws {
        guard !name.utf8.contains(0) else { throw GitError(.invalid, "\(name.debugDescription) is not a remote name") }
        try GitError.check(git_remote_delete(pointer, name), "remove the remote \(name)")
    }

    @objc public dynamic func localConfigValue(_ key: String) -> String? {
        guard !key.utf8.contains(0) else { return nil }
        return (try? withLocalConfig { local -> String? in
            Self.withBuf { git_config_get_string_buf(&$0, local, key) == 0 ? $0.ptr.map { String(cString: $0) } : nil }
        }) ?? nil
    }

    @objc public dynamic func setLocalConfigValue(_ value: String, for key: String) throws {
        guard !key.utf8.contains(0), !value.utf8.contains(0) else { throw GitError(.invalid, "bad configuration") }
        try withLocalConfig { local in
            try GitError.check(git_config_set_string(local, key, value), "set \(key)")
        }
    }

    @objc dynamic func createBranch(_ name: String, at commit: String) throws {
        try Self.checkBranchName(name)
        try withCommit(commit, "read \(commit)") { target in
            var branch: OpaquePointer?
            try GitError.check(git_branch_create(&branch, pointer, name, target, 0), "make \(name)")
            git_reference_free(branch)
        }
    }

    @objc public dynamic static func isValidBranchName(_ name: String) -> Bool {
        GitLibrary.ensure()
        var valid: Int32 = 0
        return !name.utf8.contains(0) && !name.hasPrefix("-") && git_branch_name_is_valid(&valid, name) == 0 && valid != 0
    }

    @objc public dynamic static func isValidRemoteName(_ name: String) -> Bool {
        GitLibrary.ensure()
        var valid: Int32 = 0
        return !name.utf8.contains(0) && !name.hasPrefix("-") && git_remote_name_is_valid(&valid, name) == 0 && valid != 0
    }

    /// 40 lowercase hex digits (SHA-1) or 64 (SHA-256).
    @objc public dynamic static func isCommitID(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64) && text.utf8.allSatisfy(isLowerHex)
    }

    @objc dynamic static func checkBranchName(_ name: String) throws {
        guard isValidBranchName(name) else { throw GitError(.invalid, "\(name.debugDescription) is not a branch name") }
    }

    @objc dynamic static func isLowerHex(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte) || (0x61 ... 0x66).contains(byte)
    }

    // MARK: Internal libgit2 RAII Helpers

    func oid(from hex: String, _ what: String) throws -> git_oid {
        var oid = git_oid()
        try GitError.check(git_oid_fromstr(&oid, hex), what)
        return oid
    }

    func refOID(_ ref: String) -> git_oid? {
        guard !ref.utf8.contains(0) else { return nil }
        var oid = git_oid()
        return git_reference_name_to_id(&oid, pointer, ref) == 0 ? oid : nil
    }

    static func withHandle<T>(_ open: (UnsafeMutablePointer<OpaquePointer?>) -> Int32, free: (OpaquePointer?) -> Void, _ what: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        try GitError.check(open(&handle), what)
        guard let handle else { throw GitError(.notFound, what) }
        defer { free(handle) }
        return try body(handle)
    }

    func withCommit<T>(_ oid: git_oid, _ what: String = "read a commit", _ body: (OpaquePointer) throws -> T) throws -> T {
        var oid = oid
        return try Self.withHandle({ git_commit_lookup($0, pointer, &oid) }, free: git_commit_free, what, body)
    }

    func withCommit<T>(_ id: String, _ what: String = "read a commit", _ body: (OpaquePointer) throws -> T) throws -> T {
        try withCommit(oid(from: id, what), what, body)
    }

    func withTree<T>(of commit: OpaquePointer, _ what: String = "read a commit's tree", _ body: (OpaquePointer) throws -> T) throws -> T {
        try Self.withHandle({ git_commit_tree($0, commit) }, free: git_tree_free, what, body)
    }

    func withTree<T>(_ oid: git_oid, _ what: String = "read the tree", _ body: (OpaquePointer) throws -> T) throws -> T {
        var oid = oid
        return try Self.withHandle({ git_tree_lookup($0, pointer, &oid) }, free: git_tree_free, what, body)
    }

    func withIndex<T>(_ what: String = "open the index", _ body: (OpaquePointer) throws -> T) throws -> T {
        try Self.withHandle({ git_repository_index($0, pointer) }, free: git_index_free, what, body)
    }

    func withRemote<T>(_ name: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard Self.isValidRemoteName(name) else { throw GitError(.invalid, "\(name.debugDescription) is not a remote name") }
        var remote: OpaquePointer?
        let code = git_remote_lookup(&remote, pointer, name)
        guard code == 0, let remote else {
            throw code == GIT_ENOTFOUND.rawValue ? GitError(.notFound, "no remote \(name)") : GitError.last(code, "read the remote \(name)")
        }
        defer { git_remote_free(remote) }
        return try body(remote)
    }

    func createReference(_ name: String, target: git_oid, force: Bool, matching old: git_oid? = nil, log: String, _ what: String) throws {
        var target = target
        var reference: OpaquePointer?
        let code: Int32 = if var old {
            git_reference_create_matching(&reference, pointer, name, &target, force ? 1 : 0, &old, log)
        } else {
            git_reference_create(&reference, pointer, name, &target, force ? 1 : 0, log)
        }
        git_reference_free(reference)
        try GitError.check(code, what)
    }

    func createCommit(ref: String?, tree: OpaquePointer, parents: [OpaquePointer], message: String, author: GitSignature, _ what: String = "commit") throws -> git_oid {
        var signature: UnsafeMutablePointer<git_signature>?
        try GitError.check(git_signature_now(&signature, author.name, author.email), "make the signature")
        defer { git_signature_free(signature) }
        var commitID = git_oid()
        var parents: [OpaquePointer?] = parents
        let code = parents.withUnsafeMutableBufferPointer { buffer in
            git_commit_create(&commitID, pointer, ref, signature, signature, nil, message, tree, buffer.count, buffer.baseAddress)
        }
        try GitError.check(code, what)
        return commitID
    }

    @objc dynamic func setUpstream(branch: String, remote: String) throws {
        try setLocalConfigValue(remote, for: "branch.\(branch).remote")
        try setLocalConfigValue("refs/heads/\(branch)", for: "branch.\(branch).merge")
    }

    @objc dynamic func upstreamRef(of branch: String) throws -> String {
        try Self.withBuf { buffer in
            try GitError.check(git_branch_upstream_name(&buffer, pointer, "refs/heads/" + branch), "find \(branch)'s upstream")
            guard let ptr = buffer.ptr else { throw GitError(.notFound, "find \(branch)'s upstream") }
            return String(cString: ptr)
        }
    }

    func walkCommits(from start: git_oid, hiding hidden: git_oid? = nil, missingStart: String? = nil, _ what: String = "walk the history") throws -> [git_oid] {
        try Self.withHandle({ git_revwalk_new($0, pointer) }, free: git_revwalk_free, "walk the history") { walk in
            try GitError.check(git_revwalk_sorting(walk, GIT_SORT_TOPOLOGICAL.rawValue | GIT_SORT_TIME.rawValue), "walk the history")
            var start = start
            let pushed = git_revwalk_push(walk, &start)
            guard pushed == 0 else {
                throw missingStart.map { GitError(.notFound, $0) } ?? GitError.last(pushed, what)
            }
            if var hidden {
                try GitError.check(git_revwalk_hide(walk, &hidden), what)
            }
            var oids: [git_oid] = []
            var next = git_oid()
            while git_revwalk_next(&next, walk) == 0 {
                oids.append(next)
            }
            return oids
        }
    }

    func summary(of oid: git_oid) throws -> GitLogEntry {
        try withCommit(oid, "read a commit") { commit in
            let subject = git_commit_summary(commit).map { String(cString: $0) } ?? ""
            return GitLogEntry(commit: Self.hex(of: oid), subject: subject.count > 200 ? String(subject.prefix(200)) + "…" : subject)
        }
    }

    @discardableResult
    func fetchRemote(_ remote: OpaquePointer, label: String, refspecs: [String]? = nil, downloadOnly: Bool = false, credentials: GitCredentialLookup?, progress: @escaping (GitCloneProgress) -> Bool) throws -> [GitRefUpdate] {
        let callbacks = RemoteCallbacks(credentials: credentials)
        callbacks.fetchProgress = progress
        var options = git_fetch_options()
        git_fetch_options_init(&options, UInt32(GIT_FETCH_OPTIONS_VERSION))
        callbacks.install(&options.callbacks)
        if downloadOnly {
            options.update_fetchhead = 0
            options.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_NONE
        }
        let code: Int32 = withExtendedLifetime(callbacks) {
            guard let refspecs else {
                return downloadOnly ? git_remote_download(remote, nil, &options) : git_remote_fetch(remote, nil, &options, nil)
            }
            return Self.withStrings(refspecs) {
                downloadOnly ? git_remote_download(remote, &$0, &options) : git_remote_fetch(remote, &$0, &options, nil)
            }
        }
        guard code == 0 else { throw callbacks.failure(code, "fetch \(label)") }
        return callbacks.updates
    }

    @objc dynamic static func defaultBranch(of remote: OpaquePointer?, missing: String) throws -> String {
        // The list the fetch read stays readable after it disconnected.
        try withBuf { buffer in
            let found = git_remote_default_branch(&buffer, remote)
            guard found == 0, let reference = buffer.ptr.map({ String(cString: $0) }), reference.hasPrefix("refs/heads/") else {
                throw found == GIT_ENOTFOUND.rawValue || found == 0 ? GitError(.notFound, missing) : GitError.last(found, "read the remote's default branch")
            }
            let name = String(reference.dropFirst("refs/heads/".count))
            try checkBranchName(name)
            return name
        }
    }

    static func remoteHeads(of remote: OpaquePointer, _ what: String = "read what the remote has") throws -> [(name: String, oid: git_oid)] {
        var heads: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
        var count = 0
        try GitError.check(git_remote_ls(&heads, &count, remote), what)
        return (0 ..< count).compactMap { index in
            guard let head = heads?[index]?.pointee, let name = head.name else { return nil }
            return (String(cString: name), head.oid)
        }
    }

    static func validatedMessage(_ message: String, author: GitSignature) throws -> String {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { throw GitError(.invalid, "the commit message is empty") }
        guard !author.name.isEmpty, !author.email.isEmpty else { throw GitError(.invalid, "the author has no name or email") }
        return message
    }

    @objc dynamic static func briefList(_ items: [String], limit: Int = 5) -> String {
        items.prefix(limit).joined(separator: ", ") + (items.count > limit ? " and \(items.count - limit) more" : "")
    }

    static func statEntry(_ path: String) -> stat? {
        var metadata = stat()
        return lstat(path, &metadata) == 0 ? metadata : nil
    }

    static func writeFile(_ data: Data, to url: URL, _ what: String) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw GitError(.failed, "\(what): \(error)")
        }
    }

    static func withBuf<T>(_ body: (inout git_buf) throws -> T) rethrows -> T {
        var buffer = git_buf()
        defer { git_buf_dispose(&buffer) }
        return try body(&buffer)
    }

    private func withLocalConfig<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try Self.withHandle({ git_repository_config($0, pointer) }, free: git_config_free, "read the configuration") { config in
            try Self.withHandle({ git_config_open_level($0, config, GIT_CONFIG_LEVEL_LOCAL) }, free: git_config_free, "read the local configuration", body)
        }
    }

    private func withHeadCommit<T>(_ body: (OpaquePointer?) throws -> T) throws -> T {
        var reference: OpaquePointer?
        let code = git_repository_head(&reference, pointer)
        defer { git_reference_free(reference) }
        if code == GIT_EUNBORNBRANCH.rawValue || code == GIT_ENOTFOUND.rawValue {
            return try body(nil)
        }
        try GitError.check(code, "read HEAD")
        return try Self.withHandle({ git_reference_peel($0, reference, GIT_OBJECT_COMMIT) }, free: git_commit_free, "read HEAD's commit") { try body($0) }
    }

    /// Refuses absolute paths, `..`, NUL, empty paths, and anything inside `.git`; strips leading `./`.
    @objc dynamic static func checked(_ paths: [String]) throws -> [String] {
        try paths.map { path in
            guard CanonicalPath.isPlainRelative(path) else {
                throw GitError(.invalid, "\(path.debugDescription) is not a path inside the project")
            }
            let components = CanonicalPath.components(path)
            guard !components.isEmpty, components.first != ".git" else {
                throw GitError(.invalid, "\(path.debugDescription) is not a path inside the work tree")
            }
            return components.joined(separator: "/")
        }
    }

    static func withStrings<T>(_ strings: [String], _ body: (inout git_strarray) throws -> T) rethrows -> T {
        var copies = strings.map { strdup($0) }
        defer { copies.forEach { free($0) } }
        return try copies.withUnsafeMutableBufferPointer { buffer in
            var array = git_strarray()
            array.strings = buffer.baseAddress
            array.count = buffer.count
            return try body(&array)
        }
    }

    @objc dynamic static func hex(_ oid: UnsafePointer<git_oid>) -> String {
        var characters = [CChar](repeating: 0, count: Int(GIT_OID_MAX_HEXSIZE) + 1)
        git_oid_tostr(&characters, characters.count, oid)
        return String(cString: characters)
    }

    static func hex(of oid: git_oid) -> String {
        var oid = oid
        return hex(&oid)
    }
}

/// Git's ignore matcher applied one path at a time during export; tracked files and parent folders survive.
public final class GitIgnoreRules {
    private let repository: GitRepository
    private let index: OpaquePointer

    /// Without a repository, an empty index lives in `scratch` with its workdir pointed at `root` in memory.
    public init(root: URL, repository: GitRepository?, scratch: URL) throws {
        let repository = try repository ?? GitRepository.create(at: scratch)
        if repository.workdir != root {
            try GitError.check(git_repository_set_workdir(repository.pointer, root.path, 0), "read the project's ignore rules")
        }
        var index: OpaquePointer?
        try GitError.check(git_repository_index(&index, repository.pointer), "read the tracked files")
        guard let index else { throw GitError(.invalid, "the repository has no index") }
        self.repository = repository
        self.index = index
    }

    deinit { git_index_free(index) }

    public func ignores(_ path: String, isDirectory: Bool) throws -> Bool {
        guard CanonicalPath.isPlainRelative(path) else {
            throw GitError(.invalid, "\(path.debugDescription) is not a path inside the work tree")
        }
        let tracked = isDirectory ? git_index_find_prefix(nil, index, path + "/") : git_index_find(nil, index, path)
        guard tracked != 0 else { return false }
        guard tracked == GIT_ENOTFOUND.rawValue else {
            try GitError.check(tracked, "find the tracked path")
            return false
        }
        var ignored: Int32 = 0
        try GitError.check(git_ignore_path_is_ignored(&ignored, repository.pointer, path), "read the ignore rules for \(path)")
        return ignored != 0
    }
}
