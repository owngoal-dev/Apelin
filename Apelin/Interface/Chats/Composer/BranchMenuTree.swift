import Foundation

/// The branches of a list as the composer's menu nests them.
enum BranchMenuTree: Equatable {
    case branch(name: String, title: String)
    case folder(title: String, items: [BranchMenuTree])

    /// A list up to this long is shown whole.
    static let longestFlatList = 10

    /// Longer lists gather the branches that share a `prefix/`, and do so again inside when that is long too.
    static func items(for names: [String]) -> [BranchMenuTree] {
        items(for: names.map { ($0, $0[...]) })
    }

    private static func items(for branches: [(name: String, title: Substring)]) -> [BranchMenuTree] {
        let sorted = branches.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        guard sorted.count > longestFlatList else { return sorted.map { .branch(name: $0.name, title: String($0.title)) } }
        let folders = Dictionary(grouping: sorted) { prefix(of: $0.title) }
        var opened: Set<Substring> = []
        return sorted.compactMap { branch in
            guard let prefix = prefix(of: branch.title), let members = folders[prefix], members.count > 1 else {
                return .branch(name: branch.name, title: String(branch.title))
            }
            guard opened.insert(prefix).inserted else { return nil }
            return .folder(title: String(prefix), items: items(for: members.map { ($0.name, $0.title.dropFirst(prefix.count)) }))
        }
    }

    private static func prefix(of title: Substring) -> Substring? {
        title.firstIndex(of: "/").map { title[...$0] }
    }
}
