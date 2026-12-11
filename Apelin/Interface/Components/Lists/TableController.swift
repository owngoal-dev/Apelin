import UIKit

extension UIListContentConfiguration {
    static func stackedValueCell() -> Self {
        var content = valueCell()
        content.prefersSideBySideTextAndSecondaryText = false
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .body)
        content.secondaryTextProperties.color = .secondaryLabel
        return content
    }

    static func explanatoryCell() -> Self {
        var content = stackedValueCell()
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .callout)
        return content
    }
}

class TableController: UITableViewController {
    private let tableStyle: UITableView.Style

    override init(style: UITableView.Style) {
        tableStyle = style
        super.init(style: style)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:)")
    }

    override func loadView() {
        let table = FirstFillTableView(frame: .zero, style: tableStyle)
        table.dataSource = self
        table.delegate = self
        tableView = table
    }
}

final class TableFootnoteView: UIView {
    @objc dynamic func fit(in _: UITableView) {}
}
