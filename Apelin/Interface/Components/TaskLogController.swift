import SnapKit
import Then
import UIKit

final class TaskLogController: TableController {
    private struct LogLine: Equatable {
        let index: Int
        let text: String
    }

    @objc private dynamic var lines: [String]
    @objc private dynamic var refreshPending = false

    private lazy var dataSource = TableDataSource<Int, Int, LogLine>(tableView: tableView, identifier: \.index) { table, indexPath, line in
        let cell = table.dequeueReusableCell(withIdentifier: TaskLogCell.reuseIdentifier, for: indexPath)
        (cell as? TaskLogCell)?.configure(number: line.index + 1, message: line.text)
        return cell
    }

    init(lines: [String]) {
        self.lines = lines
        super.init(style: .plain)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(lines:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Full Log")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .action, primaryAction: UIAction { [weak self] _ in self?.share() })
            .then { $0.accessibilityLabel = String(localized: "Share Log") }
        tableView.backgroundColor = .pageBackground
        tableView.separatorStyle = .none
        tableView.allowsSelection = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 28
        tableView.contentInset = UIEdgeInsets(top: 12, left: 0, bottom: 20, right: 0)
        tableView.register(TaskLogCell.self, forCellReuseIdentifier: TaskLogCell.reuseIdentifier)
        apply()
    }

    @objc dynamic func update(_ lines: [String]) {
        self.lines = lines
        guard isViewLoaded, !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.refreshPending = false
            self?.apply()
        }
    }

    @objc private dynamic func share() {
        let share = UIActivityViewController(activityItems: [lines.joined(separator: "\n")], applicationActivities: nil)
        share.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
        present(share, animated: true)
    }

    @objc private dynamic func apply() {
        let lastVisible = dataSource.snapshot().itemIdentifiers.last.map { tableView.indexPathsForVisibleRows?.contains(IndexPath(row: $0, section: 0)) == true } ?? true
        let follow = lastVisible && !tableView.isTracking && !tableView.isDecelerating
        let wasFilled = (tableView as? FirstFillTableView)?.isFilled == true
        let rows = lines.enumerated().map { LogLine(index: $0.offset, text: $0.element) }
        dataSource.update([(0, rows)], reconfigure: true) { [weak self] in
            guard let self, follow, !tableView.isTracking, !tableView.isDecelerating,
                  let last = rows.last?.index, let path = dataSource.indexPath(for: last) else { return }
            tableView.scrollToRow(at: path, at: .bottom, animated: wasFilled && !UIAccessibility.isReduceMotionEnabled)
        }
    }
}

private final class TaskLogCell: UITableViewCell {
    static let reuseIdentifier = "log"

    private let numberLabel = UILabel()
    private let messageLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .pageBackground
        selectionStyle = .none
        isAccessibilityElement = true
        numberLabel.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .regular)
        numberLabel.textColor = .secondaryLabel
        numberLabel.textAlignment = .right
        messageLabel.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
        messageLabel.textColor = .label
        messageLabel.numberOfLines = 0
        [numberLabel, messageLabel].forEach(contentView.addSubview)
        numberLabel.snp.makeConstraints { $0.leading.equalToSuperview().inset(12); $0.width.equalTo(32); $0.firstBaseline.equalTo(messageLabel) }
        messageLabel.snp.makeConstraints { $0.leading.equalTo(numberLabel.snp.trailing).offset(12); $0.trailing.equalToSuperview().inset(20); $0.top.bottom.equalToSuperview().inset(5) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    @objc dynamic func configure(number: Int, message: String) {
        numberLabel.text = String(number)
        messageLabel.text = message
        accessibilityLabel = message
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        numberLabel.textAlignment = laysOutRightToLeft ? .left : .right
    }
}
