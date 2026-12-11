import ApelinCore
import SnapKit
import UIKit

final class MemoryEditorController: FormTableController, UITextViewDelegate {
    private let store: MemoryStore
    private let record: MemoryRecord?
    private let revision: String
    @objc private dynamic var saving = false

    private lazy var titleField = UITextField.formField(
        placeholder: String(localized: "A short title"), accessibilityLabel: String(localized: "Title"),
        text: record?.title, autocapitalization: .sentences, autocorrection: .default,
        onChange: { [weak self] in self?.updateSave() },
    )
    private lazy var bodyField = PlaceholderTextView(
        placeholder: String(localized: "What should the agent remember?"), accessibilityLabel: String(localized: "Memory"),
    )
    @objc private dynamic lazy var saveItem = UIBarButtonItem.text(String(localized: "Save")) { [weak self] in self?.save() }

    init(store: MemoryStore, record: MemoryRecord?, revision: String) {
        self.store = store
        self.record = record
        self.revision = revision
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = record == nil ? String(localized: "Add Memory") : String(localized: "Edit Memory")
        navigationItem.rightBarButtonItem = saveItem
        tableView.keyboardDismissMode = .interactive
        bodyField.text = record?.body
        bodyField.delegate = self
        bodyField.snp.makeConstraints { $0.height.greaterThanOrEqualTo(180) }

        var sections = [
            FormSection("title", header: String(localized: "Title"), rows: [.view("title", cell: .formField(titleField))]),
            FormSection("body", header: String(localized: "Memory"), rows: [.view("body", cell: .formField(bodyField, minHeight: 180))]),
        ]
        if let record {
            sections.append(FormSection("delete", rows: [
                .action("delete", title: String(localized: "Delete Memory"), destructive: true) { [weak self] in
                    guard let self, !saving else { return }
                    presentConfirmation(title: "Delete Memory?", message: "This memory will no longer be used in future replies.", confirmTitle: "Delete", destructive: true) { [weak self] in
                        guard let self else { return }
                        perform { [store, revision] in try store.delete(id: record.id, revision: revision) }
                    }
                },
            ]))
        }
        apply(sections, animatingDifferences: false)
        updateSave()
    }

    @objc dynamic func textViewDidChange(_: UITextView) {
        updateSave()
    }

    @objc private dynamic func updateSave() {
        let hasTitle = !(titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasBody = !(bodyField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        saveItem.isEnabled = !saving && hasTitle && hasBody
        bodyField.updatePlaceholder()
    }

    @objc private dynamic func save() {
        guard saveItem.isEnabled else { return }
        let value = MemoryRecord(id: record?.id ?? UUID().uuidString.lowercased(), title: titleField.text ?? "", body: bodyField.text ?? "", projectID: record?.projectID)
        perform { [store, record, revision] in try store.save(value, replacing: record?.id, revision: revision) }
    }

    private func perform(_ change: @escaping @Sendable () throws -> MemorySnapshot) {
        guard !saving else { return }
        saving = true
        updateSave()
        view.endEditing(true)
        Task { [weak self] in
            do {
                _ = try await Task.detached(operation: change).value
                self?.navigationController?.popViewController(animated: true)
            } catch {
                guard let self else { return }
                saving = false
                updateSave()
                presentMemoryError(error)
            }
        }
    }
}
