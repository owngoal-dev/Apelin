import Foundation

enum RepositoryImportPlan {
    struct Request: Equatable {
        let address: String
        let branch: String?

        func isSame(as other: Request) -> Bool {
            branch == other.branch && RepositoryImportPlan.comparable(address) == RepositoryImportPlan.comparable(other.address)
        }
    }

    enum Arrival: Equatable { case start, showCurrent, busy }

    static let maximumSuggestionLength = 200

    static func arrival(of request: Request, current: Request?) -> Arrival {
        guard let current else { return .start }
        return current.isSame(as: request) ? .showCurrent : .busy
    }

    static func comparable(_ address: String) -> String? {
        guard let parts = URLComponents(string: address), let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        var path = parts.path.lowercased()
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.hasSuffix(".git") {
            path.removeLast(4)
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        let port = parts.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
        return host + port + path
    }

    static func suggestedName(for address: String, taken: [String]) -> String {
        let parts = URLComponents(string: address)
        let components = (parts?.path ?? "").split(separator: "/").map(String.init)
        let base = (components.reversed() + [parts?.host ?? ""]).lazy.map(cleaned).first { !$0.isEmpty } ?? "Repository"
        let occupied = Set(taken.map { $0.lowercased() })
        var name = base
        var number = 2
        while occupied.contains(name.lowercased()), number < 10000 {
            name = "\(base) \(number)"
            number += 1
        }
        return name
    }

    private static func cleaned(_ component: String) -> String {
        var name = component.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".git") {
            name.removeLast(4)
        }
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        while name.utf8.count > maximumSuggestionLength {
            name.removeLast()
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func origin(inGitConfig text: String) -> String? {
        var inOrigin = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let header = line.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "")
                inOrigin = header.lowercased().hasPrefix("[remote") && header.dropFirst(7) == "\"origin\"]"
                continue
            }
            guard inOrigin else { continue }
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "url" else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            return value.isEmpty ? nil : value
        }
        return nil
    }
}
