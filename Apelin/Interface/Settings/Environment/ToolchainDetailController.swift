import ApelinCore
import ApelinProtocol
import SnapKit
import UIKit

final class ToolchainDetailController: FormTableController {
    @objc dynamic var onChange: (() -> Void)?

    private let record: ToolchainRecord
    @objc private dynamic var isDefault: Bool
    @objc private dynamic var isSettingDefault = false
    @objc private dynamic lazy var moreItem: UIBarButtonItem = .deferredMoreMenu { [weak self] in self?.menuItems() ?? [] }

    init(record: ToolchainRecord, isDefault: Bool) {
        self.record = record
        self.isDefault = isDefault
        super.init()
    }

    static func name(of record: ToolchainRecord) -> String {
        String(localized: "Command Line Tools \(record.version)")
    }

    static func product(of record: ToolchainRecord) -> String? {
        record.origin?.split(separator: " ").first.map(String.init)
    }

    static func languageNames(of components: [ToolchainComponent]) -> [String] {
        (components.contains { $0.kind == .c } ? ["C", "C++", "Objective-C"] : [])
            + (components.contains { $0.kind == .swift } ? ["Swift"] : [])
    }

    static func earlierSetupNote(of record: ToolchainRecord) -> String? {
        guard record.predatesCurrentRetarget else { return nil }
        return ToolchainRecord.replacedReleases[record.version].map {
            String(localized: "From an earlier setup. Set up \($0) to add otool and ar.")
        } ?? String(localized: "From an earlier setup. Set it up again to add otool and ar.")
    }

    static func earlierSetupExplanation(of record: ToolchainRecord) -> String? {
        guard record.predatesCurrentRetarget else { return nil }
        if let replacement = ToolchainRecord.replacedReleases[record.version] {
            return String(localized: """
            An earlier version of Apelin set up this toolchain. It still builds projects, but otool and ar do not \
            work with it. Apple no longer offers this release, so set up Command Line Tools \(replacement) to add a \
            toolchain that includes them. Projects keep using this toolchain until you switch them.
            """)
        }
        return String(localized: """
        An earlier version of Apelin set up this toolchain. It still builds projects, but otool and ar do not work \
        with it. Set up Command Line Tools \(record.version) again to add a toolchain that includes them. Projects \
        keep using this toolchain until you switch them.
        """)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = Self.name(of: record)
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = moreItem
        updateRows()
    }

    @objc private dynamic func menuItems() -> [UIMenuElement] {
        var items = TaskRunner.detailMenuItems(
            path: record.path ?? "", kind: .toolchain, id: record.id, name: Self.name(of: record),
            from: self, anchor: { [weak self] in self?.moreItem ?? UIBarButtonItem() },
            onRemove: { [weak self] in self?.confirmRemoval() },
        )
        if !isDefault {
            items.insert(UIAction(title: String(localized: "Set as Default…"), image: UIImage(systemName: "checkmark.circle")) { [weak self] _ in
                self?.confirmSetDefault()
            }, at: 0)
        }
        return items
    }

    @objc private dynamic func updateRows() {
        let defaultText = isDefault ? String(localized: "Yes") : String(localized: "No")
        var overview: [FormRow] = [
            .value("version", title: String(localized: "Version"), detail: record.version, copyText: record.version),
            .value("default", title: String(localized: "Default"), detail: defaultText, copyText: defaultText),
        ]
        if let swift = record.swiftRequirements, record.components.contains(where: { $0.kind == .swift }) {
            overview += [
                .value("swift", title: String(localized: "Swift Version"), detail: swift.version, copyText: swift.version),
                .value("minOS", title: String(localized: "Minimum iOS Version"), detail: swift.minimumHost, copyText: swift.minimumHost),
            ]
        }
        var sections = [FormSection("overview", footer: Self.earlierSetupExplanation(of: record), rows: overview)]
        if let tests = record.selfTests, !tests.isEmpty {
            let passed = tests.filter(\.passed).count
            sections.append(FormSection("selfTests", rows: [
                .value("selfTests", title: String(localized: "Self-Tests"), detail: String(localized: "\(passed) of \(tests.count) Passed"), accessory: .disclosureIndicator, onSelect: { [weak self] in
                    guard let self else { return }
                    navigationController?.pushViewController(SelfTestsController(record: record, tests: tests), animated: true)
                }),
            ]))
        }
        let languages = Self.languageNames(of: record.components)
        if !languages.isEmpty {
            sections.append(FormSection("languages", header: String(localized: "Languages"), rows: languages.map { .value("lang.\($0)", title: $0, style: .plain, copyText: $0) }))
        }
        let architectures = Array(Set((record.selfTests ?? []).map(\.architecture))).sorted()
        if !architectures.isEmpty {
            sections.append(FormSection("architectures", header: String(localized: "Architectures"), rows: architectures.map { .value("arch.\($0)", title: $0, style: .plain, copyText: $0) }))
        }
        let metadata: [FormRow] = [
            record.fileCount.map { let s = $0.formatted(); return .value("files", title: String(localized: "Files"), detail: s, copyText: s) },
            Self.product(of: record).map { .value("product", title: String(localized: "Apple Product ID"), detail: $0, copyText: $0) },
        ].compactMap(\.self)
        if !metadata.isEmpty {
            sections.append(FormSection("metadata", rows: metadata))
        }
        apply(sections)
    }

    @objc private dynamic func confirmSetDefault() {
        presentConfirmation(
            title: "Set as Default?",
            message: "New projects will use this toolchain. To switch an existing project’s toolchain, ask the model in that project.",
            confirmTitle: "Set as Default",
        ) { [weak self] in self?.setDefault() }
    }

    @objc private dynamic func setDefault() {
        guard !isDefault, !isSettingDefault else { return }
        isSettingDefault = true
        moreItem.isEnabled = false
        Task { [weak self, record] in
            guard let self else { return }
            defer { isSettingDefault = false; moreItem.isEnabled = true }
            do {
                try await ApelinService.app.toolchainSetDefault(id: record.id)
                isDefault = true
                updateRows()
                onChange?()
            } catch { presentNotice(title: "Unable to Set Default", message: error.readableMessage) }
        }
    }

    @objc private dynamic func confirmRemoval() {
        presentConfirmation(
            title: "Remove the Toolchain?",
            message: "Projects using this toolchain cannot build until you download and set it up again.",
            confirmTitle: "Remove", destructive: true,
        ) { [weak self] in self?.remove() }
    }

    @objc private dynamic func remove() {
        Task { [weak self, record] in
            guard let self else { return }
            do {
                let outcome: EnvironmentTaskProgress = try await TaskRunner.runEnvironmentTask(
                    title: String(localized: "Removing Toolchain"), message: Self.name(of: record),
                    work: .toolchainRemoval, cancellable: false, from: self,
                    start: { try await ApelinService.app.toolchainRemove(id: record.id) },
                    status: { $0.detail.flatMap { $0.isEmpty ? nil : ProgressCard.Status(subtitle: $0) } },
                    finish: { (progress, _: Void?) in progress },
                )
                onChange?()
                if outcome.state == .succeeded {
                    navigationController?.popViewController(animated: true)
                } else {
                    presentNotice(title: "Unable to Remove", message: outcome.outcomeMessage)
                }
            } catch { presentNotice(title: "Unable to Remove", message: error.readableMessage) }
        }
    }
}

private final class SelfTestsController: FormTableController {
    private let record: ToolchainRecord
    private var tests: [ToolchainSelfTestResult]

    init(record: ToolchainRecord, tests: [ToolchainSelfTestResult]) {
        self.record = record
        self.tests = tests
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Self-Tests")
        tableView.allowsSelection = false
        navigationItem.rightBarButtonItem = .moreMenu([
            UIAction(title: String(localized: "Run Again"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in self?.runAgain() },
        ])
        updateRows()
    }

    @objc private dynamic func updateRows() {
        let languages = tests.reduce(into: [String]()) {
            if !$0.contains($1.language) {
                $0.append($1.language)
            }
        }
        let sections = [FormSection("explanation", rows: [
            .value("explanation", title: String(localized: "Checked after installation by compiling, linking, signing and running a program for each language and architecture."), style: .plain, textFont: .preferredFont(forTextStyle: .body), textLines: 0),
        ])] + languages.map { language in
            FormSection("lang.\(language)", header: language, rows: tests.filter { $0.language == language }.map { test in
                .view(test.language + "\u{1f}" + test.architecture, cell: Self.resultCell(for: test), tag: "\(test.passed)\u{1f}\(test.seconds)\u{1f}\(test.detail)")
            })
        }
        apply(sections)
    }

    @objc private dynamic func runAgain() {
        Task { [weak self, record] in
            do {
                let handle = try await ApelinService.app.toolchainSelfTest(id: record.id)
                guard let self else { return }
                let page = EnvironmentTaskController(
                    handle: handle, work: .toolchainSelfTest,
                    title: String(localized: "Running Self-Tests"), doneTitle: String(localized: "Self-Tests Done"),
                )
                page.onFinish = { [weak self] in self?.reloadTests() }
                navigationController?.pushViewController(page, animated: true)
            } catch { self?.presentNotice(title: "Unable to Start Self-Tests", message: error.readableMessage) }
        }
    }

    @objc private dynamic func reloadTests() {
        formDataSource.beginLoad()
        Task { [weak self, record] in
            guard let status = try? await ApelinService.app.toolchainStatus(),
                  let fresh = status.toolchains.first(where: { $0.id == record.id })?.selfTests, let self
            else { return }
            tests = fresh
            updateRows()
        }
    }

    private static func resultCell(for test: ToolchainSelfTestResult) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        let seconds = String(localized: "\(test.seconds.formatted(.number.precision(.fractionLength(2)))) s")
        let architecture = UILabel.styled(test.architecture)
        let duration = UILabel.styled(seconds, color: .secondaryLabel, lines: 1).then {
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let badge = UIImageView(image: UIImage(systemName: test.passed ? "checkmark.circle.fill" : "xmark.circle.fill")).then {
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
            $0.tintColor = test.passed ? .systemGreen : .systemRed
            $0.contentMode = .scaleAspectFit
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let summary = UIStackView.make([architecture, duration, badge], axis: .horizontal, spacing: 12, alignment: .center)
        let views: [UIView] = (!test.passed && !test.detail.isEmpty) ? [summary, UILabel.styled(test.detail, color: .systemRed)] : [summary]
        let stack = UIStackView.make(views, spacing: 8)
        cell.contentView.addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalTo(cell.contentView.layoutMarginsGuide) }
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityLabel = test.architecture
        let spoken = [test.passed ? String(localized: "Passed") : String(localized: "Failed"), seconds, (!test.passed && !test.detail.isEmpty) ? test.detail : nil].compactMap(\.self)
        cell.accessibilityValue = spoken.joined(separator: "\n")
        return cell
    }
}
