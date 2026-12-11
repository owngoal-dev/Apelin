import Foundation

enum WebAddress {
    private static let allowedCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'()*+,-./:;=?@[]_~",
    )

    static func url(from typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let scheme = text.range(of: "://").map { text[..<$0.lowerBound].lowercased() }
        if let scheme, scheme != "http", scheme != "https" {
            return nil
        }
        let address = scheme == nil ? "https://" + text.drop { $0 == "/" } : text
        let encoded = address.addingPercentEncoding(withAllowedCharacters: allowedCharacters) ?? address
        guard let url = URL(string: address) ?? URL(string: encoded),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              scheme != nil || host.contains(".") || host.contains(":") || host == "localhost"
        else { return nil }
        return url
    }
}
