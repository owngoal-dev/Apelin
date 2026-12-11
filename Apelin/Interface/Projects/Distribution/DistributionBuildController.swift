import ApelinCore
import ApelinProtocol
import Then
import UIKit

@MainActor
final class DistributionBuildController: FormTableController {
    private enum Stage: Int {
        case preparing, compiling, running, packaging, verifying, readyToDistribute

        static func stages(for method: ProjectBuildMethod) -> [Stage] {
            method == .script ? [.preparing, .running, .verifying, .readyToDistribute] : [.preparing, .compiling, .packaging, .verifying, .readyToDistribute]
        }

        var title: String {
            switch self {
            case .preparing: String(localized: "Preparing")
            case .compiling: String(localized: "Compiling")
            case .running: String(localized: "Running Build Script")
            case .packaging: String(localized: "Packaging")
            case .verifying: String(localized: "Verifying Package")
            case .readyToDistribute: String(localized: "Ready to Distribute")
            }
        }

        init(event: String) {
            self = switch event {
            case "check": .preparing
            case "script": .running
            case "package": .packaging
            case "verify": .verifying
            default: .compiling
            }
        }
    }

    private enum BuildPhase {
        case running, succeeded(BuildArtifact), ended(TaskState, String)

        var artifact: BuildArtifact? {
            if case let .succeeded(a) = self {
                a
            } else {
                nil
            }
        }

        var isRunning: Bool {
            if case .running = self {
                true
            } else {
                false
            }
        }
    }

    private let projectName: String
    private let target: BuildBootstrap
    private let method: ProjectBuildMethod
    private var stage = Stage.preparing
    private var phase: BuildPhase = .running
    private var findings: [ProjectDiagnostic] = []
    private var work: Task<Void, Never>?
    private lazy var stepCells = Dictionary(uniqueKeysWithValues: Stage.stages(for: method).map { ($0, TaskStepCell(stage: String($0.rawValue))) })
    private var logLines: [String] = []
    @objc private dynamic weak var logPage: TaskLogController?

    @objc private dynamic var isPreparingPackage = false {
        didSet { distributeButton.isEnabled = !isPreparingPackage }
    }

    @objc private dynamic lazy var distributeButton: UIBarButtonItem = .init(
        title: String(localized: "Distribute"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] in
            guard let self else { $0([]); return }
            $0(distributionActions(anchor: distributeButton))
        }]),
    ).then { $0.style = .done }

    @objc private dynamic lazy var moreButton: UIBarButtonItem = .deferredMoreMenu { [weak self] in self?.moreMenuElements() ?? [] }

    init(projectName: String, target: BuildBootstrap, method: ProjectBuildMethod) {
        self.projectName = projectName
        self.target = target
        self.method = method
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = target.rawValue
        navigationItem.largeTitleDisplayMode = .never
        start()
    }

    @objc private dynamic func moreMenuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = phase.artifact != nil && work == nil ? [UIMenu(options: .displayInline, children: distributionActions(anchor: moreButton))] : []
        elements.append(UIAction(title: String(localized: "Build Log"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
            guard let self else { return }
            let page = TaskLogController(lines: logLines)
            logPage = page
            navigationController?.pushViewController(page, animated: true)
        })
        return elements
    }

    @objc private dynamic func distributionActions(anchor: UIBarButtonItem) -> [UIMenuElement] {
        let attrs: UIMenuElement.Attributes = isPreparingPackage ? .disabled : []
        return [
            UIAction(title: String(localized: "Share Package"), image: UIImage(systemName: "square.and.arrow.up"), attributes: attrs) { [weak self, weak anchor] _ in
                if let anchor {
                    self?.runPackageAction { await DistributionPublishing.share($0, from: $1, anchor: anchor) }
                }
            },
            UIAction(title: String(localized: "Publish to Repository"), image: UIImage(systemName: "shippingbox"), attributes: attrs) { [weak self] _ in
                self?.runPackageAction { await DistributionPublishing.publish([$0], from: $1) }
            },
            UIAction(title: String(localized: "Publish to GitHub Release"), image: UIImage(systemName: "tag"), attributes: attrs) { [weak self] _ in
                guard let self else { return }
                runPackageAction { [projectName] item, presenter in await DistributionPublishing.release([item], projectName: projectName, from: presenter) }
            },
        ]
    }

    @objc private dynamic func updateRows() {
        let finished = !phase.isRunning
        let succeeded = phase.artifact != nil
        let cancelled = if case .ended(.cancelled, _) = phase {
            true
        } else {
            false
        }
        for item in Stage.stages(for: method) {
            let state: EnvironmentTaskProgress.StageState = (succeeded || item.rawValue < stage.rawValue) ? .done
                : item == stage ? (finished ? .failed : .running(nil)) : .pending
            stepCells[item]?.show(
                state, status: TaskStepCell.statusText(for: state, finished: finished, cancelled: cancelled),
                animated: tableView.window != nil && !UIAccessibility.isReduceMotionEnabled, title: item.title,
            )
        }
        var sections = [FormSection("progress", header: String(localized: "Steps"), rows: Stage.stages(for: method).compactMap { item in
            stepCells[item].map { .view("stage.\(item.rawValue)", cell: $0) }
        })]
        if finished {
            var rows: [FormRow] = []
            if case let .ended(state, message) = phase {
                let isCancel = state == .cancelled
                rows.append(.outcome(title: isCancel ? String(localized: "Stopped") : String(localized: "Failed"), detail: message, cancelled: isCancel))
            }
            rows += findings.enumerated().map { DistributionAdvice.issueRow(id: "finding.\($0)", diagnostic: $1) }
            if !rows.isEmpty {
                sections.append(FormSection("outcome", rows: rows))
            }
        }
        apply(sections)
    }

    @objc private dynamic func updateNavigation() {
        let running = work != nil
        navigationController?.isModalInPresentation = running
        navigationItem.hidesBackButton = running
        let primary: UIBarButtonItem = running
            ? .text(String(localized: "Stop")) { [weak self] in self?.work?.cancel() }
            : phase.artifact != nil ? distributeButton : .text(String(localized: "Retry")) { [weak self] in self?.start() }
        navigationItem.rightBarButtonItems = [primary, moreButton]
    }

    @objc private dynamic func start() {
        guard work == nil else { return }
        phase = .running
        findings = []
        stage = .preparing
        logLines = []
        logPage?.update(logLines)
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let id = try await DistributionProject.id(named: projectName)
                try Task.checkCancellation()
                phase = try await .succeeded(build(projectID: id))
                StarPrompt.buildsCompleted(1, from: self)
            } catch is CancellationError {
                phase = .ended(.cancelled, String(localized: "Distribution stopped. You can try again."))
            } catch {
                phase = .ended(.failed, error.readableMessage)
            }
            work = nil
            updateNavigation()
            updateRows()
        }
        updateNavigation()
        updateRows()
    }

    private func build(projectID: String) async throws -> BuildArtifact {
        let handle = try await ApelinService.app.buildStart(projectID: projectID, configuration: .release, bootstrap: target)
        return try await withTaskCancellationHandler {
            var artifact: BuildArtifact?
            var succeeded = false
            var failure: String?
            for try await event in ApelinService.app.events(of: handle) {
                try Task.checkCancellation()
                record(event)
                if event.kind == "stage", let name = event.payload?["stage"]?.stringValue {
                    let next = Stage(event: name)
                    if next != stage {
                        stage = next
                        updateRows()
                    }
                } else if event.kind == "artifact" {
                    // persisted-read: a live task event, not saved data
                    artifact = try event.payload?.decode(BuildArtifact.self)
                } else if event.kind == "diagnostic", let finding = try? event.payload?.decode(ProjectDiagnostic.self), finding.code.hasPrefix("distribution.") {
                    findings.append(finding)
                } else if event.kind == TaskEvent.stateKind {
                    succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                    failure = event.payload?["message"]?.stringValue
                }
            }
            try Task.checkCancellation()
            guard succeeded, let artifact, artifact.bootstrap == target.rawValue else {
                throw ApelinError(.internal, failure ?? (method == .script
                        ? String(localized: "The package could not be built. Check the build script’s log and try again.")
                        : String(localized: "The package could not be built. Check the project’s build description and try again.")))
            }
            return artifact
        } onCancel: { Task { try? await ApelinService.app.buildCancel(taskID: handle.taskID) } }
    }

    private func record(_ event: TaskEvent) {
        let line: String? = switch event.kind {
        case "stage": event.payload?["stage"]?.stringValue.map { "▸ " + $0 }
        case "log": event.payload?["line"]?.stringValue
        case "diagnostic": event.payload?["message"]?.stringValue
        case TaskEvent.stateKind: [event.payload?["state"]?.stringValue, event.payload?["message"]?.stringValue].compactMap(\.self).joined(separator: ": ")
        default: nil
        }
        guard let line else { return }
        logLines.append(line)
        logPage?.update(logLines)
    }

    private func runPackageAction(_ action: @escaping (DistributionPublishing.Item, UIViewController) async -> Void) {
        guard let artifact = phase.artifact, artifact.bootstrap == target.rawValue, work == nil, !isPreparingPackage else { return }
        let item = DistributionPublishing.Item(path: artifact.path, digest: artifact.digest, packageID: artifact.packageID, version: artifact.version, bootstrap: target)
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await action(item, self)
            isPreparingPackage = false
        }
    }
}
