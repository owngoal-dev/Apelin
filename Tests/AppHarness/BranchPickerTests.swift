import CoreGraphics
import Foundation

// MARK: - BranchMenuTree

func runBranchMenuTreeTests() {
    func branch(_ name: String, _ title: String? = nil) -> BranchMenuTree {
        .branch(name: name, title: title ?? name)
    }
    require(BranchMenuTree.items(for: []) == [])
    let few = ["main", "feature/b", "feature/a", "v10", "v9"]
    require(BranchMenuTree.items(for: few) == [branch("feature/a"), branch("feature/b"), branch("main"), branch("v9"), branch("v10")], "a short list stays flat")

    let loose = (1 ... 8).map { "topic\($0)" }
    let long = loose + ["fix/one", "fix/two/deep", "feature/only", "/odd"]
    require(BranchMenuTree.items(for: long) == [
        branch("/odd"), branch("feature/only"), .folder(title: "fix/", items: [branch("fix/one", "one"), branch("fix/two/deep", "two/deep")]),
    ] + loose.map { branch($0) }, "\(BranchMenuTree.items(for: long))")

    // Folders open again inside while they are long, and every branch is somewhere, under its whole name.
    let many = (1 ... 30).map { "user/\($0 % 2 == 0 ? "ann" : "bo")/b\($0)" }
    guard case let .folder(title, people)? = BranchMenuTree.items(for: many).first else { return require(false, "no folder") }
    require(title == "user/" && people.count == 2)
    func names(_ items: [BranchMenuTree]) -> [String] {
        items.flatMap { item in
            switch item {
            case let .branch(name, _): [name]
            case let .folder(_, items): names(items)
            }
        }
    }
    require(names(people).sorted() == many.sorted())
    print("ok: BranchMenuTree")
}

// MARK: - ComposerBarWidths

func runComposerBarWidthsTests() {
    typealias Item = ComposerBarWidths.Item
    let phone: CGFloat = 355, spacing: CGFloat = 10
    func name(_ width: CGFloat) -> Item {
        Item(full: width, icon: 32, isName: true)
    }
    func title(_ width: CGFloat) -> Item {
        Item(full: width, icon: 32)
    }
    func fit(_ items: [Item], yielding: [Int], in width: CGFloat = phone) -> [CGFloat] {
        let widths = ComposerBarWidths.fit(items, yielding: yielding, spacing: spacing, in: width)
        require(widths.reduce(0, +) + spacing * CGFloat(items.count - 1) <= width + 0.01, "\(widths) overflow \(width)")
        require(zip(widths, items).allSatisfy { $0 >= $1.icon && $0 <= $1.full }, "\(widths)")
        return widths
    }
    require(fit([name(120), name(75)], yielding: [1]) == [120, 75], "whole names where there is room")
    require(fit([name(300), name(75)], yielding: [1]) == [270, 75], "the short name stays whole")
    require(fit([name(300), name(280)], yielding: [1]) == [172.5, 172.5])

    // Model, effort, tier, branch and Stop: titles go before a name is cut past reading.
    let all = [name(180), title(72), title(104), name(200), title(72)]
    require(fit(all, yielding: [4, 2, 1, 3]) == [89.5, 72, 32, 89.5, 32])
    // The longest titles of any language still leave every button on the smallest phones.
    let longest = [name(320), title(160), title(150), name(400), title(110)]
    for width in stride(from: CGFloat(300), through: 730, by: 5) {
        let widths = fit(longest, yielding: [4, 2, 1, 3], in: width)
        require(widths[0] >= ComposerBarWidths.shortestName, "\(widths)")
    }
    require(ComposerBarWidths.fit([], yielding: [], spacing: spacing, in: phone).isEmpty)
    print("ok: ComposerBarWidths")
}
