import UIKit

final class ComposerAttachmentsBar: ComposerSectionView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    @objc dynamic var onRemove: ((UUID) -> Void)?
    var onPreview: ((ComposerAttachment) -> Void)?
    private let inset: CGFloat = 10
    private var items: [ComposerAttachment] = []
    private let collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        let layout = collectionView.collectionViewLayout as! UICollectionViewFlowLayout
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = inset
        layout.sectionInset = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(AttachmentCell.self, forCellWithReuseIdentifier: "attachment")
        addSubview(collectionView)
    }

    func show(_ attachments: [ComposerAttachment]) {
        items = attachments
        collectionView.reloadData()
        preferredHeight = items.isEmpty ? 0 : 80 + inset
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        collectionView.frame = CGRect(x: 0, y: inset, width: bounds.width, height: 80)
    }

    @objc dynamic func collectionView(_: UICollectionView, numberOfItemsInSection _: Int) -> Int {
        items.count
    }

    @objc dynamic func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = items[indexPath.item]
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "attachment", for: indexPath) as! AttachmentCell
        cell.show(item)
        cell.remove = { [weak self] in self?.onRemove?(item.id) }
        return cell
    }

    @objc dynamic func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        onPreview?(items[indexPath.item])
    }

    @objc dynamic func collectionView(_: UICollectionView, layout _: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        CGSize(width: items[indexPath.item].pictureData != nil ? 80 : 240, height: 80)
    }
}

private final class AttachmentCell: UICollectionViewCell {
    private let imageView = UIImageView()
    private let playMark = VideoPlayMark()
    private let nameLabel = UILabel()
    private let textLabel = UILabel()
    private let deleteButton = UIButton(type: .system)
    @objc dynamic var remove: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .gray.withAlphaComponent(0.1)
        contentView.layer.cornerRadius = 10
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        textLabel.font = .systemFont(ofSize: 12)
        textLabel.textColor = .secondaryLabel
        textLabel.numberOfLines = 0
        deleteButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        deleteButton.accessibilityLabel = String(localized: "Remove Attachment")
        deleteButton.addAction(UIAction { [weak self] _ in self?.remove?() }, for: .touchUpInside)
        [imageView, playMark, nameLabel, textLabel, deleteButton].forEach(contentView.addSubview)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = String(localized: "Opens the attachment preview.")
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: String(localized: "Remove Attachment")) { [weak self] _ in
            self?.remove?()
            return true
        }]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ item: ComposerAttachment) {
        let picture = item.pictureData
        imageView.image = picture.flatMap(UIImage.init(data:))
        playMark.isHidden = item.video == nil || picture == nil
        nameLabel.text = picture != nil ? nil : item.name
        textLabel.text = picture != nil ? nil
            : item.text.map { String($0.replacingOccurrences(of: "\n", with: " ").prefix(500)) }
            ?? ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file)
        accessibilityLabel = item.pictureLabel
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageView.image = nil
        remove = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = contentView.bounds
        playMark.place(in: contentView.bounds)
        deleteButton.frame = contentView.directionalFrame(CGRect(x: bounds.width - 24, y: 4, width: 20, height: 20))
        nameLabel.frame = contentView.directionalFrame(CGRect(x: 4, y: 4, width: bounds.width - 32, height: 20))
        textLabel.frame = CGRect(x: 4, y: 28, width: bounds.width - 8, height: bounds.height - 32)
    }
}
