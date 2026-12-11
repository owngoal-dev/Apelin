import ApelinCore
import ApelinProtocol
import Then
import UIKit

final class TransferImportController: FormTableController {
    private let file: TransferFile
    private var inspection: TransferInspection?
    private var loader: Task<Void, Never>?
    @objc private dynamic var isStarting = false

    @objc private dynamic lazy var importItem = UIBarButtonItem.text(String(localized: "Import"), style: .done) { [weak self] in self?.startImport() }.then { $0.isEnabled = false }
    @objc private dynamic lazy var nameField: UITextField = .formField(
        placeholder: String(localized: "Project Name"), accessibilityLabel: String(localized: "Project Name"),
        autocapitalization: .words, returnKey: .done,
        onChange: { [weak self] in self?.updateImportItem() }, onReturn: { [weak self] in self?.nameField.resignFirstResponder() },
    )
    @objc private dynamic lazy var nameCell = UITableViewCell.formField(nameField, minHeight: 44)

    init(file: TransferFile) {
        self.file = file
        super.init()
    }

    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = Self.kindTitle(file.kind)
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = importItem
        tableView.keyboardDismissMode = .onDrag
        tableView.backgroundView = LoadingView()
        inspect()
    }

    static func kindTitle(_ kind: TransferKind) -> String {
        switch kind {
        case .toolchain: String(localized: "Toolchain")
        case .sdk: String(localized: "iPhoneOS SDK")
        case .project: String(localized: "Project")
        }
    }

    @objc private dynamic func inspect() {
        formDataSource.beginLoad()
        loader = Task { [weak self, file] in
            guard let descriptor = file.duplicate() else { self?.showError(String(cString: strerror(errno))); return }
            do {
                let inspection = try await ApelinService.app.transferInspect(.file(DescriptorSlot(index: 0)), fileName: file.fileName, descriptors: [descriptor])
                if !Task.isCancelled {
                    self?.show(inspection)
                }
            } catch {
                if !Task.isCancelled {
                    self?.showError(ToolchainController.unavailableText(error))
                }
            }
        }
    }

    @objc private dynamic func showError(_ failure: String) {
        apply([])
        tableView.backgroundView = EmptyStateView(symbolName: "exclamationmark.triangle", title: String(localized: "Unable to Import"), text: failure)
        updateImportItem()
    }

    private func show(_ inspection: TransferInspection) {
        self.inspection = inspection
        let summary = inspection.summary
        title = Self.kindTitle(summary.kind)
        if summary.kind == .project, nameField.text?.isEmpty != false {
            nameField.text = inspection.suggestedName ?? summary.project?.name ?? summary.name
        }

        let bodyFont = UIFont.preferredFont(forTextStyle: .body)
        func val(_ id: String, _ name: String, _ value: String) -> FormRow {
            .value(id, title: name, detail: value, textFont: bodyFont, detailFont: bodyFont, textLines: 0, detailLines: 0, copyText: value)
        }
        func stacked(_ id: String, _ name: String, _ value: String) -> FormRow {
            .value(id, title: name, detail: value, style: .stacked, detailColor: .secondaryLabel, textFont: bodyFont, detailFont: bodyFont, textLines: 0, detailLines: 0, copyText: value)
        }
        func item(_ id: String, _ text: String) -> FormRow {
            .value(id, title: text, style: .plain, textFont: bodyFont, textLines: 0, copyText: text)
        }

        var sections: [FormSection] = []
        if !inspection.problems.isEmpty {
            sections.append(FormSection("problems", header: String(localized: "Unable to Import"), rows: inspection.problems.enumerated().map {
                .value("problem.\($0)", title: $1, style: .plain, systemImage: "xmark.octagon.fill", tint: .systemRed, textColor: .systemRed, textFont: bodyFont, textLines: 0, copyText: $1)
            }))
        }
        if !inspection.notes.isEmpty {
            sections.append(FormSection("notes", header: String(localized: "Notes"), rows: inspection.notes.enumerated().map {
                .value("note.\($0)", title: $1, style: .plain, systemImage: "info.circle", tint: .secondaryLabel, textFont: bodyFont, textLines: 0, copyText: $1)
            }))
        }

        let detailRows: [FormRow] = switch summary.kind {
        case .toolchain:
            summary.toolchain.map {
                let record = $0.record
                return [
                    val("version", String(localized: "Version"), record.version),
                    record.components.contains(where: { $0.kind == .swift }) ? record.swiftRequirements.map { val("swift", String(localized: "Swift Version"), $0.version) } : nil,
                    record.newestSDK.map { val("newestSDK", String(localized: "Newest Supported SDK"), $0) },
                ].compactMap(\.self)
            } ?? []
        case .sdk:
            summary.sdk.map {
                let record = $0.record
                return [
                    val("version", String(localized: "Version"), record.version),
                    val("name", String(localized: "Name"), record.canonicalName),
                    SDKDetailController.swiftVersion(of: record).map { val("swift", String(localized: "Swift Interfaces"), $0) },
                ].compactMap(\.self)
            } ?? []
        case .project:
            summary.project.map { project in
                [
                    val("name", String(localized: "Name"), project.name),
                    project.templateID.map { val("template", String(localized: "Template"), $0 + (project.templateVersion.map { " \($0)" } ?? "")) },
                    val("gitHistory", String(localized: "Git History"), project.includesRepository ? String(localized: "Included") : String(localized: "None")),
                    project.remoteURL.map { stacked("remote", String(localized: "Remote"), $0) },
                    project.toolchainID.map { stacked("toolchain", String(localized: "Toolchain"), $0) },
                    project.sdkID.map { stacked("sdk", String(localized: "Bound SDK"), $0) },
                ].compactMap(\.self)
            } ?? []
        }
        sections.append(FormSection("details", header: summary.kind == .project ? Self.kindTitle(.project) : String(localized: "Version"), rows: detailRows))

        if let record = summary.toolchain?.record {
            let languages = ToolchainDetailController.languageNames(of: record.components)
            if !languages.isEmpty {
                sections.append(FormSection("languages", header: String(localized: "Languages"), rows: languages.enumerated().map { item("lang.\($0)", $1) }))
            }
        }
        if let record = summary.sdk?.record {
            let archs = SDKDetailController.architectures(of: record)
            if !archs.isEmpty {
                sections.append(FormSection("architectures", header: String(localized: "Architectures"), rows: archs.enumerated().map { item("arch.\($0)", $1) }))
            }
        }
        if let toolchain = summary.toolchain {
            let hasSwift = toolchain.record.components.contains { $0.kind == .swift }
            let minOS = hasSwift ? toolchain.record.swiftRequirements?.minimumHost ?? toolchain.minimumOS : toolchain.minimumOS
            sections.append(FormSection("requirements", header: String(localized: "Requirements"), rows: [val("minOS", String(localized: "Minimum iOS Version"), minOS)]))
            let features = Array(Set((hasSwift ? toolchain.record.swiftRequirements?.cpuFeatures ?? [] : []) + (toolchain.record.clangModuleCPUFeatures ?? []))).sorted()
            if !features.isEmpty {
                sections.append(FormSection("cpuFeatures", header: String(localized: "CPU Features"), rows: features.enumerated().map { item("cpu.\($0)", $1) }))
            }
        }
        if summary.kind == .project, inspection.importable {
            sections.append(FormSection(
                "name", header: String(localized: "Name on This Device"),
                footer: String(localized: "The imported project has a new ID and no saved approvals. In Strict mode, the agent asks for approval before its first build or installation."),
                rows: [.view("nameField", cell: nameCell)],
            ))
        }
        let metaRows: [FormRow] = [
            val("fileSize", String(localized: "File Size"), ByteCountFormatter.string(fromByteCount: inspection.fileSize, countStyle: .file)),
            val("contents", String(localized: "Contents"), ByteCountFormatter.string(fromByteCount: summary.payloadBytes, countStyle: .file)),
            val("files", String(localized: "Files"), summary.fileCount.formatted()),
            val("exportedBy", String(localized: "Exported By"), summary.createdBy),
            val("exportedOn", String(localized: "Exported On"), summary.created.formatted(date: .numeric, time: .shortened)),
            summary.toolchain.map { val("appleProduct", String(localized: "Apple Product ID"), $0.productID) },
            stacked("identifier", String(localized: "Identifier"), summary.id),
        ].compactMap(\.self)
        sections.append(FormSection("metadata", header: String(localized: "File"), rows: metaRows))

        tableView.backgroundView = nil
        apply(sections)
        updateImportItem()
    }

    @objc private dynamic func updateImportItem() {
        guard let inspection, inspection.importable, !isStarting else { importItem.isEnabled = false; return }
        importItem.isEnabled = inspection.summary.kind != .project || !(nameField.text?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }

    @objc private dynamic func startImport() {
        guard let inspection, inspection.importable, !isStarting else { return }
        let kind = inspection.summary.kind
        let name = kind == .project ? nameField.text?.trimmingCharacters(in: .whitespaces) : nil
        guard let descriptor = file.duplicate() else {
            presentNotice(title: "Unable to Import", message: "This file could not be read. Choose the file again.")
            return
        }
        nameField.resignFirstResponder()
        isStarting = true
        updateImportItem()
        Task { [weak self, file] in
            do {
                let handle = try await ApelinService.app.transferImport(
                    TransferImportRequest(source: .file(DescriptorSlot(index: 0)), fileName: file.fileName, kind: kind, projectName: name),
                    descriptors: [descriptor],
                )
                self?.showTask(handle, kind: kind)
            } catch {
                guard let self else { return }
                isStarting = false
                updateImportItem()
                if kind == .project, (error as? ApelinError)?.code == .conflict {
                    presentNotice(title: "Name Already Used", message: error.readableMessage) { [weak self] in
                        self?.nameField.becomeFirstResponder()
                        self?.nameField.selectAll(nil)
                    }
                } else {
                    presentNotice(title: "Unable to Import", message: error.readableMessage)
                }
            }
        }
    }

    private func showTask(_ handle: TaskHandle, kind: TransferKind) {
        let (title, doneTitle): (String, String) = switch kind {
        case .toolchain: (String(localized: "Importing Toolchain…"), String(localized: "Toolchain Imported"))
        case .sdk: (String(localized: "Importing SDK…"), String(localized: "SDK Imported"))
        case .project: (String(localized: "Importing Project…"), String(localized: "Project Imported"))
        }
        let page = EnvironmentTaskController(handle: handle, work: .transferImport(kind), title: title, doneTitle: doneTitle)
        page.onFinish = { NotificationCenter.default.post(name: TransferOpener.environmentChanged, object: nil) }
        guard let navigation = navigationController else { return }
        var stack = navigation.viewControllers
        let isRoot = stack.first === self
        if let index = stack.firstIndex(of: self) {
            stack.removeSubrange(index...)
        }
        if isRoot {
            page.navigationItem.leftBarButtonItem = .closeButton { [weak navigation] in navigation?.dismiss(animated: true) }
        }
        navigation.setViewControllers(stack + [page], animated: true)
    }
}
