import ApelinProtocol
import UIKit

/// Per-model context window, max output, thinking level, and image overrides (#68, #91, #121).
final class ModelLimitsController: FormTableController {
    @objc dynamic var onSave: (() -> Void)?

    private let provider: AgentProvider
    private let model: String
    private let automatic: AgentModelLimits?
    private let catalogSupportsReasoning: Bool
    @objc private dynamic var reasoningEnabled: Bool
    private var images: Bool?
    private lazy var windowField = makeNumberField(title: String(localized: "Context Window"), value: savedLimits?.contextWindow, automatic: automatic?.contextWindow)
    private lazy var outputField = makeNumberField(title: String(localized: "Maximum Output"), value: savedLimits?.maxOutputTokens, automatic: automatic?.maxOutputTokens)
    private lazy var windowCell = UITableViewCell.formField(windowField)
    private lazy var outputCell = UITableViewCell.formField(outputField)
    private var savedLimits: AgentModelLimits? {
        ModelLimitsStore.limits(for: provider, model: model)
    }

    init(provider: AgentProvider, model: String, automatic: AgentModelLimits?, catalogSupportsReasoning: Bool) {
        self.provider = provider
        self.model = model
        self.automatic = automatic
        self.catalogSupportsReasoning = catalogSupportsReasoning
        reasoningEnabled = ModelLimitsStore.limits(for: provider, model: model)?.reasoning ?? catalogSupportsReasoning
        images = ModelLimitsStore.limits(for: provider, model: model)?.images
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = model
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = .text(String(localized: "Save")) { [weak self] in self?.saveLimits() }
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        windowField.addAction(UIAction { [weak self] _ in self?.updateOutputPlaceholder() }, for: .editingChanged)
        updateOutputPlaceholder()
        updateSections(animatingDifferences: false)
    }

    @objc private dynamic func updateSections(animatingDifferences: Bool = true) {
        let share = AgentContextBudget.automaticCompaction.formatted(.percent)
        var sections = [
            FormSection(
                "window", header: String(localized: "Context Window"),
                footer: String(localized: "The total tokens a model can process at once. Apelin compacts the chat when the context reaches \(share) of this window."),
                rows: [.view("window", cell: windowCell) { [weak self] in self?.windowField.becomeFirstResponder() }],
            ),
            FormSection(
                "output", header: String(localized: "Maximum Output"),
                footer: String(localized: "The maximum tokens one reply can use, including the model’s thinking. Leave a field empty to use the automatic value. A custom value cannot exceed what the server allows."),
                rows: [.view("output", cell: outputCell) { [weak self] in self?.outputField.becomeFirstResponder() }],
            ),
            FormSection(
                "thinking",
                footer: String(localized: "Shows the thinking level selector for this model in chat. Turn this on only for models that support reasoning effort."),
                rows: [.toggle("thinking", title: String(localized: "Thinking Levels"), isOn: reasoningEnabled) { [weak self] on in
                    self?.reasoningEnabled = on
                    self?.updateSections()
                }],
            ),
        ]
        // Trae's gate takes no images, so there is nothing to turn on.
        if ![.trae, .traeIntl].contains(provider) {
            sections.append(FormSection(
                "images",
                footer: String(localized: "Sends images to this model. When this is off, the model is told that an image was left out."),
                rows: [.toggle("images", title: String(localized: "Image Input"), isOn: images ?? automatic?.images ?? true) { [weak self] on in
                    guard let self else { return }
                    images = on == automatic?.images ? nil : on
                    updateSections()
                }],
            ))
        }
        if savedLimits != nil {
            sections.append(FormSection("reset", rows: [
                .action("reset", title: String(localized: "Reset to Automatic"), destructive: true) { [weak self] in
                    self?.resetToAutomatic()
                },
            ]))
        }
        apply(sections, animatingDifferences: animatingDifferences)
    }

    private func makeNumberField(title: String, value: Int?, automatic: Int?) -> UITextField {
        .formField(placeholder: Self.placeholder(automatic), accessibilityLabel: title, text: value.map(String.init), keyboard: .numberPad)
    }

    private static func placeholder(_ automatic: Int?) -> String {
        automatic.map { String(localized: "Automatic (\($0.formatted()))") } ?? String(localized: "Automatic")
    }

    @objc private dynamic func updateOutputPlaceholder() {
        let typed: Int? = if case let .success(window) = Self.number(in: windowField) {
            window.flatMap { AgentModelLimits.contextWindowRange.contains($0) ? $0 : nil }
        } else {
            nil
        }
        outputField.placeholder = Self.placeholder(AgentModelLimits.automaticOutput(automatic?.maxOutputTokens, window: typed))
    }

    private static func number(in field: UITextField) -> Result<Int?, Error> {
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",.'\u{2019}\u{066C}"))
        let scalars = (field.text ?? "").unicodeScalars.filter { !separators.contains($0) }
        guard !scalars.isEmpty else { return .success(nil) }
        var value = 0
        for scalar in scalars {
            guard scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue,
                  value <= (Int.max - Int(digit)) / 10
            else { return .failure(CocoaError(.formatting)) }
            value = value * 10 + Int(digit)
        }
        return .success(value)
    }

    @objc private dynamic func saveLimits() {
        view.endEditing(true)
        guard case let .success(window) = Self.number(in: windowField), case let .success(output) = Self.number(in: outputField) else {
            presentNotice(title: "Invalid Token Limit", message: "Enter a whole number of tokens, or leave the field empty to use the automatic value.")
            return
        }
        let reasoning: Bool? = reasoningEnabled == catalogSupportsReasoning ? nil : reasoningEnabled
        let limits = AgentModelLimits(contextWindow: window, maxOutputTokens: output, reasoning: reasoning, images: images)
        let automaticWindow = automatic?.contextWindow
        if let problem = limits.problems(automaticWindow: automaticWindow).first {
            presentNotice(title: "Invalid Token Limit", message: Self.message(problem))
            return
        }
        confirm(limits.warnings(automaticWindow: automaticWindow)[...]) { [weak self] in
            guard let self else { return }
            ModelLimitsStore.save(limits, for: provider, model: model)
            onSave?()
            navigationController?.popViewController(animated: true)
        }
    }

    @objc private dynamic func resetToAutomatic() {
        view.endEditing(true)
        ModelLimitsStore.save(nil, for: provider, model: model)
        onSave?()
        navigationController?.popViewController(animated: true)
    }

    private func confirm(_ warnings: ArraySlice<AgentModelLimits.Warning>, then save: @escaping () -> Void) {
        guard let warning = warnings.first else { save(); return }
        presentConfirmation(title: "Save Token Limits?", message: Self.message(warning), confirmTitle: "Save") { [weak self] in
            self?.confirm(warnings.dropFirst(), then: save)
        }
    }

    private static func message(_ problem: AgentModelLimits.Problem) -> String.LocalizationValue {
        switch problem {
        case .contextWindowOutOfRange:
            "Enter a context window between \(AgentModelLimits.contextWindowRange.lowerBound.formatted()) and \(AgentModelLimits.contextWindowRange.upperBound.formatted()) tokens."
        case .maxOutputOutOfRange:
            "Enter a maximum output between \(AgentModelLimits.maxOutputRange.lowerBound.formatted()) and \(AgentModelLimits.maxOutputRange.upperBound.formatted()) tokens."
        case .outputNotBelowWindow:
            "Enter a maximum output smaller than the context window."
        }
    }

    private static func message(_ warning: AgentModelLimits.Warning) -> String.LocalizationValue {
        switch warning {
        case .smallContextWindow:
            "Apelin sends its instructions and tools with every request, so a context window under \(AgentModelLimits.smallContextWindow.formatted()) tokens leaves little room for the chat."
        case .outputTakesMostOfWindow:
            "A maximum output above half the context window leaves little room for the chat, and Apelin will compact the chat sooner."
        case .smallMaxOutput:
            "A maximum output under \(AgentModelLimits.smallMaxOutput.formatted()) tokens may cut off longer replies and the model’s thinking."
        }
    }
}
