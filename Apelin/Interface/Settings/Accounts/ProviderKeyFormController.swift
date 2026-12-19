import ApelinProtocol
import Then
import UIKit

final class ProviderKeyFormController: FormTableController {
    var onSubmit: (([AgentSignInField: String]) -> Void)?
    var onSwitchMethod: ((AgentSignInMethod) -> Void)?
    @objc dynamic var isSubmitting = false {
        didSet {
            if isViewLoaded {
                updateSubmit()
                if oldValue != isSubmitting {
                    updateRows()
                }
            }
        }
    }

    private let keys: [SignInProgress.KeyField]
    private let apiFormatField: SignInProgress.KeyField?
    private let alternatives: [AgentSignInMethod]
    private let initialValues: [String: String]
    private var fields: [AgentSignInField: UITextField] = [:]
    private var fieldCells: [AgentSignInField: UITableViewCell] = [:]
    private var selectedAPIFormat: AgentOpenAICompatibleAPI

    @objc dynamic lazy var submitItem = UIBarButtonItem.text(String(localized: "Fetch Models")) { [weak self] in self?.submit() }.then {
        $0.tintColor = .tintColor
        $0.accessibilityLabel = String(localized: "Fetch Models")
    }

    init(keys: [SignInProgress.KeyField], alternatives: [AgentSignInMethod], initialValues: [String: String] = [:]) {
        self.keys = keys.filter { $0.field != .defaultModel && $0.field != .apiFormat }
        apiFormatField = keys.first { $0.field == .apiFormat }
        self.alternatives = alternatives
        self.initialValues = initialValues
        let rawFormat = initialValues[AgentSignInField.apiFormat.rawValue] ?? apiFormatField?.defaultValue
        selectedAPIFormat = rawFormat.flatMap(AgentOpenAICompatibleAPI.init(rawValue:)) ?? .chatCompletions
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        for (index, key) in keys.enumerated() {
            let field = UITextField.formField(
                placeholder: key.placeholder ?? (key.required ? key.field.title : String(localized: "\(key.field.title) (Optional)")),
                accessibilityLabel: key.field.title, text: initialValues[key.field.rawValue] ?? key.defaultValue,
                secure: key.secure, keyboard: key.field == .baseURL ? .URL : .asciiCapable,
                contentType: key.field == .baseURL ? .URL : nil, returnKey: index == keys.count - 1 ? .go : .next,
                onChange: { [weak self] in self?.updateSubmit() }, onReturn: { [weak self] in self?.advance(from: index) },
            )
            fields[key.field] = field
            fieldCells[key.field] = .formField(field)
        }
        updateSubmit()
        updateRows(animatingDifferences: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isSubmitting, let first = keys.first {
            fields[first.field]?.becomeFirstResponder()
        }
    }

    private func updateRows(animatingDifferences: Bool? = nil) {
        var sections: [FormSection] = keys.compactMap { key in
            guard let field = fields[key.field], let cell = fieldCells[key.field] else { return nil }
            return FormSection("field.\(key.field.rawValue)", header: key.field.title, rows: [
                .view("field.\(key.field.rawValue)", cell: cell) { [weak field] in field?.becomeFirstResponder() },
            ])
        }
        if let apiFormatField {
            sections.append(FormSection("field.\(apiFormatField.field.rawValue)", header: apiFormatField.field.title, rows: AgentOpenAICompatibleAPI.allCases.map { format in
                let isSelected = format == selectedAPIFormat
                var row = FormRow.checkmark("apiFormat.\(format.rawValue)", title: format.title, selected: isSelected) { [weak self] in
                    guard let self, !isSubmitting, selectedAPIFormat != format else { return }
                    selectedAPIFormat = format
                    updateRows()
                }
                if isSubmitting {
                    row.isEnabled = false
                    row.isSelectable = false
                    row.a11y = FormAccessibility(traits: isSelected ? [.button, .selected, .notEnabled] : [.button, .notEnabled])
                }
                return row
            }))
        }
        if !alternatives.isEmpty {
            sections.append(FormSection("methods", rows: alternatives.map { method in
                .action("method.\(method.rawValue)", title: method.switchTitle, enabled: !isSubmitting) { [weak self] in
                    if let self, !isSubmitting {
                        onSwitchMethod?(method)
                    }
                }
            }))
        }
        apply(sections, animatingDifferences: animatingDifferences)
    }

    private var values: [AgentSignInField: String] {
        // Preserve saved defaultModel while editing key/endpoint fields.
        var result: [AgentSignInField: String] = [:]
        if let defaultModel = initialValues[AgentSignInField.defaultModel.rawValue] {
            result[.defaultModel] = defaultModel
        }
        if apiFormatField != nil {
            result[.apiFormat] = selectedAPIFormat.rawValue
        }
        return result.merging(fields.mapValues { $0.text ?? "" }) { _, edited in edited }
    }

    @objc private dynamic var isReady: Bool {
        keys.allSatisfy { !$0.required || !(fields[$0.field]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @objc private dynamic func updateSubmit() {
        submitItem.isEnabled = isReady && !isSubmitting
        fields.values.forEach { $0.isEnabled = !isSubmitting }
    }

    @objc private dynamic func advance(from index: Int) {
        if index + 1 < keys.count {
            fields[keys[index + 1].field]?.becomeFirstResponder()
        } else {
            submit()
        }
    }

    @objc private dynamic func submit() {
        guard isReady, !isSubmitting else { return }
        view.endEditing(true)
        onSubmit?(values)
    }
}
