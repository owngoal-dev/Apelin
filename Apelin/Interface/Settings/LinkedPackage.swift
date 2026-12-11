import Foundation

enum LinkedPackage {
    static let kwwkVersion: String? = Bundle.main.url(forResource: "Licenses", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { version(of: "kwwk", in: $0) }

    static func version(of name: String, in list: Data) -> String? {
        struct Entry: Decodable { let name: String; let version: String? }
        // persisted-read: the bundle's own list, never written back
        guard let entries = try? JSONDecoder().decode([Entry].self, from: list),
              let version = entries.first(where: { $0.name == name })?.version,
              version.range(of: #"^[0-9]+(\.[0-9]+)+$"#, options: .regularExpression) != nil
        else { return nil }
        return version
    }
}
