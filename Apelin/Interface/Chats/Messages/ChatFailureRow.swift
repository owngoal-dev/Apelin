import ListViewKit
import Litext
import UIKit

@MainActor
private func transcriptRowHeight(width: CGFloat, measure: (CGFloat) -> CGFloat) -> CGFloat {
    let insets = ChatMessageRow.insets(for: width)
    return insets.top + ceil(measure(max(1, width - insets.left - insets.right))) + insets.bottom
}

/// Selectable error row displaying a `ChatFailure`'s title and detail at the reading width.
final class ChatFailureRow: ListRowView {
    private let label = TextLabelView()
    private static let sizing = TextLabelView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        label.isSelectable = true
        label.delegate = ChatSelectionMenu.delegate
        label.isAccessibilityElement = true
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ message: ChatMessage) {
        guard let failure = message.failure else { return }
        label.attributedText = Self.text(of: failure)
        label.accessibilityLabel = failure.spoken
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        label.clearSelection()
        label.attributedText = NSAttributedString()
        label.accessibilityLabel = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: ChatMessageRow.insets(for: bounds.width))
    }

    static func height(for message: ChatMessage, width: CGFloat) -> CGFloat {
        guard let failure = message.failure else { return 0 }
        return transcriptRowHeight(width: width) {
            sizing.attributedText = text(of: failure)
            return sizing.sizeThatFits(CGSize(width: $0, height: 0)).height
        }
    }

    private static func text(of failure: ChatFailure) -> NSAttributedString {
        let body = UIFont.preferredFont(forTextStyle: .body)
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 2
        let text = NSMutableAttributedString(string: failure.title, attributes: [
            .font: UIFont.systemFont(ofSize: body.pointSize, weight: .semibold), .foregroundColor: UIColor.systemRed, .paragraphStyle: paragraph,
        ])
        if !failure.detail.isEmpty {
            text.append(NSAttributedString(string: "\n" + failure.detail, attributes: [
                .font: body, .foregroundColor: UIColor.secondaryLabel, .paragraphStyle: paragraph,
            ]))
        }
        return text
    }
}

/// Compacted-context divider row that opens the compaction summary when available.
final class ChatCompactionRow: ListRowView {
    @objc dynamic var onOpen: (() -> Void)?
    private let label = UILabel()
    @objc private dynamic var opensSummary = false
    private static let title = String(localized: "Compacted")

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label.withAlphaComponent(0.5)
        label.numberOfLines = 0
        label.text = Self.title
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = Self.title
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ message: ChatMessage) {
        opensSummary = !message.text.isEmpty
        accessibilityTraits = opensSummary ? .button : .staticText
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onOpen = nil
        opensSummary = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: ChatMessageRow.insets(for: bounds.width))
    }

    override func accessibilityActivate() -> Bool {
        guard opensSummary else { return false }
        open()
        return true
    }

    @objc private dynamic func open() {
        if opensSummary {
            onOpen?()
        }
    }

    static func height(for _: ChatMessage, width: CGFloat) -> CGFloat {
        transcriptRowHeight(width: width) {
            (title as NSString).boundingRect(
                with: CGSize(width: $0, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: UIFont.preferredFont(forTextStyle: .body)], context: nil,
            ).height
        }
    }
}
