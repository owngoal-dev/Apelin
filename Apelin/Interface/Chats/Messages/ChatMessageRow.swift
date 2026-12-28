import ListViewKit
import Litext
import MarkdownView
import UIKit

/// User bubble row (trailing, accent-tinted) or assistant markdown row with optional attachments.
final class ChatMessageRow: ListRowView, UIContextMenuInteractionDelegate {
    static let horizontalPadding: CGFloat = 20
    static let readableWidth: CGFloat = 730

    @objc dynamic static func insets(for width: CGFloat) -> UIEdgeInsets {
        let side = max(horizontalPadding, ((width - readableWidth) / 2).rounded(.down))
        return UIEdgeInsets(top: ChatMarkdownView.blockSpacing / 2, left: side, bottom: ChatMarkdownView.blockSpacing / 2, right: side)
    }

    private static let textPadding: CGFloat = 12
    private static let sizingMarkdown = ChatMarkdownView()
    private static let sizingLabel = TextLabelView()

    let contentView = UIView()
    private let bubble = MessageAccentGradientView()
    private let senderLabel = UILabel()
    private let label = TextLabelView()
    private let markdownView = ChatMarkdownView()
    private let attachmentsView = MessageAttachmentsView()

    @objc private dynamic var shownID: UUID?
    @objc private dynamic var markdownText: String?
    @objc private dynamic var finishesStreamWhenStill = false
    @objc private dynamic var revealObservation: NSKeyValueObservation?
    @objc private dynamic var isUser = false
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
    var contextMenuProvider: ((CGPoint) -> UIMenu?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        contentView.isUserInteractionEnabled = true
        contentView.addInteraction(UIContextMenuInteraction(delegate: self))
        addSubview(contentView)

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
        [bubble, senderLabel, label, markdownView, attachmentsView].forEach(contentView.addSubview)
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

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        contextMenuProvider = nil
        var queue = subviews
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue.append(contentsOf: view.subviews)
            (view as? TextLabelView)?.clearSelection()
        }
        label.attributedText = NSAttributedString()
        label.accessibilityLabel = nil
        label.accessibilityValue = nil
        [bubble, label, senderLabel].forEach { $0.alpha = 1 }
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
        onAttachmentLayoutChanged = nil
        onPreview = nil
        onPreviewImages = nil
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
        setNeedsLayout()
    }

    /// A right click belongs to the row's context menu unless it lands on a text
    /// selection. Selectable labels otherwise take it: they select the word under
    /// the pointer and open the system text menu, which hides the row's actions.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        guard event?.buttonMask == .secondary,
              let view,
              let label = enclosingTextLabel(of: view),
              !label.selectionContains(point, from: self)
        else { return view }
        return contentView
    }

    private func enclosingTextLabel(of view: UIView) -> TextLabelView? {
        var current: UIView? = view
        while let candidate = current, candidate !== self {
            if let label = candidate as? TextLabelView {
                return label
            }
            current = candidate.superview
        }
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let insets = Self.insets(for: bounds.width)
        contentView.frame = CGRect(
            x: insets.left,
            y: insets.top,
            width: max(0, bounds.width - insets.left - insets.right),
            height: max(0, bounds.height - insets.top - insets.bottom),
        )
        let content = contentView.bounds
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
        if isUser {
            let textHeight = textSize.map { ceil($0.height) + Self.textPadding * 2 } ?? 0
            let senderLine = ceil(UIFont.preferredFont(forTextStyle: .footnote).lineHeight)
            senderLabel.textAlignment = contentView.laysOutRightToLeft ? .left : .right
            senderLabel.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: senderLine)
            let top = content.minY + (senderLabel.isHidden ? 0 : senderLine + 4)
            attachmentsView.frame = contentView.directionalFrame(CGRect(x: content.maxX - attachmentWidth, y: top, width: attachmentWidth, height: attachmentHeight))
            bubble.frame = contentView.directionalFrame(CGRect(x: content.maxX - documentWidth, y: top + attachmentHeight + gap, width: documentWidth, height: textHeight))
            label.frame = bubble.frame.insetBy(dx: Self.textPadding, dy: Self.textPadding)
        } else {
            let textHeight = hasText ? max(0, content.height - attachmentHeight - gap) : 0
            markdownView.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: textHeight)
            markdownView.trackedScrollView = superview as? UIScrollView
            attachmentsView.frame = CGRect(x: content.minX, y: content.minY + textHeight + gap, width: content.width, height: attachmentHeight)
        }
    }

    // MARK: - UIContextMenuInteractionDelegate

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let menu = contextMenuProvider?(location) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: { [weak self] in
            guard let self else { return nil }
            let size = contentView.bounds.size
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                  let snapshot = contentView.snapshotView(afterScreenUpdates: false)
            else { return nil }
            let controller = UIViewController()
            controller.preferredContentSize = CGSize(width: size.width + 16, height: size.height + 16)
            controller.view.backgroundColor = .pageBackground
            controller.view.clipsToBounds = true
            controller.view.addSubview(snapshot)
            snapshot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                snapshot.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 8),
                snapshot.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -8),
                snapshot.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 8),
                snapshot.heightAnchor.constraint(equalTo: snapshot.widthAnchor, multiplier: size.height / size.width),
            ])
            return controller
        }, actionProvider: { _ in
            menu
        })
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
        return senderHeight + textHeight + attachmentHeight + gap + insets.top + insets.bottom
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

extension TextLabelView {
    /// Whether `point`, in `view`'s coordinates, lands on the selection this
    /// label takes part in.
    ///
    /// The cells of a Markdown table share one `TextSelectionGroup`, so the
    /// part of the selection under the point can sit in another cell, and
    /// clearing any member clears the whole group.
    func selectionContains(_ point: CGPoint, from view: UIView) -> Bool {
        let holders = selectionGroup?.selectedSegments.map(\.label) ?? [self]
        return holders.contains { label in
            label.selectionContains(label.convert(point, from: view))
        }
    }
}
