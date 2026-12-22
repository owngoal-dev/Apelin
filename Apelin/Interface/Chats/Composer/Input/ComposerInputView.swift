import UIKit

class ComposerInputView: ComposerSectionView, UITextViewDelegate {
    let textView = TextEditorView()
    private let font = UIFont.preferredFont(forTextStyle: .body)
    private let maxTextHeight: CGFloat = 200
    private let spacing: CGFloat = 10
    private let iconSide: CGFloat = 30
    private let placeholderLabel = UILabel()

    @objc private dynamic lazy var cameraButton = ComposerButton.icon("ComposerCamera", label: String(localized: "Camera")) { [weak self] in self?.onImport?(.camera) }
    @objc private dynamic lazy var moreButton = ComposerButton.icon("ComposerMore", label: String(localized: "More")) { [weak self] in self?.onMore?() }
    @objc private dynamic lazy var sendButton = ComposerButton.icon("ComposerSend", label: String(localized: "Send")) { [weak self] in self?.onSubmit?() }

    private enum LayoutStatus { case standard, preFocusText, editingText }

    private var layoutStatus: LayoutStatus = .standard {
        didSet {
            guard oldValue != layoutStatus else { return }
            setNeedsLayout()
        }
    }

    var onImport: ((ComposerImportAction) -> Void)?
    @objc dynamic var onMore: (() -> Void)?
    @objc dynamic var onBeginEditing: (() -> Void)?
    @objc dynamic var onSubmit: (() -> Void)?
    @objc dynamic var onTextChanged: ((String) -> Void)?
    @objc dynamic var onRecallLastMessage: (() -> Void)?

    @objc dynamic var hasAttachments = false {
        didSet {
            guard hasAttachments != oldValue else { return }
            switchToRequiredStatus()
        }
    }

    @objc private dynamic var textHeight: CGFloat = 0
    @objc private dynamic var lastMeasuredWidth: CGFloat = 0

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateReturnKeyType), name: .composerBehaviorChanged, object: nil)

        textView.font = font
        textView.delegate = self
        textView.showsVerticalScrollIndicator = false
        textView.showsHorizontalScrollIndicator = false
        textView.textColor = .label
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineBreakMode = .byTruncatingTail
        textView.textContainer.lineFragmentPadding = .zero
        textView.clipsToBounds = false
        textView.onSubmit = { [weak self] in self?.onSubmit?() }
        textView.onRecallLastMessage = { [weak self] in self?.onRecallLastMessage?() }
        textView.onImagePasted = { [weak self] in self?.onImport?(.image($0)) }
        textView.onVideosPasted = { [weak self] in self?.onImport?(.drop($0)) }
        textView.onLargeTextPasted = { [weak self] in self?.onImport?(.text($0)) }

        let placeholder = String(localized: "Ask anything")
        placeholderLabel.text = placeholder
        placeholderLabel.font = font
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.isAccessibilityElement = false
        textView.accessibilityLabel = placeholder

        [cameraButton, textView, placeholderLabel, moreButton, sendButton].forEach(addSubview)
        updateReturnKeyType()
        syncTextHeight(animated: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scaleHalf = CGAffineTransform(scaleX: 0.5, y: 0.5)
        [cameraButton, moreButton, sendButton].forEach { $0.transform = .identity }

        let trailingX = bounds.width - spacing - iconSide
        let bottomY = bounds.height - iconSide - spacing
        let isStandard = layoutStatus == .standard
        let isEditing = layoutStatus == .editingText
        let sendX = isEditing ? trailingX : bounds.width + spacing + (layoutStatus == .preFocusText ? spacing : 0)

        cameraButton.frame = CGRect(x: isStandard ? spacing : -spacing - iconSide, y: spacing, width: iconSide, height: iconSide)
        cameraButton.alpha = isStandard ? 1 : 0
        moreButton.frame = CGRect(x: trailingX, y: isEditing ? bottomY : spacing, width: iconSide, height: iconSide)
        moreButton.alpha = isEditing ? 0 : 1
        sendButton.frame = CGRect(x: sendX, y: isStandard ? spacing : bottomY, width: iconSide, height: iconSide)
        sendButton.alpha = isEditing ? 1 : 0

        let textMinX = isStandard ? cameraButton.frame.maxX + spacing : spacing
        textView.frame = CGRect(x: textMinX, y: (bounds.height - textHeight) / 2, width: max(0, trailingX - textMinX - spacing), height: textHeight)
        placeholderLabel.frame = textView.frame

        cameraButton.transform = layoutStatus == .preFocusText ? scaleHalf : .identity
        moreButton.transform = isEditing ? scaleHalf : .identity
        sendButton.transform = isEditing ? .identity : scaleHalf

        mirrorForLayoutDirection([cameraButton, textView, placeholderLabel, moreButton, sendButton])
        placeholderLabel.alpha = textView.text.isEmpty ? 1 : 0

        if textView.bounds.width > 0, textView.bounds.width != lastMeasuredWidth {
            lastMeasuredWidth = textView.bounds.width
            syncTextHeight(animated: false)
        }
    }

    @objc dynamic func showPanelState(_ open: Bool) {
        ComposerButton.setIcon(open ? "ComposerClose" : "ComposerMore", on: moreButton)
        moreButton.accessibilityLabel = open ? String(localized: "Close") : String(localized: "More")
    }

    @objc dynamic func set(text: String) {
        textView.text = text
        placeholderLabel.alpha = text.isEmpty ? 1 : 0
        switchToRequiredStatus()
        syncTextHeight(animated: true)
    }

    @objc dynamic func updateReturnKeyType() {
        textView.returnKeyType = ComposerBehavior.useConfirmationOnSend ? .default : .send
    }

    @objc dynamic func switchToRequiredStatus() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(switchToRequiredStatusEx), object: nil)
        perform(#selector(switchToRequiredStatusEx), with: nil, afterDelay: 0.1)
    }

    @objc private dynamic func switchToRequiredStatusEx() {
        let target: LayoutStatus = !textView.text.isEmpty || hasAttachments ? .editingText : textView.isFirstResponder ? .preFocusText : .standard
        guard target != layoutStatus else { return }
        doWithAnimation { self.layoutStatus = target }
    }

    @objc private dynamic func syncTextHeight(animated: Bool) {
        let width = textView.bounds.width > 0 ? textView.bounds.width : .greatestFiniteMagnitude
        let height = ceil(min(max(textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height, font.lineHeight), maxTextHeight))
        guard height != textHeight else { return }
        let apply = { [self] in
            textHeight = height
            preferredHeight = max(height, iconSide) + spacing * 2
            setNeedsLayout()
        }
        animated ? doWithAnimation(apply) : apply()
    }

    @objc private dynamic func notifyTextChange(_ text: String) {
        syncTextHeight(animated: true)
        onTextChanged?(text)
        switchToRequiredStatus()
    }

    @objc dynamic func textViewDidBeginEditing(_ textView: UITextView) {
        onBeginEditing?()
        notifyTextChange(textView.text)
    }

    @objc dynamic func textViewDidEndEditing(_ textView: UITextView) {
        textView.attributedText = NSAttributedString(string: textView.text ?? "", attributes: [.font: font, .foregroundColor: UIColor.label])
        notifyTextChange(textView.text)
    }

    @objc dynamic func textViewDidChange(_ textView: UITextView) {
        placeholderLabel.alpha = textView.text.isEmpty ? 1 : 0
        notifyTextChange(textView.text)
    }

    @objc dynamic func textView(_ textView: UITextView, editMenuForTextIn _: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: suggestedActions + [
            UIAction(title: String(localized: "Insert New Line")) { _ in textView.insertText("\n") },
            UIAction(title: String(localized: "Paste as Attachment"), attributes: UIPasteboard.general.hasStrings ? [] : [.disabled]) { [weak self] _ in self?.onImport?(.paste) },
            UIAction(title: String(localized: "More")) { [weak self] _ in self?.onMore?() },
        ])
    }

    @objc dynamic func textView(_ textView: UITextView, shouldChangeTextIn _: NSRange, replacementText text: String) -> Bool {
        if text == "\n", !ComposerBehavior.useConfirmationOnSend {
            textView.resignFirstResponder()
            onSubmit?()
            return false
        }
        return true
    }

    class TextEditorView: UITextView {
        @objc dynamic var onSubmit: () -> Void = {}
        @objc dynamic var onRecallLastMessage: () -> Void = {}
        @objc dynamic var onImagePasted: (UIImage) -> Void = { _ in }
        @objc dynamic var onVideosPasted: ([NSItemProvider]) -> Void = { _ in }
        @objc dynamic var onLargeTextPasted: (String) -> Void = { _ in }

        override var keyCommands: [UIKeyCommand]? {
            var commands = [UIKeyModifierFlags.alternate, [], .command].map {
                UIKeyCommand(input: "\r", modifierFlags: $0, action: #selector(handleReturn(_:)))
            }
            if text?.isEmpty != false {
                commands.append(UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(handleUpArrow)))
            }
            return commands
        }

        @objc private dynamic func handleUpArrow() {
            guard text?.isEmpty != false else { return }
            onRecallLastMessage()
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            action == #selector(paste(_:)) ? true : super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            if let image = UIPasteboard.general.image {
                onImagePasted(image)
                return
            }
            let videos = UIPasteboard.general.itemProviders.filter(ComposerAttachmentImport.isVideo)
            guard videos.isEmpty else {
                onVideosPasted(videos)
                return
            }
            if ComposerBehavior.pasteLargeTextContentAsFile, let text = UIPasteboard.general.string, text.count > ComposerBehavior.longPasteThreshold {
                onLargeTextPasted(text)
                return
            }
            super.paste(sender)
        }

        @objc private dynamic func handleReturn(_ command: UIKeyCommand) {
            if command.modifierFlags == .alternate || (command.modifierFlags.isEmpty && ComposerBehavior.useConfirmationOnSend) {
                insertText("\n")
            } else {
                onSubmit()
            }
        }
    }
}
