import Foundation

/// Deep links under `apelin://` (`conversation`, `project`, `chat`, `import`, or bare app launch).
enum ApelinLink: Hashable, Sendable {
    case app, conversation(String), project(String), chat(prompt: String)
    case importRepository(url: String, branch: String?), invalidImport, unknown

    static let scheme = "apelin"
    static let maximumPromptLength = 32768, maximumAddressLength = 2048, maximumBranchLength = 255

    var isImport: Bool {
        switch self {
        case .importRepository, .invalidImport: true
        default: false
        }
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        var components = url.pathComponents.filter { $0 != "/" }
        if let host = url.host, !host.isEmpty {
            components.insert(host, at: 0)
        }
        switch (components.count, components.first?.lowercased()) {
        case (0, _): self = .app
        case (1, "chat"):
            let prompt = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "prompt" }?.value ?? ""
            self = Self.isPrompt(prompt) ? .chat(prompt: prompt) : .unknown
        case (1, "import"):
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let bad = (parts?.percentEncodedQueryItems ?? []).contains {
                ["url", "branch"].contains($0.name) && !($0.value ?? "").isEmpty && $0.value?.removingPercentEncoding == nil
            }
            self = bad ? .invalidImport : Self.repositoryImport(parts?.queryItems ?? [])
        case (2, "conversation") where Self.isIdentifier(components[1]): self = .conversation(components[1])
        case (2, "project") where Self.isIdentifier(components[1]): self = .project(components[1])
        default: self = .unknown
        }
    }

    var url: URL {
        let query: (String) -> String = { Self.escaped($0, removing: "&=+#%") }
        let segment: (String) -> String = { Self.escaped($0, allowed: .urlPathAllowed, removing: "/;?#%") }
        let path = switch self {
        case .app, .unknown: ""
        case let .conversation(id): "conversation/" + segment(id)
        case let .project(id): "project/" + segment(id)
        case let .chat(prompt): prompt.isEmpty ? "chat" : "chat?prompt=" + query(prompt)
        case let .importRepository(address, branch): "import?url=" + query(address) + (branch.map { "&branch=" + query($0) } ?? "")
        case .invalidImport: "import"
        }
        return URL(string: Self.scheme + "://" + path) ?? URL(fileURLWithPath: "/")
    }

    private static func isIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value != "." && value != ".."
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "/" }
    }

    private static func isPrompt(_ value: String) -> Bool {
        value.utf8.count <= maximumPromptLength
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && !["\n", "\r", "\t"].contains($0) }
    }

    private static func repositoryImport(_ items: [URLQueryItem]) -> ApelinLink {
        let urls = items.filter { $0.name == "url" }, branches = items.filter { $0.name == "branch" }
        let branch = branches.first?.value.flatMap { $0.isEmpty ? nil : $0 }
        guard urls.count == 1, branches.count <= 1, let address = urls[0].value, isRepositoryAddress(address),
              branch.map(isBranchName) ?? true
        else { return .invalidImport }
        return .importRepository(url: address, branch: branch)
    }

    private static let addressCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/[]@!$&'()*+,;=%")
    private static let hostCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
    private static let branchForbidden = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        .union(CharacterSet(charactersIn: "~^:?*[\\\u{2800}\u{3164}\u{115F}\u{1160}\u{FFA0}"))

    static func isRepositoryAddress(_ address: String) -> Bool {
        guard address.hasPrefix("https://"), address.utf8.count <= maximumAddressLength,
              address.unicodeScalars.allSatisfy(addressCharacters.contains),
              hasWellFormedEscapes(address),
              let authority = address.dropFirst("https://".count).split(separator: "/", omittingEmptySubsequences: false).first,
              !authority.contains("%"),
              let parts = URLComponents(string: address), parts.scheme == "https",
              let host = parts.host, isPublicHostName(host),
              parts.port.map({ (1 ... 65535).contains($0) }) ?? !authority.hasSuffix(":"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return false }
        let names = parts.path.split(separator: "/")
        return !names.isEmpty && !names.contains { $0 == "." || $0 == ".." }
            && !parts.path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func isPublicHostName(_ host: String) -> Bool {
        let lowered = host.lowercased()
        let name = lowered.hasSuffix(".") ? String(lowered.dropLast()) : lowered
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, name.utf8.count <= 253,
              labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") && $0.unicodeScalars.allSatisfy(hostCharacters.contains) }),
              !labels.allSatisfy({ $0.allSatisfy(\.isNumber) || $0.hasPrefix("0x") })
        else { return false }
        let local = ["local", "lan", "internal", "localhost", "localdomain", "intranet", "home.arpa", "corp", "test", "invalid"]
        return !local.contains { name == $0 || name.hasSuffix("." + $0) }
    }

    static func isBranchName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maximumBranchLength,
              !name.hasPrefix("-"), name != "HEAD", name != "@",
              !name.hasPrefix("/"), !name.hasSuffix("/"), !name.hasSuffix("."),
              !name.contains("//"), !name.contains(".."), !name.contains("@{"),
              !name.unicodeScalars.contains(where: branchForbidden.contains),
              !name.unicodeScalars.contains(where: {
                  $0.properties.isDefaultIgnorableCodePoint || $0.properties.isNoncharacterCodePoint
                      || [.format, .privateUse, .unassigned, .surrogate].contains($0.properties.generalCategory)
              })
        else { return false }
        return !name.split(separator: "/").contains { $0.hasPrefix(".") || $0.hasSuffix(".lock") }
    }

    private static func hasWellFormedEscapes(_ text: String) -> Bool {
        text.utf8.split(separator: UInt8(ascii: "%"), omittingEmptySubsequences: false).dropFirst().allSatisfy {
            $0.count >= 2 && $0.prefix(2).allSatisfy { Character(Unicode.Scalar($0)).isHexDigit }
        }
    }

    private static func escaped(_ value: String, allowed base: CharacterSet = .urlQueryAllowed, removing: String) -> String {
        var allowed = base
        allowed.remove(charactersIn: removing)
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
