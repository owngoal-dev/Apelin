import ApelinProtocol
import UIKit

final class TemplatesController: FormTableController {
    private var loader: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Templates")
        installRefresh { [weak self] in self?.reloadTemplates() }
        reloadTemplates()
    }

    @objc private dynamic func reloadTemplates() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            guard let self else { return }
            defer { refreshControl?.endRefreshing() }
            do {
                let catalog = try await ApelinService.app.extensionList()
                guard !Task.isCancelled else { return }
                var occurrences: [String: Int] = [:]
                let sections = catalog.extensions.map { item -> FormSection in
                    let occ = occurrences[item.id, default: 0]
                    occurrences[item.id] = occ + 1
                    let sectionID = item.id + "\u{1f}\(occ)"
                    var rowOccs: [String: Int] = [:]
                    let rows = item.templates.map { template -> FormRow in
                        let rOcc = rowOccs[template.id, default: 0]
                        rowOccs[template.id] = rOcc + 1
                        let size = template.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
                        return .value(sectionID + "\u{1f}" + template.id + "\u{1f}\(rOcc)", title: template.displayName, detail: size, textLines: 1, detailLines: 1)
                    }
                    let footer = ([item.kind.templateDescription] + item.problems).joined(separator: "\n")
                    return FormSection(sectionID, header: item.displayName, footer: footer, rows: rows)
                }
                apply(sections)
            } catch { presentNotice(title: "Templates Unavailable", message: error.readableMessage) }
        }
    }
}
