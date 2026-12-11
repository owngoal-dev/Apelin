import ApelinProtocol
import Foundation

struct GitHubSkillLink: Equatable, Sendable {
    enum Target: Equatable, Sendable { case repository, folder, skillFile }
    enum Namespace: String, Equatable, Sendable { case heads, tags }

    static let skillFileName = "SKILL.md"
    let owner, repository: String
    let target: Target
    let words: [String]
    let namespace: Namespace?

    var fullName: String {
        owner + "/" + repository
    }

    static func parse(_ text: String) -> GitHubSkillLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 4096, !trimmed.contains(where: \.isWhitespace),
              let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), var words = Self.words(parts.percentEncodedPath),
              words.count >= 2
        else { return nil }
        let owner = words.removeFirst()
        var repository = words.removeFirst()
        let isWeb = host == "github.com" || host == "www.github.com"
        if isWeb, words.isEmpty, repository.lowercased().hasSuffix(".git") {
            repository.removeLast(4)
        }
        guard GitHubName.isLogin(owner), GitHubName.isRepository(repository) else { return nil }
        if isWeb {
            guard let kind = words.first else { return GitHubSkillLink(owner: owner, repository: repository, target: .repository, words: [], namespace: nil) }
            words.removeFirst()
            switch kind {
            case "tree" where !words.isEmpty: return GitHubSkillLink(owner: owner, repository: repository, target: .folder, words: words, namespace: nil)
            case "blob" where words.count >= 2 && words.last == skillFileName: return GitHubSkillLink(owner: owner, repository: repository, target: .skillFile, words: words, namespace: nil)
            default: return nil
            }
        }
        guard host == "raw.githubusercontent.com", words.count >= 2, words.last == skillFileName else { return nil }
        var namespace: Namespace?
        if words.count >= 4, words[0] == "refs", let named = Namespace(rawValue: words[1]) {
            namespace = named
            words.removeFirst(2)
        }
        return GitHubSkillLink(owner: owner, repository: repository, target: .skillFile, words: words, namespace: namespace)
    }

    private static func words(_ path: String) -> [String]? {
        var raw = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard raw.first == "" else { return nil }
        raw.removeFirst()
        if raw.last == "" {
            raw.removeLast()
        }
        var words: [String] = []
        for word in raw {
            guard !word.isEmpty, let decoded = word.removingPercentEncoding, !decoded.isEmpty,
                  !decoded.contains("/"), !decoded.contains("\0"), decoded != ".", decoded != ".."
            else { return nil }
            words.append(decoded)
        }
        return words
    }
}
