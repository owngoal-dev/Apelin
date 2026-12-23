import ApelinCore
import SnapKit
import Then
import UIKit

/// Removes custom instructions for deleted projects when the catalog reloads.
enum CustomInstructionsUpkeep {
    static func removeGoneProjects() {
        let store = CustomInstructionsStore(root: DataFolder.app.root)
        Task.detached(priority: .utility) { store.removeGoneProjects() }
    }
}

/// Edits one scope of custom instructions (issue #74).
final class InstructionsEditorController: FormTableController, UITextViewDelegate {
    private let scope: InstructionsScope
    private let store = CustomInstructionsStore(root: DataFolder.app.root)
    @objc private dynamic var loaded: String?
    @objc private dynamic var saving = false
    private lazy var textView = PlaceholderTextView(
        placeholder: isProject ? String(localized: "How should your agent work in this project?") : String(localized: "How should your agent work in every chat?"),
        accessibilityLabel: isProject ? String(localized: "Project Instructions") : String(localized: "Custom Instructions"),
    )
    private let counter = UILabel.styled(style: .footnote, lines: 0)
    @objc private dynamic lazy var saveItem = UIBarButtonItem.text(String(localized: "Save")) { [weak self] in self?.save() }
    @objc private dynamic lazy var editorCell: UITableViewCell = {
        let stack = UIStackView.make([textView, counter], spacing: 8, alignment: .trailing)
        textView.snp.makeConstraints {
            $0.width.equalTo(stack)
            $0.height.greaterThanOrEqualTo(180)
        }
        counter.snp.makeConstraints { $0.width.lessThanOrEqualTo(stack) }
        return .formField(stack, minHeight: 180)
    }()

    init(scope: InstructionsScope) {
        self.scope = scope
        super.init()
    }

    @objc private dynamic var isProject: Bool {
        if case .project = scope {
            true
        } else {
            false
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isProject ? String(localized: "Project Instructions") : String(localized: "Custom Instructions")
        navigationItem.rightBarButtonItem = saveItem
        tableView.keyboardDismissMode = .interactive
        tableView.selfSizingInvalidation = .enabledIncludingConstraints
        textView.isEditable = false
        textView.delegate = self
        updateRows(clearable: false)
        updateControls()
        reloadText()
    }

    @objc private dynamic func updateRows(clearable: Bool) {
        let footer = isProject
            ? String(localized: "Your agent follows these in every chat in this project, ahead of your custom instructions for all chats. They can’t change approvals or Apelin’s rules.")
            : String(localized: "Your agent follows these in every chat, such as checking your assumptions before it starts. They can’t change approvals or Apelin’s rules.")
        var sections = [FormSection("editor", footer: footer, rows: [.view("text", cell: editorCell)])]
        if clearable {
            sections.append(FormSection("clear", rows: [
                .action("clear", title: String(localized: "Clear Instructions"), destructive: true) { [weak self] in
                    guard let self, let loaded, !saving else { return }
                    confirmClearingInstructions(project: isProject) { [weak self] in self?.write("", replacing: loaded) }
                },
            ]))
        }
        apply(sections, animatingDifferences: false)
    }

    @objc private dynamic func reloadText() {
        let (store, scope) = (store, scope)
        Task { [weak self] in
            do {
                let loaded = try await Task.detached { try store.load(scope) }.value
                guard let self else { return }
                self.loaded = loaded.text
                textView.text = loaded.text
                textView.isEditable = true
                updateRows(clearable: !loaded.text.isEmpty)
                updateControls()
                if loaded.setAside != nil {
                    presentNotice(title: "Instructions Couldn’t Be Read", message: "The previous copy was kept aside, so you can write your instructions again here.")
                }
            } catch { self?.presentNotice(title: "Unable to Load Instructions", message: "Go back and try again.") }
        }
    }

    @objc dynamic func textViewDidChange(_: UITextView) {
        updateControls()
    }

    @objc private dynamic func updateControls() {
        let draft = CustomInstructionsStore.Draft(textView.text ?? "")
        let count = draft.characterCount
        let limit = CustomInstructionsStore.maximumCharacters
        let bytes = draft.byteCount
        let byteLimit = CustomInstructionsStore.maximumTextBytes
        let byteUsage = String(localized: "\(bytes) of \(byteLimit) UTF-8 bytes")
        let valid = draft.validationError == nil
        counter.text = "\(count.formatted())/\(limit.formatted())\n\(byteUsage)"
        counter.textColor = valid ? .secondaryLabel : .systemRed
        counter.accessibilityLabel = String(localized: "\(count) of \(limit) characters") + "\n" + byteUsage
        counter.isHidden = loaded == nil
        saveItem.isEnabled = !saving && valid && loaded.map { $0 != draft.text } == true
        textView.updatePlaceholder()
    }

    @objc private dynamic func save() {
        if saveItem.isEnabled, let loaded {
            write(textView.text ?? "", replacing: loaded)
        }
    }

    @objc private dynamic func write(_ text: String, replacing previous: String) {
        guard !saving else { return }
        saving = true
        updateControls()
        view.endEditing(true)
        let (store, scope) = (store, scope)
        Task { [weak self] in
            do {
                try await Task.detached { try store.save(text, for: scope, replacing: previous) }.value
                self?.navigationController?.popViewController(animated: true)
            } catch {
                guard let self else { return }
                saving = false
                updateControls()
                presentInstructionsError(error)
            }
        }
    }
}

extension UIViewController {
    func confirmClearingInstructions(project: Bool, onConfirm: @escaping () -> Void) {
        presentConfirmation(
            title: "Clear Instructions?",
            message: project ? "Your agent will no longer follow these in this project." : "Your agent will no longer follow these in any chat.",
            confirmTitle: "Clear", destructive: true, onConfirm: onConfirm,
        )
    }

    func presentInstructionsError(_ error: Error) {
        if (error as? CustomInstructionsError) == .changed {
            presentNotice(title: "Instructions Changed", message: "These instructions were changed in another window. Reopen them to review the latest version before editing.")
        } else {
            presentNotice(title: "Unable to Save Instructions", message: "Your changes weren’t saved. Try again.")
        }
    }
}
