import CryptoKit
import Foundation

enum GitHubSkillFailure: Error, Equatable {
    case repositoryNotFound(String, words: String?)
    case refNotFound(String, words: String?)
    case pathNotFound(String)
    case rateLimited(resetsAt: Date?, retryAfter: TimeInterval?, words: String?)
    case refused(status: Int, words: String?)
    case tooManyFiles, unreadable, changed(String)
}

struct GitHubSkillScan: Equatable, Sendable {
    let place: GitHubSkillPlace
    let candidates: [GitHubSkillCandidate]
    let omitted: Int
}

struct GitHubSkillScanner: Sendable {
    static let apiVersion = "2026-03-10"
    static let concurrentReads = 4

    let exchange: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let live: GitHubSkillScanner = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: config)
        return GitHubSkillScanner { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GitHubSkillFailure.unreadable }
            return (data, http)
        }
    }()

    private struct RepoReply: Decodable { let default_branch: String }
    private struct RefReply: Decodable { let ref: String }
    private struct CommitReply: Decodable {
        struct Inner: Decodable {
            struct Tree: Decodable { let sha: String }
            let tree: Tree
        }

        let sha: String
        let commit: Inner
    }

    private struct ContentItem: Decodable {
        let name, type: String
        let sha: String?
    }

    private struct TreeReply: Decodable {
        struct Item: Decodable {
            let path, type, mode, sha: String?
            let size: Int?
        }

        let truncated: Bool
        let tree: [Item]
    }

    private struct ErrorReply: Decodable { let message: String? }

    func scan(
        _ link: GitHubSkillLink, builtInNames: Set<String>,
        progress: @escaping @Sendable (_ read: Int, _ total: Int) async -> Void = { _, _ in },
    ) async throws -> GitHubSkillScan {
        let (place, tree) = try await locate(link)
        let entries = try await entries(of: tree, in: place)
        let (layouts, omitted) = GitHubSkillLayout.layouts(of: entries, topName: place.folderName, single: place.single)
        if place.single, layouts.isEmpty {
            throw GitHubSkillFailure.pathNotFound(Self.join(place.path, GitHubSkillLink.skillFileName))
        }
        var texts = [String?](repeating: nil, count: layouts.count)
        await progress(0, layouts.count)
        try await bounded(Array(layouts.indices)) { index in
            let entry = layouts[index].instructions
            guard entry.kind == .file, entry.size <= GitHubSkillCandidate.maximumInstructionsBytes else { return (index, nil as String?) }
            return try await (index, String(data: raw(Self.join(place.path, entry.path), sha: entry.sha, in: place), encoding: .utf8))
        } each: { done, result in
            texts[result.0] = result.1
            await progress(done, layouts.count)
        }
        return GitHubSkillScan(place: place, candidates: layouts.indices.map { layouts[$0].candidate(text: texts[$0], builtInNames: builtInNames) }, omitted: omitted)
    }

    func download(
        _ candidate: GitHubSkillCandidate, from place: GitHubSkillPlace, into folder: URL,
        progress: @escaping @Sendable (_ file: String) async -> Void = { _ in },
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for path in candidate.folders.sorted() {
            try fm.createDirectory(at: folder.appendingPathComponent(path, isDirectory: true), withIntermediateDirectories: true)
        }
        let base = Self.join(place.path, candidate.folder)
        try await bounded(candidate.files) { file in
            try await (file, raw(Self.join(base, file.path), sha: file.sha, in: place))
        } each: { _, result in
            let target = folder.appendingPathComponent(result.0.path, isDirectory: false)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try result.1.write(to: target, options: .withoutOverwriting)
            await progress(result.0.path)
        }
    }

    func locate(_ link: GitHubSkillLink) async throws -> (place: GitHubSkillPlace, tree: String) {
        let words = link.words
        let first = words.first ?? ""
        let reserved = link.target == .skillFile ? 1 : 0
        let (ref, lookup, consumed): (String, [String], Int)
        if link.target == .repository || (link.namespace == nil && first == "HEAD") {
            let branch = try await defaultBranch(of: link)
            (ref, lookup, consumed) = (branch, ["heads"] + branch.split(separator: "/").map(String.init), link.target == .repository ? 0 : 1)
        } else if link.namespace == nil, Self.isCommitID(first, abbreviated: false) {
            (ref, lookup, consumed) = (first, [first], 1)
        } else if let (name, namespace) = try await matchingRef(of: link, leaving: reserved) {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            (ref, lookup, consumed) = (name, [namespace.rawValue] + parts, parts.count)
        } else if link.namespace == nil, Self.isCommitID(first, abbreviated: true) {
            (ref, lookup, consumed) = (first, [first], 1)
        } else {
            throw GitHubSkillFailure.refNotFound(first, words: nil)
        }
        let (commit, rootTree) = try await commit(lookup, ref: ref, of: link)
        var path = Array(words.dropFirst(consumed))
        if link.target == .skillFile {
            path.removeLast()
        }
        let place = GitHubSkillPlace(owner: link.owner, repository: link.repository, ref: ref, commit: commit, path: path.joined(separator: "/"), single: link.target == .skillFile)
        return try await path.isEmpty ? (place, rootTree) : (place, folderTree(path, at: commit, of: link))
    }

    private func defaultBranch(of link: GitHubSkillLink) async throws -> String {
        let data = try await fetch(api(["repos", link.owner, link.repository])) { .repositoryNotFound(link.fullName, words: $0) }
        guard let reply = try? JSONDecoder().decode(RepoReply.self, from: data), !reply.default_branch.isEmpty else { throw GitHubSkillFailure.unreadable }
        return reply.default_branch
    }

    private func matchingRef(of link: GitHubSkillLink, leaving reserved: Int) async throws -> (String, GitHubSkillLink.Namespace)? {
        let words = link.words
        for namespace in link.namespace.map({ [$0] }) ?? [.heads, .tags] {
            let data = try await fetch(api(["repos", link.owner, link.repository, "git", "matching-refs", namespace.rawValue, words[0]])) {
                .repositoryNotFound(link.fullName, words: $0)
            }
            guard let refs = try? JSONDecoder().decode([RefReply].self, from: data) else { throw GitHubSkillFailure.unreadable }
            let prefix = "refs/\(namespace.rawValue)/"
            var best: [String] = []
            for item in refs where item.ref.hasPrefix(prefix) {
                let parts = item.ref.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                if parts.count > best.count, parts.count + reserved <= words.count, Array(words.prefix(parts.count)) == parts {
                    best = parts
                }
            }
            if !best.isEmpty {
                return (best.joined(separator: "/"), namespace)
            }
        }
        return nil
    }

    private func commit(_ lookup: [String], ref: String, of link: GitHubSkillLink) async throws -> (String, String) {
        let data = try await fetch(api(["repos", link.owner, link.repository, "commits"] + lookup, query: [URLQueryItem(name: "per_page", value: "1")]), missing: [404, 422]) {
            .refNotFound(ref, words: $0)
        }
        guard let reply = try? JSONDecoder().decode(CommitReply.self, from: data),
              Self.isCommitID(reply.sha, abbreviated: false), Self.isCommitID(reply.commit.tree.sha, abbreviated: false)
        else { throw GitHubSkillFailure.unreadable }
        return (reply.sha, reply.commit.tree.sha)
    }

    private func folderTree(_ path: [String], at commit: String, of link: GitHubSkillLink) async throws -> String {
        let shown = path.joined(separator: "/")
        let data = try await fetch(api(["repos", link.owner, link.repository, "contents"] + path.dropLast(), query: [URLQueryItem(name: "ref", value: commit)])) { _ in .pathNotFound(shown) }
        guard let listing = try? JSONDecoder().decode([ContentItem].self, from: data),
              let entry = listing.first(where: { $0.name == path.last }),
              entry.type == "dir", let sha = entry.sha, Self.isCommitID(sha, abbreviated: false)
        else { throw GitHubSkillFailure.pathNotFound(shown) }
        return sha
    }

    private func entries(of sha: String, in place: GitHubSkillPlace) async throws -> [GitHubTreeEntry] {
        let data = try await fetch(api(["repos", place.owner, place.repository, "git", "trees", sha], query: [URLQueryItem(name: "recursive", value: "1")])) { _ in .pathNotFound(place.path) }
        guard let reply = try? JSONDecoder().decode(TreeReply.self, from: data) else { throw GitHubSkillFailure.unreadable }
        guard !reply.truncated else { throw GitHubSkillFailure.tooManyFiles }
        return reply.tree.compactMap { item in
            guard let path = item.path, let type = item.type, let sha = item.sha else { return nil }
            let kind: GitHubTreeEntry.Kind? = switch (type, item.mode) {
            case ("blob", "120000"): .link
            case ("blob", _): .file
            case ("tree", _): .folder
            case ("commit", _): .submodule
            default: nil
            }
            return kind.map { GitHubTreeEntry(path: path, kind: $0, sha: sha, size: item.size ?? 0) }
        }
    }

    private static func request(host: String, path: [String], query: [URLQueryItem] = []) -> URLRequest {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.percentEncodedPath = "/" + path.map(escape).joined(separator: "/")
        parts.queryItems = query.isEmpty ? nil : query
        return URLRequest(url: parts.url!)
    }

    private func api(_ path: [String], query: [URLQueryItem] = []) -> URLRequest {
        var request = Self.request(host: "api.github.com", path: path, query: query)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    private func raw(_ path: String, sha: String, in place: GitHubSkillPlace) async throws -> Data {
        let words = [place.owner, place.repository, place.commit] + path.split(separator: "/").map(String.init)
        let data = try await fetch(Self.request(host: "raw.githubusercontent.com", path: words)) { _ in .changed(path) }
        guard Self.blobID(of: data) == sha.lowercased() else { throw GitHubSkillFailure.changed(path) }
        return data
    }

    private func fetch(_ request: URLRequest, missing: Set<Int> = [404], notFound: (_ words: String?) -> GitHubSkillFailure) async throws -> Data {
        let (data, response) = try await exchange(request)
        let status = response.statusCode
        if status == 200 {
            return data
        }
        let words = Self.words(in: data)
        if missing.contains(status) {
            throw notFound(words)
        }
        if status == 403 || status == 429 {
            let remaining = response.value(forHTTPHeaderField: "x-ratelimit-remaining")
            let retryAfter = response.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
            if status == 429 || remaining == "0" || retryAfter != nil || words?.lowercased().contains("rate limit") == true {
                let reset = response.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
                throw GitHubSkillFailure.rateLimited(resetsAt: remaining == "0" ? reset : nil, retryAfter: retryAfter, words: words)
            }
        }
        throw GitHubSkillFailure.refused(status: status, words: words)
    }

    private func bounded<Item: Sendable, Result: Sendable>(
        _ items: [Item], _ work: @escaping @Sendable (Item) async throws -> Result, each: (_ done: Int, Result) async throws -> Void,
    ) async throws {
        try await withThrowingTaskGroup(of: Result.self) { group in
            var next = items.makeIterator()
            for _ in 0 ..< Self.concurrentReads {
                guard let item = next.next() else { break }
                group.addTask { try await work(item) }
            }
            var done = 0
            while let result = try await group.next() {
                try Task.checkCancellation()
                done += 1
                try await each(done, result)
                if let item = next.next() {
                    group.addTask { try await work(item) }
                }
            }
        }
    }

    static func words(in data: Data) -> String? {
        if let message = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.message {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(500))
        }
        guard data.count <= 500, let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("{") || trimmed.hasPrefix("<") ? nil : trimmed
    }

    static func blobID(of data: Data) -> String {
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(data.count)\0".utf8))
        hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func isCommitID(_ text: String, abbreviated: Bool) -> Bool {
        let digits = Set("0123456789abcdefABCDEF")
        return (abbreviated ? (7 ... 40).contains(text.count) : text.count == 40) && text.allSatisfy(digits.contains)
    }

    static func escape(_ word: String) -> String {
        word.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? word
    }

    static func join(_ folder: String, _ path: String) -> String {
        folder.isEmpty ? path : path.isEmpty ? folder : folder + "/" + path
    }
}
