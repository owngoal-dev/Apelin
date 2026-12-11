import Litext
import UIKit

/// Detail page for a single trace step (thought, tool call, or approval), updating as it streams.
final class TraceStepController: UIViewController {
    private struct ContentKey: Equatable {
        let source: String
        let callTitle: String?
        let size: UIContentSizeCategory
    }

    let stepID: UUID
    private var step: ChatMessage
    private let scrollView = UIScrollView()
    private let body = TextLabelView()
    private var key: ContentKey?
    private var measured: (width: CGFloat, height: CGFloat)?

    init(step: ChatMessage, title: String) {
        stepID = step.id
        self.step = step
        super.init(nibName: nil, bundle: nil)
        self.title = title
        body.isSelectable = true
        body.isAccessibilityElement = true
        body.accessibilityTraits = .staticText
        body.delegate = ChatSelectionMenu.delegate
        show(step)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:title:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        scrollView.alwaysBounceVertical = true
        scrollView.addSubview(body)
        view.addSubview(scrollView)
        setContentScrollView(scrollView)
    }

    func show(_ step: ChatMessage) {
        self.step = step
        let size = UIApplication.shared.preferredContentSizeCategory
        let next: ContentKey? = switch step.role {
        case .thinking: step.text.isEmpty ? nil : ContentKey(source: step.text, callTitle: nil, size: size)
        case .approval: step.approvalDetail.isEmpty ? nil : ContentKey(source: step.approvalDetail, callTitle: nil, size: size)
        default: step.detail.isEmpty ? nil : ContentKey(source: step.detail, callTitle: step.text, size: size)
        }
        guard next != key else { return }
        key = next
        measured = nil
        body.clearSelection()
        body.attributedText = next.map(Self.attributedText) ?? NSAttributedString()
        body.accessibilityLabel = body.attributedText.string
        viewIfLoaded?.setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        show(step)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let readable = view.readableContentGuide.layoutFrame
        guard readable.width > 0 else { return }
        let height = measured.flatMap { $0.width == readable.width ? $0.height : nil }
            ?? (key == nil ? 0 : ceil(body.sizeThatFits(CGSize(width: readable.width, height: 0)).height))
        measured = (readable.width, height)
        body.frame = CGRect(x: readable.minX, y: 16, width: readable.width, height: height)
        scrollView.contentSize = CGSize(width: view.bounds.width, height: height + 32)
    }

    private static func attributedText(for key: ContentKey) -> NSAttributedString {
        let bodyAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label]
        guard let title = key.callTitle else { return NSAttributedString(string: key.source, attributes: bodyAttrs) }
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold),
            .foregroundColor: UIColor.secondaryLabel,
        ]
        let result = NSMutableAttributedString()
        for (index, section) in ToolCallDetail(detail: key.source, title: title).sections.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n\n", attributes: bodyAttrs))
            }
            if let label = section.name {
                result.append(NSAttributedString(string: label + "\n", attributes: nameAttrs))
            }
            result.append(NSAttributedString(string: section.value, attributes: bodyAttrs))
        }
        return result
    }
}
