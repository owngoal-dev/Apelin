import UIKit
import UniformTypeIdentifiers

/// Image album and document cards shared by user and assistant message rows.
final class MessageAttachmentsView: UIView {
    var onPreview: ((ComposerAttachment) -> Void)?
    var onPreviewImages: (([ComposerAttachment], UUID) -> Void)?
    @objc dynamic var onSizeChange: (() -> Void)?

    private let albumView = MessageAccentGradientView()
    private let albumContent = UIView()
    @objc private dynamic var tiles: [MessagePictureTile] = []
    @objc private dynamic var cards: [MessageDocumentCard] = []
    private var attachments: [ComposerAttachment] = []
    @objc private dynamic var requested: Set<UUID> = []
    @objc private dynamic var trailing = false
    @objc private dynamic var documentWidth: CGFloat = 350
    @objc private dynamic var previewHeight: CGFloat = 0
    @objc private dynamic var displayScale: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        for view in [albumView, albumContent] {
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
        }
        albumView.isHidden = true
        albumView.addSubview(albumContent)
        addSubview(albumView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    @objc dynamic func setLimits(documentWidth: CGFloat, previewHeight: CGFloat, displayScale: CGFloat) {
        guard self.documentWidth != documentWidth || self.previewHeight != previewHeight || self.displayScale != displayScale else { return }
        (self.documentWidth, self.previewHeight, self.displayScale) = (documentWidth, previewHeight, displayScale)
        setNeedsLayout()
    }

    func show(_ attachments: [ComposerAttachment], trailing: Bool, animated: Bool) {
        guard self.attachments != attachments || self.trailing != trailing else { return }
        if self.attachments.map(\.id) != attachments.map(\.id) {
            requested.removeAll()
        }
        self.attachments = attachments
        self.trailing = trailing
        refresh(animated: animated)
        for item in attachments where requested.insert(item.id).inserted {
            MessageAttachmentPreviews.shared.prepare(item) { [weak self] in
                guard let self, self.attachments.contains(where: { $0.id == item.id }) else { return }
                refresh(animated: true)
                onSizeChange?()
            }
        }
    }

    @objc private dynamic func refresh(animated: Bool) {
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            return UIView.performWithoutAnimation(updateContent)
        }
        UIView.transition(with: self, duration: 0.18, options: [.transitionCrossDissolve, .allowAnimatedContent]) {
            UIView.performWithoutAnimation {
                self.updateContent()
                self.layoutIfNeeded()
            }
        }
    }

    @objc private dynamic func updateContent() {
        let images = attachments.filter { MessageAttachmentPreviews.shared.image(for: $0) != nil }
        tiles.forEach { $0.removeFromSuperview() }
        tiles = images.map { attachment in
            let tile = MessagePictureTile(image: MessageAttachmentPreviews.shared.image(for: attachment), playsVideo: attachment.playsVideo)
            tile.accessibilityLabel = attachment.pictureLabel
            tile.accessibilityHint = String(localized: "Opens the attachment preview.")
            tile.addAction(UIAction { [weak self] _ in self?.onPreviewImages?(images, attachment.id) }, for: .touchUpInside)
            albumContent.addSubview(tile)
            return tile
        }
        albumView.isHidden = images.isEmpty
        cards.forEach { $0.removeFromSuperview() }
        cards = attachments.filter { MessageAttachmentPreviews.shared.image(for: $0) == nil }.map { item in
            let card = MessageDocumentCard(item: item)
            card.addAction(UIAction { [weak self] _ in self?.onPreview?(item) }, for: .touchUpInside)
            addSubview(card)
            return card
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let (size, frames) = Self.albumLayout(for: attachments, width: bounds.width, maxHeight: previewHeight, scale: displayScale)
        albumView.frame = directionalFrame(CGRect(x: trailing ? bounds.width - size.width : 0, y: 0, width: size.width, height: size.height))
        let radius = min(12, min(size.width, size.height) / 4)
        albumView.layer.cornerRadius = radius
        albumContent.layer.cornerRadius = max(0, radius - 1)
        albumContent.frame = albumView.bounds.insetBy(dx: 1, dy: 1)
        for (tile, frame) in zip(tiles, frames) {
            tile.frame = albumContent.directionalFrame(frame)
        }
        var y = size.height
        for card in cards {
            if y > 0 {
                y += ChatMarkdownView.blockSpacing
            }
            let cardSize = MessageDocumentCard.size(for: card.item, maxWidth: min(bounds.width, documentWidth), maxHeight: previewHeight)
            card.frame = directionalFrame(CGRect(x: trailing ? bounds.width - cardSize.width : 0, y: y, width: cardSize.width, height: cardSize.height))
            y += cardSize.height
        }
    }

    static func height(
        for attachments: [ComposerAttachment], width: CGFloat,
        documentWidth: CGFloat, previewHeight: CGFloat, displayScale: CGFloat,
    ) -> CGFloat {
        var height = albumLayout(for: attachments, width: width, maxHeight: previewHeight, scale: displayScale).size.height
        for item in attachments where MessageAttachmentPreviews.shared.image(for: item) == nil {
            if height > 0 {
                height += ChatMarkdownView.blockSpacing
            }
            height += MessageDocumentCard.size(for: item, maxWidth: min(width, documentWidth), maxHeight: previewHeight).height
        }
        return height
    }

    private static func albumLayout(
        for attachments: [ComposerAttachment], width: CGFloat, maxHeight: CGFloat, scale: CGFloat,
    ) -> (size: CGSize, frames: [CGRect]) {
        let previews = MessageAttachmentPreviews.shared
        let images = attachments.filter { previews.image(for: $0) != nil }
        let ratios = images.map { previews.image(for: $0).map { $0.size.width / max($0.size.height, 1) } ?? 1 }
        let naturalSizes = images.map { scale > 0 ? previews.pixelSize(for: $0).map { CGSize(width: $0.width / scale, height: $0.height / scale) } : nil }
        let frames = MessageImageLayout.frames(
            aspectRatios: ratios, naturalSizes: naturalSizes,
            width: max(0, min(540, width) - 2), maximumHeight: max(0, maxHeight - 2),
        )
        guard !frames.isEmpty else { return (.zero, []) }
        return (CGSize(width: (frames.map(\.maxX).max() ?? 0) + 2, height: (frames.map(\.maxY).max() ?? 0) + 2), frames)
    }
}

private final class MessagePictureTile: UIButton {
    private let picture = UIImageView()
    private let playMark: VideoPlayMark?

    init(image: UIImage?, playsVideo: Bool) {
        playMark = playsVideo ? VideoPlayMark() : nil
        super.init(frame: .zero)
        picture.image = image
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.isUserInteractionEnabled = false
        ([picture] + (playMark.map { [$0] } ?? [])).forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(image:playsVideo:)")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        picture.frame = bounds
        playMark?.place(in: bounds)
    }
}

private extension ComposerAttachment {
    /// Also a video the agent showed, which has no frames of its own.
    var playsVideo: Bool {
        video != nil || (text == nil && UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .movie) == true)
    }
}

private final class MessageDocumentCard: UIControl {
    let item: ComposerAttachment
    private let name = UILabel()
    private let excerpt = UILabel()
    private static let padding: CGFloat = 12
    private static let sizingExcerpt = UILabel()

    init(item: ComposerAttachment) {
        self.item = item
        super.init(frame: .zero)
        let bodyFont = UIFont.preferredFont(forTextStyle: .subheadline)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
        name.font = .systemFont(ofSize: bodyFont.pointSize, weight: .semibold)
        name.text = item.name
        name.lineBreakMode = .byTruncatingMiddle
        excerpt.font = bodyFont
        excerpt.textColor = .secondaryLabel
        excerpt.numberOfLines = 3
        excerpt.text = Self.previewText(item)
        for label in [name, excerpt] {
            label.isUserInteractionEnabled = false
            addSubview(label)
        }
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = item.name
        accessibilityHint = String(localized: "Opens the attachment preview.")
        updateBorder()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(item:)")
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.insetBy(dx: Self.padding, dy: Self.padding)
        let headerHeight = ceil(name.font.lineHeight)
        name.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: headerHeight)
        excerpt.frame = CGRect(x: content.minX, y: content.minY + headerHeight + 8, width: content.width, height: max(0, content.height - headerHeight - 8))
    }

    static func size(for item: ComposerAttachment, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let excerptFont = UIFont.preferredFont(forTextStyle: .subheadline)
        let nameFont = UIFont.systemFont(ofSize: excerptFont.pointSize, weight: .semibold)
        let preview = previewText(item)
        let nameWidth = (item.name as NSString).size(withAttributes: [.font: nameFont]).width
        let textWidth = ((preview ?? "") as NSString).size(withAttributes: [.font: excerptFont]).width
        let width = max(1, min(350, maxWidth, ceil(max(nameWidth, textWidth)) + padding * 2))
        let header = ceil(nameFont.lineHeight)
        guard let preview, !preview.isEmpty else { return CGSize(width: width, height: min(maxHeight, padding * 2 + header)) }
        sizingExcerpt.font = excerptFont
        sizingExcerpt.numberOfLines = 3
        sizingExcerpt.text = preview
        let textHeight = ceil(sizingExcerpt.sizeThatFits(CGSize(width: max(1, width - padding * 2), height: .greatestFiniteMagnitude)).height)
        return CGSize(width: width, height: min(maxHeight, padding * 2 + header + 8 + textHeight))
    }

    private static func previewText(_ item: ComposerAttachment) -> String? {
        item.text.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220)).split(separator: "\n", omittingEmptySubsequences: true).joined(separator: "\n") }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateBorder()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        updateBorder()
    }

    @objc private dynamic func updateBorder() {
        layer.borderColor = tintColor.resolvedColor(with: traitCollection).withAlphaComponent(0.15).cgColor
    }
}
