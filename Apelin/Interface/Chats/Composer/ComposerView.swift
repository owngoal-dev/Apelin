import UIKit

class ComposerView: ComposerSectionView {
    let approvalSection = ComposerApprovalSection()
    let modelBar = ComposerModelBar()
    let spacing: CGFloat = 10
    weak var delegate: Delegate?

    private let inputEditor = ComposerInputView()
    private let attachmentsBar = ComposerAttachmentsBar()
    private let controlPanel = ComposerControlPanel()
    private var currentDraft = ComposerDraft()
    private let dropContainer = DropView()
    @objc private dynamic var submissionID: UUID?
    @objc private dynamic lazy var fittingHeightConstraint = heightAnchor.constraint(equalToConstant: 0)

    private let cardView: UIView = {
        if #available(iOS 26, *) {
            let glass = UIGlassEffect()
            glass.isInteractive = true
            let view = UIVisualEffectView(effect: glass)
            view.clipsToBounds = true
            return view
        }
        let view = UIView()
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .light ? .white : .gray.withAlphaComponent(0.1) }
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.08
        view.layer.shadowRadius = 8
        view.layer.shadowOffset = .zero
        return view
    }()

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        fittingHeightConstraint.priority = .defaultHigh
        fittingHeightConstraint.isActive = true

        [cardView, approvalSection, attachmentsBar, inputEditor, modelBar, controlPanel, dropContainer].forEach(addSubview)
        for view in [cardView, dropContainer] {
            view.layer.cornerRadius = 16
            view.layer.cornerCurve = .continuous
        }
        dropContainer.clipsToBounds = true
        dropContainer.addInteraction(UIDropInteraction(delegate: self))

        inputEditor.onImport = { [weak self] in self?.delegate?.onComposerImport($0) }
        controlPanel.onImport = inputEditor.onImport
        inputEditor.onMore = { [weak self] in
            self?.endEditing(true)
            self?.controlPanel.toggle()
        }
        inputEditor.onBeginEditing = { [weak self] in
            self?.controlPanel.close()
            self?.delegate?.onComposerBeginEditing()
        }
        inputEditor.onSubmit = { [weak self] in self?.submitValues() }
        inputEditor.onRecallLastMessage = { [weak self] in self?.delegate?.onComposerRecallLastMessage() }
        inputEditor.onTextChanged = { [weak self] text in
            guard let self else { return }
            dropContainer.backgroundColor = .clear
            publishNewEditorStatus()
            if text.isEmpty {
                controlPanel.close()
            }
        }
        controlPanel.onOpenChanged = { [weak self] open in
            guard let self else { return }
            inputEditor.showPanelState(open)
            modelBar.setVisible(!approvalSection.isPresentingRequest && !open)
        }
        attachmentsBar.onRemove = { [weak self] id in
            guard let self else { return }
            currentDraft.attachments.removeAll { $0.id == id }
            attachmentsBar.show(currentDraft.attachments)
            publishNewEditorStatus()
        }
        attachmentsBar.onPreview = { [weak self] in self?.delegate?.onComposerPreviewAttachment($0) }
        subviewHeightDidChange()
    }

    @objc override dynamic func preferredHeightDidChange() {
        super.preferredHeightDidChange()
        guard fittingHeightConstraint.constant != preferredHeight else { return }
        fittingHeightConstraint.constant = preferredHeight
        hostingViewController?.view.layoutIfNeeded()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let presenting = approvalSection.isPresentingRequest
        for band in [attachmentsBar, inputEditor, controlPanel] {
            band.alpha = presenting ? 0 : 1
            band.isUserInteractionEnabled = !presenting
            band.accessibilityElementsHidden = presenting
        }

        let width = bounds.width - spacing * 2
        func place(_ band: ComposerSectionView, at y: CGFloat) -> CGFloat {
            band.frame = CGRect(x: spacing, y: y, width: width, height: band.preferredHeight)
            return band.preferredHeight > 0 ? band.frame.maxY + spacing : y
        }

        let inputHeight = place(inputEditor, at: place(attachmentsBar, at: spacing)) - spacing * 2
        cardView.frame = CGRect(x: spacing, y: spacing, width: width, height: presenting ? approvalSection.preferredHeight : inputHeight)
        approvalSection.frame = cardView.frame.insetBy(dx: ChatMarkdownView.blockSpacing, dy: 0)
        dropContainer.frame = cardView.frame
        if !(cardView is UIVisualEffectView) {
            cardView.layer.shadowPath = UIBezierPath(roundedRect: cardView.bounds, cornerRadius: 16).cgPath
        }

        var y = cardView.frame.maxY + spacing
        for band in [modelBar, controlPanel] {
            y = place(band, at: y)
        }
        preferredHeight = y - spacing
    }

    func showApproval(_ message: ChatMessage?) {
        if message != nil {
            inputEditor.endEditing(true)
            controlPanel.close()
        }
        approvalSection.show(message)
        modelBar.setVisible(!approvalSection.isPresentingRequest && !controlPanel.isOpen)
    }

    var draft: ComposerDraft {
        var draft = currentDraft
        draft.text = inputEditor.textView.text ?? ""
        return draft
    }

    func restore(draft: ComposerDraft) {
        submissionID = nil
        applyDraft(draft)
    }

    private func applyDraft(_ draft: ComposerDraft) {
        currentDraft = draft
        attachmentsBar.show(draft.attachments)
        inputEditor.hasAttachments = !draft.attachments.isEmpty
        controlPanel.close()
        inputEditor.set(text: draft.text)
    }

    @objc dynamic func beginEditing() {
        guard !approvalSection.isPresentingRequest else { return }
        inputEditor.textView.becomeFirstResponder()
    }

    func insertAttachment(_ attachment: ComposerAttachment) {
        currentDraft.attachments.append(attachment)
        attachmentsBar.show(currentDraft.attachments)
        publishNewEditorStatus()
    }

    @objc dynamic func submitValues() {
        var draft = draft
        draft.text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.text.isEmpty || !draft.attachments.isEmpty, submissionID == nil, let delegate else { return }
        if draft.text.isEmpty {
            draft.text = String(localized: "Added \(draft.attachments.count) attachments")
        }
        let id = UUID()
        submissionID = id
        delegate.onComposerSubmit(draft: draft) { [weak self] in
            guard let self, submissionID == id else { return }
            submissionID = nil
        }
        if submissionID == id {
            applyDraft(ComposerDraft())
            inputEditor.endEditing(true)
            setNeedsLayout()
            publishNewEditorStatus()
        }
    }

    @objc dynamic func publishNewEditorStatus() {
        inputEditor.hasAttachments = !currentDraft.attachments.isEmpty
        delegate?.onComposerUpdateDraft(draft)
    }

    private final class DropView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard bounds.contains(point) else { return super.hitTest(point, with: event) }
            return event.map { NSStringFromClass(type(of: $0)) == "UIDragEvent" } == true ? self : nil
        }
    }
}

extension ComposerView {
    protocol Delegate: AnyObject {
        func onComposerSubmit(draft: ComposerDraft, completion: @escaping @MainActor () -> Void)
        func onComposerUpdateDraft(_ draft: ComposerDraft)
        func onComposerBeginEditing()
        func onComposerImport(_ action: ComposerImportAction)
        func onComposerPreviewAttachment(_ attachment: ComposerAttachment)
        func onComposerRecallLastMessage()
    }
}

extension ComposerView.Delegate {
    func onComposerRecallLastMessage() {}
}

extension ComposerView: UIDropInteractionDelegate {
    @objc dynamic func dropInteraction(_: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        ComposerDropPolicy.accepts(session.items.map(\.itemProvider), fromThisApp: session.localDragSession != nil, inputCovered: approvalSection.isPresentingRequest)
    }

    @objc dynamic func dropInteraction(_: UIDropInteraction, sessionDidUpdate _: UIDropSession) -> UIDropProposal {
        guard !approvalSection.isPresentingRequest else {
            dropContainer.backgroundColor = .clear
            return .init(operation: .forbidden)
        }
        return .init(operation: .copy)
    }

    @objc dynamic func dropInteraction(_: UIDropInteraction, sessionDidEnter _: UIDropSession) {
        setDropHighlight(true)
    }

    @objc dynamic func dropInteraction(_: UIDropInteraction, sessionDidExit _: any UIDropSession) {
        setDropHighlight(false)
    }

    @objc dynamic func dropInteraction(_: UIDropInteraction, sessionDidEnd _: UIDropSession) {
        setDropHighlight(false)
    }

    @objc dynamic func dropInteraction(_: UIDropInteraction, performDrop session: any UIDropSession) {
        setDropHighlight(false)
        delegate?.onComposerImport(.drop(session.items.map(\.itemProvider)))
    }

    @objc private dynamic func setDropHighlight(_ active: Bool) {
        UIView.animate(withDuration: 0.25) { self.dropContainer.backgroundColor = active ? self.tintColor.withAlphaComponent(0.05) : .clear }
    }
}
