import UIKit

private protocol FirstFillList: UIScrollView {
    var firstFill: FirstFill { get }
}

/// Defers a diffable list's first snapshot until the list is in a window with non-zero width.
@MainActor
final class FirstFill {
    @objc private dynamic var apply: (() -> Void)?
    private var completions: [() -> Void] = []
    @objc private(set) dynamic var isDone = false

    @objc dynamic func schedule(_ apply: @escaping () -> Void, completion: (() -> Void)?, in list: UIScrollView) {
        self.apply = apply
        if let completion {
            completions.append(completion)
        }
        list.setNeedsLayout()
        if list.window != nil, list.bounds.width > 0 {
            UIView.performWithoutAnimation { list.layoutIfNeeded() }
        }
    }

    @objc dynamic func layout(_ list: UIScrollView, _ layout: () -> Void) {
        guard let apply, list.window != nil, list.bounds.width > 0 else { layout(); return }
        self.apply = nil
        isDone = true
        let pending = completions
        completions = []
        UIView.performWithoutAnimation { apply(); layout(); pending.forEach { $0() } }
    }

    @objc dynamic func moved(_ list: UIScrollView) {
        if apply != nil {
            list.setNeedsLayout()
        }
    }

    @objc dynamic static func applyFirst(to list: UIScrollView, reload: @escaping () -> Void, completion: (() -> Void)?) {
        guard let firstFill = (list as? FirstFillList)?.firstFill else {
            assertionFailure("A diffable list must be a FirstFillTableView or FirstFillCollectionView")
            reload()
            completion?()
            return
        }
        firstFill.schedule(reload, completion: completion, in: list)
    }
}

final class FirstFillTableView: UITableView, FirstFillList {
    let firstFill = FirstFill()
    @objc dynamic var isFilled: Bool {
        firstFill.isDone
    }

    override func layoutSubviews() {
        firstFill.layout(self) { super.layoutSubviews() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        firstFill.moved(self)
    }
}

final class FirstFillCollectionView: UICollectionView, FirstFillList {
    let firstFill = FirstFill()
    @objc dynamic var isFilled: Bool {
        firstFill.isDone
    }

    override func layoutSubviews() {
        firstFill.layout(self) { super.layoutSubviews() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        firstFill.moved(self)
    }
}

extension UITableViewDiffableDataSource {
    func applyFirst(_ snapshot: NSDiffableDataSourceSnapshot<SectionIdentifierType, ItemIdentifierType>, to tableView: UITableView, completion: (() -> Void)? = nil) {
        FirstFill.applyFirst(to: tableView, reload: { [weak self] in self?.applySnapshotUsingReloadData(snapshot) }, completion: completion)
    }

    func applyChange(_ snapshot: NSDiffableDataSourceSnapshot<SectionIdentifierType, ItemIdentifierType>, to tableView: UITableView, animated: Bool, completion: (() -> Void)? = nil) {
        guard !animated else { apply(snapshot, animatingDifferences: true, completion: completion); return }
        UIView.performWithoutAnimation { apply(snapshot, animatingDifferences: false); tableView.layoutIfNeeded() }
        completion?()
    }
}

extension UICollectionViewDiffableDataSource {
    func applyChange(_ snapshot: NSDiffableDataSourceSnapshot<SectionIdentifierType, ItemIdentifierType>, to collectionView: UICollectionView) {
        UIView.performWithoutAnimation { apply(snapshot, animatingDifferences: false); collectionView.layoutIfNeeded() }
    }

    func applyFirst(_ snapshot: NSDiffableDataSourceSnapshot<SectionIdentifierType, ItemIdentifierType>, to collectionView: UICollectionView, completion: (() -> Void)? = nil) {
        FirstFill.applyFirst(to: collectionView, reload: { [weak self] in self?.applySnapshotUsingReloadData(snapshot) }, completion: completion)
    }
}
