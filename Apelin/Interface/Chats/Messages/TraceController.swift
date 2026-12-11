import UIKit

/// Sheet listing each step of an activity summary's trace, updating live as the run progresses.
final class TraceController: TableController {
    let messageID: UUID
    private var message: ChatMessage
    private var shown: [UUID: (step: ChatMessage, row: TraceStep)] = [:]

    private lazy var dataSource = TableDataSource<Int, UUID, TraceStep>(tableView: tableView, identifier: \.id) { table, indexPath, row in
        let cell = table.dequeueReusableCell(withIdentifier: "Step", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.textProperties.numberOfLines = 1
        content.secondaryText = row.subtitle.isEmpty ? nil : row.subtitle
        content.secondaryTextProperties.numberOfLines = 1
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = row.hasDetail ? .disclosureIndicator : .none
        cell.selectionStyle = row.hasDetail ? .default : .none
        return cell
    }

    init(message: ChatMessage) {
        self.message = message
        messageID = message.id
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(message:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Trace")
        navigationItem.backButtonDisplayMode = .minimal
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Step")
        show(message)
    }

    func show(_ message: ChatMessage) {
        self.message = message
        guard isViewLoaded else { return }
        var updated: [UUID: (step: ChatMessage, row: TraceStep)] = [:]
        let rows = TraceStep.messages(of: message).map { step in
            let row = shown[step.id].flatMap { $0.step == step ? $0.row : nil } ?? TraceStep(step)
            updated[step.id] = (step, row)
            return row
        }
        shown = updated
        dataSource.update([(0, rows)], reconfigure: true)
        for case let page as TraceStepController in navigationController?.viewControllers ?? [] {
            if let step = updated[page.stepID]?.step {
                page.show(step)
            }
        }
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        dataSource.value(at: indexPath)?.hasDetail == true
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), row.hasDetail,
              let step = shown[row.id]?.step else { return }
        navigationController?.pushViewController(TraceStepController(step: step, title: row.title), animated: true)
    }
}
