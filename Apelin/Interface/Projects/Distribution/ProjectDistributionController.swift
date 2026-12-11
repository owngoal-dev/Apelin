import ApelinCore
import ApelinProtocol
import Then
import UIKit

@MainActor
final class ProjectDistributionController: FormTableController {
    private enum CheckState {
        case loading(visible: Bool), ready(blockers: [ProjectDiagnostic], issues: [ProjectDiagnostic]), failed(String)

        var isChecking: Bool {
            if case .loading = self {
                true
            } else {
                false
            }
        }

        var blockers: [ProjectDiagnostic] {
            if case let .ready(b, _) = self {
                b
            } else {
                []
            }
        }

        var issues: [ProjectDiagnostic] {
            if case let .ready(_, i) = self {
                i
            } else {
                []
            }
        }
    }

    private let projectName: String
    private let onPrepare: ((String) -> Void)?
    @objc private dynamic var displayName: String?
    private var selectedTarget: BuildBootstrap? = .roothide
    private var method: ProjectBuildMethod?
    private var checkState: CheckState = .loading(visible: false)
    private var loadingDelay, check, packageReader: Task<Void, Never>?
    private var packages: [BuildBootstrap: DistributionPackage] = [:]
    @objc private dynamic var selectedPackages: Set<String> = []
    @objc private dynamic var isPreparingPackage = false
    @objc private dynamic var hasAppeared = false

    init(projectName: String, onPrepare: ((String) -> Void)? = nil) {
        self.projectName = projectName
        self.onPrepare = onPrepare
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Distribute Project")
        navigationItem.rightBarButtonItem = .text(String(localized: "Build")) { [weak self] in self?.build() }
        updateRows()
        refreshCheck()
        Task { [weak self] in
            guard let self else { return }
            displayName = await (try? ProjectSummary.load())?.first { $0.name == self.projectName }?.displayTitle
            updateRows()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if hasAppeared {
            refreshCheck()
        }
        refreshPackages()
        hasAppeared = true
    }

    @objc private dynamic func updateRows() {
        let canBuild = method?.canBuild ?? true
        var sections = [FormSection("project", rows: [.value("project", title: String(localized: "Project"), detail: displayName ?? projectName)])]
        let listed = BuildBootstrap.allCases.compactMap { packages[$0] }
        if !listed.isEmpty {
            let canPublish = !isPreparingPackage && listed.contains { selectedPackages.contains($0.artifactID) }
            let packageRows: [FormRow] = listed.map { package in
                let isSelected = selectedPackages.contains(package.artifactID)
                let stateTitle = package.state.title
                let target = package.bootstrap
                return .value(
                    "pkg.\(target.rawValue)", title: target.rawValue, detail: String(localized: "\(package.version), \(stateTitle)"), style: .stacked,
                    systemImage: isSelected ? "checkmark.circle.fill" : "circle", tint: isSelected ? .tintColor : .tertiaryLabel, detailColor: .secondaryLabel,
                    accessoryView: { [weak self] in
                        let button = UIButton(type: .system).then {
                            $0.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
                            $0.accessibilityLabel = String(localized: "Share Package")
                            $0.sizeToFit()
                        }
                        button.addAction(UIAction {
                            [weak self, weak button] _ in if let button {
                                self?.share(target, from: button)
                            }
                        }, for: .touchUpInside)
                        return button
                    },
                    a11y: FormAccessibility(
                        label: "\(target.rawValue), \(package.version)", value: stateTitle,
                        traits: isSelected ? [.button, .selected] : .button, isElement: true,
                        customActions: [FormA11yAction(name: String(localized: "Share Package")) { [weak self] in
                            guard let self else { return false }
                            guard let anchor: UIView = formDataSource.indexPath(for: "pkg.\(target.rawValue)").flatMap(tableView.cellForRow(at:)) ?? tableView else { return false }
                            share(target, from: anchor)
                            return true
                        }],
                    ),
                    onSelect: { [weak self] in
                        guard let self else { return }
                        if selectedPackages.remove(package.artifactID) == nil {
                            selectedPackages.insert(package.artifactID)
                        }
                        updateRows()
                    },
                )
            }
            sections.append(FormSection(
                "packages", header: String(localized: "Packages"),
                footer: String(localized: "Publish the selected packages together to your package repository or as a GitHub release, or share one. Each is the file its build made, unchanged."),
                rows: packageRows + [
                    .action("publish", title: String(localized: "Publish to Repository"), enabled: canPublish) { [weak self] in self?.runSelectedPackages { await DistributionPublishing.publish($0, from: $1) } },
                    .action("release", title: String(localized: "Publish to GitHub Release"), enabled: canPublish) { [weak self] in
                        guard let self else { return }
                        runSelectedPackages { [projectName] items, presenter in await DistributionPublishing.release(items, projectName: projectName, from: presenter) }
                    },
                ],
            ))
        }
        if canBuild {
            sections.append(FormSection(
                "target", header: String(localized: "Target"),
                footer: String(localized: "Choose one target, then tap “Build”. To build the other target, come back and build again."),
                rows: BuildBootstrap.allCases.map { target in
                    .checkmark("target.\(target.rawValue)", title: target.rawValue, selected: target == selectedTarget) { [weak self] in
                        guard self?.selectedTarget != target else { return }
                        self?.selectedTarget = target
                        self?.refreshCheck()
                    }
                },
            ))
        }
        let readiness = readinessRows()
        if !readiness.isEmpty {
            let footer: String? = !checkState.blockers.isEmpty ? String(localized: "Fix these before building.")
                : !checkState.issues.isEmpty ? String(localized: "These are suggestions. You can still build the package.") : nil
            sections.append(FormSection("readiness", header: String(localized: "Before Distributing"), footer: footer, rows: readiness))
        }
        apply(sections)
        if case let .ready(blockers, _) = checkState {
            navigationItem.rightBarButtonItem?.isEnabled = canBuild && blockers.isEmpty && selectedTarget != nil
        } else {
            navigationItem.rightBarButtonItem?.isEnabled = false
        }
    }

    private func readinessRows() -> [FormRow] {
        if let blocker = method?.blocker {
            return [.value("unavailable", title: blocker, style: .stacked, textColor: .secondaryLabel, textLines: 0)]
        }
        switch checkState {
        case .loading(visible: false): return []
        case .loading(visible: true):
            let text = String(localized: "Checking…")
            return [.value("checking", title: text, style: .stacked, spinner: true, a11y: FormAccessibility(label: text, traits: .staticText, isElement: true))]
        case let .failed(message):
            return [.value("unavailable", title: message, style: .stacked, textColor: .secondaryLabel, textLines: 0)]
        case let .ready(blockers, issues) where blockers.isEmpty && issues.isEmpty:
            return [.value(
                "ready", title: String(localized: "Ready to distribute"),
                detail: method == .script ? String(localized: "The package is checked after the build script writes it.") : nil,
                style: .explanatory, systemImage: "checkmark.seal.fill", tint: .systemGreen, detailColor: .secondaryLabel,
            )]
        case let .ready(blockers, issues):
            var rows = blockers.enumerated().map {
                FormRow.value("blocker.\($0)", title: $1.message, style: .stacked, systemImage: "xmark.octagon.fill", tint: .systemRed, textLines: 0)
            }
            rows += issues.enumerated().map { DistributionAdvice.issueRow(id: "issue.\($0)", diagnostic: $1) }
            if onPrepare != nil {
                rows.append(.action("prepare", title: String(localized: "Ask Agent to Prepare")) { [weak self] in self?.prepare() })
            }
            return rows
        }
    }

    @objc private dynamic func refreshCheck() {
        check?.cancel()
        loadingDelay?.cancel()
        checkState = .loading(visible: false)
        updateRows()
        loadingDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, !Task.isCancelled, checkState.isChecking else { return }
            checkState = .loading(visible: true)
            updateRows()
        }
        let target = selectedTarget
        check = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    loadingDelay?.cancel()
                    updateRows()
                }
            }
            do {
                let project = try await DistributionProject.resolve(named: projectName)
                guard !Task.isCancelled else { return }
                method = project.method
                guard project.method.canBuild else { checkState = .ready(blockers: [], issues: []); return }
                let response = try await ApelinService.app.projectCheck(projectID: project.id, purpose: .distribution, bootstrap: target)
                guard !Task.isCancelled else { return }
                checkState = .ready(
                    blockers: response.diagnostics.filter { $0.severity == .error },
                    issues: response.diagnostics.filter { $0.code.hasPrefix("distribution.") && $0.severity != .error },
                )
            } catch is CancellationError { return } catch {
                if !Task.isCancelled {
                    checkState = .failed(error.readableMessage)
                }
            }
        }
    }

    @objc private dynamic func refreshPackages() {
        packageReader?.cancel()
        formDataSource.beginLoad()
        packageReader = Task { [weak self] in
            guard let self else { return }
            var found: [BuildBootstrap: DistributionPackage] = [:]
            if let project = try? await DistributionProject.resolve(named: projectName), project.method.canBuild {
                let linked = try? await ApelinService.app.distributionRepositoryList(repositories: false).linked
                found = await DistributionPackages.newest(projectID: project.id, package: project.package, isWorkspace: project.method == .script, repository: linked)
            }
            guard !Task.isCancelled else { return }
            let before = Dictionary(packages.values.map { ($0.artifactID, $0) }) { first, _ in first }
            selectedPackages = Set(found.values.filter { package in
                guard let earlier = before[package.artifactID] else { return !package.isPublished }
                return self.selectedPackages.contains(package.artifactID) && (earlier.isPublished || !package.isPublished)
            }.map(\.artifactID))
            packages = found
            updateRows()
        }
    }

    private func share(_ target: BuildBootstrap, from anchor: UIView) {
        guard let package = packages[target], !isPreparingPackage, presentedViewController == nil else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(package.item, from: self, anchor: anchor) { [weak self] in self?.updateRows() }
            isPreparingPackage = false
        }
    }

    private func runSelectedPackages(_ action: @escaping ([DistributionPublishing.Item], UIViewController) async -> Void) {
        let chosen = BuildBootstrap.allCases.compactMap { packages[$0] }.filter { selectedPackages.contains($0.artifactID) }
        guard !chosen.isEmpty, !isPreparingPackage else { return }
        isPreparingPackage = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            await action(chosen.map(\.item), self)
            isPreparingPackage = false
            updateRows()
        }
    }

    @objc private dynamic func build() {
        guard case let .ready(blockers, issues) = checkState, blockers.isEmpty, let target = selectedTarget, let method, method.canBuild else { return }
        let open = { [weak self] in
            guard let self else { return }
            navigationController?.pushViewController(DistributionBuildController(projectName: projectName, target: target, method: method), animated: true)
        }
        guard issues.contains(where: { $0.code != DistributionAdvice.versionPackaged || packages[target] == nil }) else { open(); return }
        presentConfirmation(title: "Build Anyway?", message: "Some details still need attention before other people install this package.", confirmTitle: "Build", onConfirm: open)
    }

    @objc private dynamic func prepare() {
        guard !checkState.isChecking, let onPrepare else { return }
        let prompt = if method == .script {
            String(localized: "Prepare this workspace for distribution: run apelin_project_check_distribution and fix everything it lists, and make sure its build script writes a release package for each target when APELIN_CONFIGURATION is release, with the package’s real name, identifier, author and a new version. Then tell me what you changed. Do not build yet.")
        } else if let target = selectedTarget {
            String(localized: "Prepare this project for distribution to \(target.rawValue): run apelin_project_check_distribution, fix everything it lists (the package’s name, description, author and version, its identifiers, and the app’s icon if it has one), then tell me what you changed. Do not build yet.")
        } else {
            String(localized: "Prepare this project for distribution: run apelin_project_check_distribution, fix everything it lists (the package’s name, description, author and version, its identifiers, and the app’s icon if it has one), then tell me what you changed. Do not build yet.")
        }
        dismiss(animated: true) { onPrepare(prompt) }
    }
}

enum DistributionProject {
    struct Manifest {
        var id: String
        var method: ProjectBuildMethod
        var package: (id: String, version: String)?
    }

    static func id(named name: String) async throws -> String {
        let project = try await resolve(named: name)
        if let blocker = project.method.blocker {
            throw ApelinError(.badRequest, blocker)
        }
        return project.id
    }

    static func resolve(named name: String) async throws -> Manifest {
        try await Task.detached { () throws -> Manifest in
            guard let root = DataFolder.app.project(named: name),
                  let canonical = CanonicalPath.resolve(root.path),
                  let projects = CanonicalPath.resolve(DataFolder.app.projects.path), canonical == projects + "/" + name,
                  let manifest = CanonicalPath.resolve(root.appendingPathComponent("apelin-project.json").path), manifest == canonical + "/apelin-project.json"
            else { throw ApelinError(.notFound, String(localized: "This project is no longer available.")) }
            let value = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
            guard let id = value["projectID"]?.stringValue else { throw ApelinError(.notFound, String(localized: "This project is no longer available.")) }
            let method = ProjectBuildMethod(manifest: value)
            let package: (String, String)? = if method == .description, let pid = value["package"]?["id"]?.stringValue, let ver = value["package"]?["version"]?.stringValue {
                (pid, ver)
            } else {
                nil
            }
            return Manifest(id: id, method: method, package: package)
        }.value
    }
}

extension DistributionAdvice {
    static func issueRow(id: String, diagnostic: ProjectDiagnostic) -> FormRow {
        .value(
            id, title: title(of: diagnostic), detail: advice(for: diagnostic),
            style: .explanatory, systemImage: "exclamationmark.triangle.fill", tint: .systemOrange,
            detailColor: .secondaryLabel, textLines: 0, detailLines: 0,
        )
    }
}
