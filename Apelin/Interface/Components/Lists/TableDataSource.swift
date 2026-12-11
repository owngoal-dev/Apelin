import UIKit

@MainActor
final class TableDataSource<Section: Hashable, Item: Hashable, Content: Equatable>: UITableViewDiffableDataSource<Section, Item> {
    private let content: TableContent<Item, Content>
    private let identifier: (Content) -> Item
    private weak var table: FirstFillTableView?
    private let pacing = ListPacing()
    private var generation = 0
    private var sectionText: [Section: SectionText] = [:]
    var headerTitle: ((Section) -> String?)?
    var footerTitle: ((Section) -> String?)?
    var allowsEditing = false

    init(tableView: UITableView, identifier: @escaping (Content) -> Item, cellProvider: @escaping (UITableView, IndexPath, Content) -> UITableViewCell?) {
        let content = TableContent<Item, Content>()
        self.content = content
        self.identifier = identifier
        table = tableView as? FirstFillTableView
        assert(table != nil, "A TableDataSource's table is a FirstFillTableView")
        super.init(tableView: tableView) { table, indexPath, id in
            content.values[id].flatMap { cellProvider(table, indexPath, $0) } ?? UITableViewCell()
        }
        defaultRowAnimation = .automatic
    }

    func value(at indexPath: IndexPath) -> Content? {
        itemIdentifier(for: indexPath).flatMap { content.values[$0] }
    }

    func beginLoad() {
        pacing.beginLoad()
    }

    func resetPacing() {
        pacing.begin()
    }

    func select(_ id: Item?) {
        guard let table, let id, let path = indexPath(for: id) else { return }
        table.selectRow(at: path, animated: false, scrollPosition: .none)
    }

    func update(_ sections: [(Section, [Content])], reconfigure: Bool = false, changedItems: Set<Item> = [], animatingDifferences: Bool? = nil, completion: (() -> Void)? = nil) {
        let previous = snapshot()
        var next = NSDiffableDataSourceSnapshot<Section, Item>()
        var values: [Item: Content] = [:]
        var text: [Section: SectionText] = [:]
        for (section, rows) in sections {
            next.appendSections([section])
            next.appendItems(rows.map(identifier), toSection: section)
            text[section] = SectionText(header: headerTitle?(section), footer: footerTitle?(section))
            for row in rows {
                values[identifier(row)] = row
            }
        }
        guard let table, table.isFilled else {
            fillFirst(next, values: values, text: text, completion: completion)
            return
        }
        let oldItems = Set(previous.itemIdentifiers)
        let changedSections = next.sectionIdentifiers.filter { sectionText[$0] != nil && sectionText[$0] != text[$0] }
        let changedSectionItems = Set(changedSections.flatMap { next.itemIdentifiers(inSection: $0) })
        let changed = next.itemIdentifiers.filter {
            oldItems.contains($0) && !changedSectionItems.contains($0) && (content.values[$0] != values[$0] || changedItems.contains($0))
        }
        let structureChanged = previous.sectionIdentifiers != next.sectionIdentifiers || previous.sectionIdentifiers.contains {
            next.sectionIdentifiers.contains($0) && previous.itemIdentifiers(inSection: $0) != next.itemIdentifiers(inSection: $0)
        }
        guard structureChanged || !changed.isEmpty || !changedSections.isEmpty else { completion?(); return }
        // Keep removed rows readable while UIKit reloads sections (iOS 17 asks for pre-reload cells).
        content.values.merge(values) { _, new in new }
        generation += 1
        let generation = generation
        sectionText = text
        next.reloadSections(changedSections)
        reconfigure ? next.reconfigureItems(changed) : next.reloadItems(changed)
        let animated = animatingDifferences ?? pacing.animatesChange(in: table)
        let selected = (table.indexPathsForSelectedRows ?? []).compactMap { itemIdentifier(for: $0) }
        applyChange(next, to: table, animated: animated) { [weak self, weak table] in
            if let self, self.generation == generation {
                content.values = values
            }
            if let self, let table, (table.indexPathsForSelectedRows ?? []).compactMap({ self.itemIdentifier(for: $0) }).allSatisfy({ selected.contains($0) }) {
                selected.forEach(select)
            }
            completion?()
        }
    }

    private func fillFirst(_ snapshot: NSDiffableDataSourceSnapshot<Section, Item>, values: [Item: Content], text: [Section: SectionText], completion: (() -> Void)?) {
        guard let table else { completion?(); return }
        let content = content
        table.firstFill.schedule({ [weak self] in
            guard let self else { return }
            content.values = values
            sectionText = text
            applySnapshotUsingReloadData(snapshot)
            pacing.begin()
        }, completion: completion, in: table)
    }

    override func tableView(_: UITableView, canEditRowAt _: IndexPath) -> Bool {
        allowsEditing
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        sectionIdentifier(for: section).flatMap { sectionText[$0]?.header }
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        sectionIdentifier(for: section).flatMap { sectionText[$0]?.footer }
    }
}

private final class TableContent<Item: Hashable, Content> {
    var values: [Item: Content] = [:]
}

private struct SectionText: Equatable {
    let header: String?
    let footer: String?
}
