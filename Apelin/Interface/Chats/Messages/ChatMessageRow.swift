import ListViewKit
import Litext
import MarkdownView
import UIKit

/// User bubble row (trailing, accent-tinted) or assistant markdown row with optional attachments.
final class ChatMessageRow: ListRowView {
    static let horizontalPadding: CGFloat = 20
    static let readableWidth: CGFloat = 730

    @objc dynamic static func insets(for width: CGFloat) -> UIEdgeInsets {
        let side = max(horizontalPadding, ((width - readableWidth) / 2).rounded(.down))
        return UIEdgeInsets(top: ChatMarkdownView.blockSpacing / 2, left: side, bottom: ChatMarkdownView.blockSpacing / 2, right: side)
    }

    private static let textPadding: CGFloat = 12
    private static let actionBarHeight: CGFloat = 28
    private static let actionBarTopSpacing: CGFloat = 6
    private static let sizingMarkdown = ChatMarkdownView()
    private static let sizingLabel = TextLabelView()

    private let bubble = MessageAccentGradientView()
    private let senderLabel = UILabel()
    private let label = TextLabelView()
    private let markdownView = ChatMarkdownView()
    private let attachmentsView = MessageAttachmentsView()
    private let copyButton = ActionButton(frame: .zero)
    private let editButton = ActionButton(frame: .zero)

    @objc private dynamic var shownID: UUID?
    @objc private dynamic var markdownText: String?
    @objc private dynamic var finishesStreamWhenStill = false
    @objc private dynamic var revealObservation: NSKeyValueObservation?
    @objc private dynamic var isUser = false
    @objc private dynamic var showsActions = false
    @objc private dynamic var showsEditAction = false
    private var attachments: [ComposerAttachment] = []

    @objc dynamic var attachmentHeightLimit: CGFloat = 0 {
        didSet { setNeedsLayout() }
    }

    @objc dynamic var displayScale: CGFloat = 0 {
        didSet { setNeedsLayout() }
    }

    @objc dynamic var onAttachmentLayoutChanged: (() -> Void)?
    var onPreview: ((ComposerAttachment) -> Void)?
    var onPreviewImages: (([ComposerAttachment], UUID) -> Void)?
    @objc dynamic var onCopy: (() -> Void)?
    @objc dynamic var onEditAndResend: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        bubble.layer.cornerRadius = 12
        bubble.layer.cornerCurve = .continuous
        bubble.clipsToBounds = true
        bubble.isHidden = true
        senderLabel.font = .preferredFont(forTextStyle: .footnote)
        senderLabel.adjustsFontForContentSizeCategory = true
        senderLabel.textColor = .secondaryLabel
        senderLabel.lineBreakMode = .byTruncatingTail
        senderLabel.isHidden = true
        label.isSelectable = true
        label.delegate = ChatSelectionMenu.delegate
        label.isAccessibilityElement = true
        Self.configureActionButton(copyButton, symbol: "doc.on.doc", label: String(localized: "Copy Message")) { [weak self] in
            self?.onCopy?()
        }
        Self.configureActionButton(editButton, symbol: "pencil", label: String(localized: "Edit and Resend")) { [weak self] in
            self?.onEditAndResend?()
        }
        [bubble, senderLabel, label, markdownView, attachmentsView, copyButton, editButton].forEach(addSubview)
        markdownView.linkHandler = { [weak self] link, _, _ in
            let url: URL? = switch link {
            case let .url(value): value
            case let .string(value): URL(string: value)
            }
            guard let url, !ApelinLinkRouter.open(url, in: self?.window?.windowScene),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return }
            UIApplication.shared.open(url)
        }
        attachmentsView.onPreview = { [weak self] item in self?.onPreview?(item) }
        attachmentsView.onPreviewImages = { [weak self] items, selectedID in self?.onPreviewImages?(items, selectedID) }
        attachmentsView.onSizeChange = { [weak self] in self?.onAttachmentLayoutChanged?() }
        revealObservation = markdownView.streamLabel.observe(\.isAnimating) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, finishesStreamWhenStill, !markdownView.streamLabel.isAnimating else { return }
                finishesStreamWhenStill = false
                markdownView.isStreaming = false
            }
        }
    }

    private static func configureActionButton(_ button: UIButton, symbol: String, label: String, action: @escaping () -> Void) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        config.baseForegroundColor = .secondaryLabel
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        button.configuration = config
        button.accessibilityLabel = label
        button.isHidden = true
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        label.clearSelection()
        label.attributedText = NSAttributedString()
        label.accessibilityLabel = nil
        bubble.isHidden = true
        senderLabel.text = nil
        senderLabel.isHidden = true
        shownID = nil
        finishesStreamWhenStill = false
        markdownView.reset()
        markdownView.isStreaming = false
        markdownView.streamIdentity = nil
        markdownText = nil
        attachments = []
        attachmentsView.show([], trailing: false, animated: false)
        showsActions = false
        showsEditAction = false
        copyButton.isHidden = true
        editButton.isHidden = true
        copyButton.alpha = 1
        editButton.alpha = 1
        onAttachmentLayoutChanged = nil
        onPreview = nil
        onPreviewImages = nil
        onCopy = nil
        onEditAndResend = nil
    }

    func show(_ message: ChatMessage, isStreaming: Bool = false) {
        let isSameMessage = shownID == message.id
        isUser = message.role == .user
        label.attributedText = Self.attributedText(message.text)
        label.accessibilityLabel = message.text
        let waiting = isUser && message.isQueued
        let alpha: CGFloat = waiting ? 0.5 : 1
        let applyAlpha = { [self] in [bubble, label, senderLabel].forEach { $0.alpha = alpha } }
        if bubble.alpha != alpha, isSameMessage, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.25, animations: applyAlpha)
        } else {
            applyAlpha()
        }
        shownID = message.id
        label.accessibilityValue = waiting ? String(localized: "Waiting to Send") : nil
        bubble.isHidden = !isUser || message.text.isEmpty
        senderLabel.text = isUser ? message.sender : nil
        senderLabel.isHidden = senderLabel.text == nil
        label.isHidden = !isUser
        markdownView.isHidden = isUser
        if message.role == .assistant {
            let firstFill = markdownView.streamIdentity != AnyHashable(message.id)
            markdownView.streamIdentity = message.id
            let animates = !UIAccessibility.isReduceMotionEnabled
            finishesStreamWhenStill = !isStreaming && animates && !firstFill && markdownView.isStreaming
            if !finishesStreamWhenStill {
                markdownView.isStreaming = isStreaming && animates
            }
            if firstFill || markdownText != message.text {
                markdownText = message.text
                if firstFill || !markdownView.isStreaming {
                    markdownView.setMarkdown(message.text)
                } else {
                    markdownView.setContent(MarkdownContent(markdown: message.text, theme: markdownView.theme))
                }
            }
            if finishesStreamWhenStill, !markdownView.streamLabel.isAnimating {
                finishesStreamWhenStill = false
                markdownView.isStreaming = false
            }
        }
        attachments = message.attachments
        attachmentsView.show(attachments, trailing: isUser, animated: isSameMessage)
        showsActions = Self.showsActionBar(for: message)
        showsEditAction = isUser && showsActions
        let hideDuringStream = !isUser && isStreaming
        let canCopy = !message.text.isEmpty
        copyButton.isHidden = !showsActions || !canCopy
        editButton.isHidden = !showsEditAction
        let targetActionAlpha: CGFloat = (hideDuringStream || waiting) ? 0 : 1
        let applyActionAlpha = { [self] in
            copyButton.alpha = targetActionAlpha
            editButton.alpha = targetActionAlpha
            copyButton.isUserInteractionEnabled = targetActionAlpha > 0
            editButton.isUserInteractionEnabled = targetActionAlpha > 0
        }
        if isSameMessage, copyButton.alpha != targetActionAlpha, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2, animations: applyActionAlpha)
        } else {
            applyActionAlpha()
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.inset(by: Self.insets(for: bounds.width))
        let actionReservation = showsActions ? Self.actionBarTopSpacing + Self.actionBarHeight : 0
        let hasText = label.attributedText.length > 0
        let available = Self.textWidth(for: bounds.width, user: true)
        let textSize = isUser && hasText ? label.sizeThatFits(CGSize(width: available, height: 0)) : nil
        let documentWidth = isUser ? (textSize.map { ceil($0.width) } ?? available) + Self.textPadding * 2 : 350
        let attachmentWidth = isUser ? available + Self.textPadding * 2 : content.width
        attachmentsView.setLimits(documentWidth: documentWidth, previewHeight: attachmentHeightLimit, displayScale: displayScale)
        let attachmentHeight = MessageAttachmentsView.height(
            for: attachments, width: attachmentWidth,
            documentWidth: documentWidth, previewHeight: attachmentHeightLimit, displayScale: displayScale,
        )
        let gap = hasText && attachmentHeight > 0 ? ChatMarkdownView.blockSpacing : 0
        let buttonWidth: CGFloat = 32
        let buttonSpacing: CGFloat = 8
        if isUser {
            let textHeight = textSize.map { ceil($0.height) + Self.textPadding * 2 } ?? 0
            let senderLine = ceil(UIFont.preferredFont(forTextStyle: .footnote).lineHeight)
            senderLabel.textAlignment = laysOutRightToLeft ? .left : .right
            senderLabel.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: senderLine)
            let top = content.minY + (senderLabel.isHidden ? 0 : senderLine + 4)
            attachmentsView.frame = directionalFrame(CGRect(x: content.maxX - attachmentWidth, y: top, width: attachmentWidth, height: attachmentHeight))
            bubble.frame = directionalFrame(CGRect(x: content.maxX - documentWidth, y: top + attachmentHeight + gap, width: documentWidth, height: textHeight))
            label.frame = bubble.frame.insetBy(dx: Self.textPadding, dy: Self.textPadding)
            if showsActions {
                let actionY = top + attachmentHeight + gap + textHeight + Self.actionBarTopSpacing
                var rightEdge = content.maxX + 6
                if !editButton.isHidden {
                    editButton.frame = directionalFrame(CGRect(x: rightEdge - buttonWidth, y: actionY, width: buttonWidth, height: Self.actionBarHeight))
                    rightEdge -= buttonWidth + buttonSpacing
                }
                if !copyButton.isHidden {
                    copyButton.frame = directionalFrame(CGRect(x: rightEdge - buttonWidth, y: actionY, width: buttonWidth, height: Self.actionBarHeight))
                }
            }
        } else {
            let bodyHeight = max(0, content.height - actionReservation)
            let textHeight = hasText ? max(0, bodyHeight - attachmentHeight - gap) : 0
            markdownView.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: textHeight)
            markdownView.trackedScrollView = superview as? UIScrollView
            attachmentsView.frame = CGRect(x: content.minX, y: content.minY + textHeight + gap, width: content.width, height: attachmentHeight)
            if showsActions, !copyButton.isHidden {
                let actionY = content.minY + textHeight + gap + attachmentHeight + Self.actionBarTopSpacing
                copyButton.frame = directionalFrame(CGRect(x: content.minX - 6, y: actionY, width: buttonWidth, height: Self.actionBarHeight))
            }
        }
    }

    static func showsActionBar(for message: ChatMessage) -> Bool {
        switch message.role {
        case .user: !message.text.isEmpty || !message.attachments.isEmpty
        case .assistant: !message.text.isEmpty
        default: false
        }
    }

    static func height(
        for message: ChatMessage, width: CGFloat, maximumAttachmentHeight: CGFloat, displayScale: CGFloat,
    ) -> CGFloat {
        let user = message.role == .user
        let available = textWidth(for: width, user: user)
        var userTextSize: CGSize?
        let textHeight: CGFloat
        if message.text.isEmpty {
            textHeight = 0
        } else if user {
            sizingLabel.attributedText = attributedText(message.text)
            let size = sizingLabel.sizeThatFits(CGSize(width: available, height: 0))
            userTextSize = size
            textHeight = ceil(size.height) + textPadding * 2
        } else {
            sizingMarkdown.setMarkdown(message.text)
            textHeight = ceil(sizingMarkdown.boundingSize(for: available).height)
        }
        let insets = Self.insets(for: width)
        let attachmentWidth = user ? available + textPadding * 2 : max(1, width - insets.left - insets.right)
        let documentWidth = user ? (userTextSize.map { ceil($0.width) } ?? available) + textPadding * 2 : 350
        let attachmentHeight = MessageAttachmentsView.height(
            for: message.attachments, width: attachmentWidth,
            documentWidth: documentWidth, previewHeight: maximumAttachmentHeight, displayScale: displayScale,
        )
        let gap = textHeight > 0 && attachmentHeight > 0 ? ChatMarkdownView.blockSpacing : 0
        let senderHeight = user && message.sender != nil ? ceil(UIFont.preferredFont(forTextStyle: .footnote).lineHeight) + 4 : 0
        let actionsHeight = showsActionBar(for: message) ? actionBarTopSpacing + actionBarHeight : 0
        return senderHeight + textHeight + attachmentHeight + gap + actionsHeight + insets.top + insets.bottom
    }

    @objc private dynamic static func textWidth(for width: CGFloat, user: Bool) -> CGFloat {
        let insets = Self.insets(for: width)
        let available = width - insets.left - insets.right
        return max(user ? min(800, available - 40) - textPadding * 2 : available, 1)
    }

    @objc private dynamic static func attributedText(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label])
    }
}

/// Accent-tinted vertical gradient backed by `CAGradientLayer` so frame changes do not implicitly animate.
final class MessageAccentGradientView: UIView {
    override class var layerClass: AnyClass {
        CAGradientLayer.self
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let gradient = layer as! CAGradientLayer
        gradient.startPoint = CGPoint(x: 0.6, y: 0)
        gradient.endPoint = CGPoint(x: 0.4, y: 1)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        updateColors()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateColors()
    }

    @objc private dynamic func updateColors() {
        let accent = tintColor.resolvedColor(with: traitCollection)
        (layer as! CAGradientLayer).colors = [accent.withAlphaComponent(0.10).cgColor, accent.withAlphaComponent(0.15).cgColor]
    }
}

private final class ActionButton: UIButton {
    override func point(inside point: CGPoint, with _: UIEvent?) -> Bool {
        let dx = max(0, (44 - bounds.width) / 2)
        let dy = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
}
