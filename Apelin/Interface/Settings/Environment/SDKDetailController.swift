import ApelinCore
import ApelinProtocol
import UIKit

final class SDKDetailController: FormTableController {
    @objc dynamic var onRemove: (() -> Void)?

    private let record: SDKRecord
    @objc private dynamic lazy var moreItem: UIBarButtonItem = .deferredMoreMenu { [weak self] in
        guard let self else { return [] }
        return TaskRunner.detailMenuItems(
            path: record.path, kind: .sdk, id: record.id, name: Self.displayName(of: record),
            from: self, anchor: { [weak self] in self?.moreItem ?? UIBarButtonItem() },
            onRemove: { [weak self] in self?.confirmRemoval() },
        )
    }

    init(record: SDKRecord) {
        self.record = record
        super.init()
    }

    static func displayName(of record: SDKRecord) -> String {
        "\(record.canonicalName.lowercased().hasPrefix("iphoneos") ? "iOS" : record.canonicalName) \(record.version)"
    }

    static func architectures(of record: SDKRecord) -> [String] {
        record.targets.map { $0.hasSuffix("-ios") ? String($0.dropLast(4)) : $0 }
    }

    static func swiftVersion(of record: SDKRecord) -> String? {
        guard let swift = record.swiftCompilerVersion else { return nil }
        let words = swift.split(separator: " ")
        guard let index = words.firstIndex(of: "version"), words.indices.contains(index + 1) else { return swift }
        return String(words[index + 1])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = Self.displayName(of: record)
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = moreItem

        let about: [FormRow] = [
            .value("version", title: String(localized: "Version"), detail: record.version, copyText: record.version),
            Self.swiftVersion(of: record).map { .value("swift", title: String(localized: "Swift Interfaces"), detail: $0, copyText: $0) },
        ].compactMap(\.self)
        var sections = [FormSection("about", rows: about)]
        let architectures = Self.architectures(of: record).reduce(into: [String]()) {
            if !$0.contains($1) {
                $0.append($1)
            }
        }
        if !architectures.isEmpty {
            sections.append(FormSection("architectures", header: String(localized: "Architectures"), rows: architectures.map { .value("arch.\($0)", title: $0, style: .plain, copyText: $0) }))
        }
        sections.append(FormSection("name", rows: [.value("name", title: String(localized: "Name"), detail: record.canonicalName, copyText: record.canonicalName)]))
        apply(sections)
    }

    @objc private dynamic func confirmRemoval() {
        presentConfirmation(
            title: "Remove the SDK?",
            message: "This deletes the SDK files. SDKs used by a project cannot be removed.",
            confirmTitle: "Remove", destructive: true,
        ) { [weak self] in self?.remove() }
    }

    @objc private dynamic func remove() {
        Task { [weak self, record] in
            guard let self else { return }
            do {
                try await ProgressCard.run(title: String(localized: "Removing SDK"), message: Self.displayName(of: record), cancellable: false, from: self) { _ in
                    try await ApelinService.app.sdkRemove(id: record.id)
                }
                onRemove?()
                navigationController?.popViewController(animated: true)
            } catch { presentNotice(title: "Unable to Remove", message: error.readableMessage) }
        }
    }
}
