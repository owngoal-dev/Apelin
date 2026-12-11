import ApelinCore
import ApelinProtocol
import Then
import UIKit

final class EnvironmentTaskController: FormTableController {
    @objc dynamic var onFinish: (() -> Void)?

    private let handle: TaskHandle
    private let runningTitle, doneTitle: String
    private let showsDownload, showsStatusSummary: Bool
    private var progress: EnvironmentTaskProgress
    private var follower: Task<Void, Never>?
    @objc private dynamic var cancelRequested = false
    @objc private dynamic var barShowsFinished = false
    @objc private dynamic var stageCells: [TaskStepCell] = []
    private var logLines: [String] = []
    @objc private dynamic var lastLogKey: String?
    @objc private dynamic weak var logPage: TaskLogController?

    private static let logTime = DateFormatter().then { $0.dateFormat = "HH:mm:ss" }

    @objc private dynamic lazy var spinnerBarItem = UIBarButtonItem.spinner(label: String(localized: "In Progress"))
    @objc private dynamic lazy var doneBarItem = UIBarButtonItem.icon(systemName: "checkmark", label: String(localized: "Done")) { [weak self] in self?.dismissOrPop() }.then { $0.style = .done }
    @objc private dynamic lazy var backgroundBarItem = UIBarButtonItem.text(String(localized: "Continue in Background")) { [weak self] in self?.dismissOrPop() }
    @objc private dynamic lazy var menuBarItem: UIBarButtonItem = .deferredMoreMenu { [weak self] in self?.menuElements() ?? [] }

    init(handle: TaskHandle, work: EnvironmentTaskProgress.Work, title: String, doneTitle: String) {
        self.handle = handle
        runningTitle = title
        self.doneTitle = doneTitle
        showsDownload = work.includesDownload
        showsStatusSummary = work != .toolchainSetup && work != .transferImport(.toolchain)
        progress = EnvironmentTaskProgress(work: work)
        super.init()
        self.title = title
    }

    deinit { follower?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        tableView.allowsSelection = false
        logLines = ["Task ID: \(handle.taskID.rawValue)"]
        render()
        follower = Task { [weak self, handle] in
            await TaskRunner.followEvents(of: handle, onEvent: { [weak self] in self?.receive($0) }, onLost: { [weak self] in self?.lose($0) })
        }
    }

    private func receive(_ event: TaskEvent) {
        let wasFinished = progress.isFinished
        log(event)
        progress.apply(event)
        render()
        if progress.isFinished, !wasFinished {
            finished()
        }
    }

    private func log(_ event: TaskEvent) {
        var line = Self.logTime.string(from: event.time) + "  " + event.kind
        if let payload = event.payload,
           let data = try? JSONEncoder().then({ $0.outputFormatting = [.sortedKeys, .withoutEscapingSlashes] }).encode(payload),
           let text = String(data: data, encoding: .utf8)
        {
            line += "  " + text
        }
        let key = event.kind == "progress"
            ? "progress \(event.payload?["stage"]?.stringValue ?? "") \(event.payload?["phase"]?.stringValue ?? "")"
            : nil
        if let key, key == lastLogKey, !logLines.isEmpty {
            logLines[logLines.count - 1] = line
        } else {
            logLines.append(line)
        }
        lastLogKey = key
        logPage?.update(logLines)
    }

    @objc private dynamic func lose(_ error: Error) {
        guard !progress.isFinished else { return }
        progress.lost(error.readableMessage)
        render()
        finished()
    }

    @objc private dynamic func finished() {
        onFinish?()
        onFinish = nil
        UIAccessibility.post(notification: .announcement, argument: progress.state == .succeeded ? doneTitle : statusTitle)
    }

    @objc private dynamic var statusTitle: String {
        switch progress.state {
        case .queued: String(localized: "Waiting")
        case .running: String(localized: "In Progress")
        case .waitingForApproval: String(localized: "Waiting for Approval")
        case .succeeded: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Stopped")
        case .interrupted: String(localized: "Interrupted")
        }
    }

    @objc private dynamic func render() {
        let finished = progress.isFinished
        title = runningTitle
        if navigationItem.rightBarButtonItems == nil || barShowsFinished != finished {
            barShowsFinished = finished
            let running = navigationController?.viewControllers.first === self ? backgroundBarItem : spinnerBarItem
            navigationItem.rightBarButtonItems = finished
                ? (progress.state == .succeeded ? [doneBarItem, menuBarItem] : [menuBarItem])
                : [running, menuBarItem]
        }

        let stages = progress.stages
        let structureChanged = stageCells.map(\.stage) != stages
        let existing = Dictionary(uniqueKeysWithValues: stageCells.map { ($0.stage, $0) })
        stageCells = stages.map { existing[$0] ?? TaskStepCell(stage: $0) }
        for cell in stageCells {
            let state = progress.state(of: cell.stage)
            cell.show(state, status: TaskStepCell.statusText(for: state, finished: finished, cancelled: progress.state == .cancelled), animated: !structureChanged && !UIAccessibility.isReduceMotionEnabled)
        }

        var sections: [FormSection] = []
        if showsStatusSummary {
            sections.append(FormSection("summary", rows: [.value("status", title: String(localized: "Status"), detail: statusTitle)]))
        }
        if showsDownload {
            let amount: String = progress.downloadedBytes.map { bytes in
                let done = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                return progress.downloadTotalBytes.map { String(localized: "\(done) of \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))") } ?? done
            } ?? "—"
            let speed = (!finished && progress.isDownloading ? progress.bytesPerSecond : nil).map {
                String(localized: "\(ByteCountFormatter.string(fromByteCount: Int64(max(0, $0)), countStyle: .file))/s")
            } ?? "—"
            sections.append(FormSection("transfer", header: showsStatusSummary ? String(localized: "Download") : nil, rows: [
                .value("downloaded", title: String(localized: "Downloaded"), detail: amount),
                .value("speed", title: String(localized: "Speed"), detail: speed),
            ]))
        }
        sections.append(FormSection("stages", header: String(localized: "Steps"), rows: stageCells.map { .view("stage:" + $0.stage, cell: $0) }))
        if finished, progress.state != .succeeded {
            sections.append(FormSection("outcome", rows: [
                .outcome(title: statusTitle, detail: progress.outcomeMessage, cancelled: progress.state == .cancelled),
            ]))
        }
        if !progress.warnings.isEmpty {
            var counts: [String: Int] = [:]
            sections.append(FormSection("warnings", header: String(localized: "Warnings"), rows: progress.warnings.map { warning in
                let text = EnvironmentTaskProgress.readableDetail(warning)
                let index = counts[text, default: 0]
                counts[text] = index + 1
                return .value("warning:\(index):" + text, title: text, style: .plain, systemImage: "exclamationmark.triangle", tint: .systemOrange, textFont: .preferredFont(forTextStyle: .body))
            }))
        }
        apply(sections, animatingDifferences: false)
    }

    @objc private dynamic func menuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = [
            UIAction(title: String(localized: "View Full Log"), image: UIImage(systemName: "text.alignleft")) { [weak self] _ in
                guard let self else { return }
                let page = TaskLogController(lines: logLines)
                logPage = page
                navigationController?.pushViewController(page, animated: true)
            },
        ]
        if !progress.isFinished {
            elements.append(UIMenu(options: .displayInline, children: [UIAction(
                title: String(localized: "Stop"), image: UIImage(systemName: "stop.circle"),
                attributes: cancelRequested ? [.destructive, .disabled] : .destructive,
            ) { [weak self] _ in self?.confirmStop() }]))
        }
        return elements
    }

    @objc private dynamic func confirmStop() {
        presentConfirmation(
            title: "Stop This Task?", message: "Progress so far is discarded. Starting again begins from scratch.",
            confirmTitle: "Stop", destructive: true,
        ) { [weak self] in
            guard let self else { return }
            cancelRequested = true
            Task { [weak self, handle] in
                do { try await ApelinService.app.environmentCancel(taskID: handle.taskID) } catch {
                    guard let self else { return }
                    cancelRequested = false
                    presentNotice(title: "Unable to Stop", message: error.readableMessage)
                }
            }
        }
    }
}

final class TaskStepCell: UITableViewCell {
    let stage: String
    private let ring = ProgressRing()

    init(stage: String) {
        self.stage = stage
        super.init(style: .default, reuseIdentifier: nil)
        ring.frame = CGRect(origin: .zero, size: ring.intrinsicContentSize)
        accessoryView = ring
        selectionStyle = .none
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(stage:)")
    }

    static func statusText(for state: EnvironmentTaskProgress.StageState, finished: Bool, cancelled: Bool) -> String {
        switch state {
        case .pending: finished ? String(localized: "Not Started") : String(localized: "Waiting")
        case .skipped: String(localized: "Skipped")
        case .done: String(localized: "Completed")
        case .failed: cancelled ? String(localized: "Stopped") : String(localized: "Failed")
        case .running: String(localized: "In Progress")
        }
    }

    func show(_ state: EnvironmentTaskProgress.StageState, status: String, animated: Bool, title: String? = nil) {
        var content = UIListContentConfiguration.cell()
        content.text = title ?? EnvironmentTaskProgress.title(of: stage)
        content.textProperties.color = state == .pending || state == .skipped ? .secondaryLabel : .label
        content.textProperties.numberOfLines = 1
        contentConfiguration = content
        let appearance: ProgressRing.Appearance = switch state {
        case .pending: .waiting
        case .skipped: .skipped
        case let .running(fraction):
            { ring.tintColor = .tintColor; return fraction.map { .progress($0) } ?? .working(0) }()
        case .done:
            { ring.tintColor = .systemGreen; return .glyph("checkmark.circle.fill") }()
        case .failed:
            { ring.tintColor = .systemRed; return .glyph("info.circle.fill") }()
        }
        ring.set(appearance, animated: animated)
        accessibilityLabel = content.text
        accessibilityValue = status
    }
}

extension FormRow {
    static func outcome(title: String, detail: String, cancelled: Bool) -> FormRow {
        .value(
            "outcome", title: title, detail: EnvironmentTaskProgress.readableDetail(detail), style: .stacked,
            systemImage: cancelled ? "stop.circle.fill" : "exclamationmark.triangle.fill",
            tint: cancelled ? .secondaryLabel : .systemRed, detailColor: .secondaryLabel, textLines: 0, detailLines: 0,
        )
    }
}
