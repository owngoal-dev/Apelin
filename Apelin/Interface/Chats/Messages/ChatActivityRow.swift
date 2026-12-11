import ListViewKit
import UIKit

/// Transcript activity summary row that opens `TraceController`, with live token counter and newest-call banner.
final class ChatActivityRow: ListRowView {
    @objc dynamic var onToggle: (() -> Void)?
    private let header = ThinkingStatusLabel()
    private let titleView = UIView()
    private let titleMask = CALayer()
    private let titleFade = CAGradientLayer()
    private let titleRest = CALayer()
    private let received = ReceivedTokensView()
    private let bannerView = ToolCallBannerView()
    @objc private dynamic var shownID: UUID?
    @objc private dynamic var showsReceived = false
    private static let sizingHeader = ThinkingStatusLabel()
    private static let bannerSpacing: CGFloat = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleView.addSubview(header)
        titleFade.colors = [UIColor.black.cgColor, UIColor.black.cgColor]
        titleRest.backgroundColor = UIColor.black.cgColor
        titleMask.addSublayer(titleFade)
        titleMask.addSublayer(titleRest)
        received.isHidden = true
        [titleView, received, bannerView].forEach(addSubview)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggle)))
        header.onShownTextChange = { [weak self] _ in self?.setNeedsLayout() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ message: ChatMessage) {
        let isSameMessage = shownID == message.id
        shownID = message.id
        header.animationIdentity = message.id
        header.text = message.activityTitle
        isAccessibilityElement = false
        header.accessibilityLabel = message.activityTitle
        let opensTrace = message.role.isActivity && message.role != .tool
        header.accessibilityTraits = opensTrace ? .button : .staticText
        header.accessibilityCustomActions = opensTrace
            ? [UIAccessibilityCustomAction(name: String(localized: "View Thoughts")) { [weak self] _ in
                self?.onToggle?()
                return true
            }]
            : nil
        header.accessibilityValue = message.receivedTokens.map(ReceivedTokensView.spoken)
        showReceived(message.receivedTokens, settles: message.receivedSettles, animated: isSameMessage)
        bannerView.show(message.role.isThinking ? message.banner : nil, animated: isSameMessage)
        header.isThinking = message.role.isThinking
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        header.isThinking = false
        header.animationIdentity = nil
        header.text = nil
        header.accessibilityValue = nil
        showsReceived = false
        received.layer.removeAllAnimations()
        setTitleFade(false, animated: false)
        hideReceived()
        bannerView.show(nil, animated: false)
        onToggle = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.inset(by: ChatMessageRow.insets(for: bounds.width))
        let textWidth = max(1, content.width)
        let scale = max(traitCollection.displayScale, 1)
        let px: (CGFloat) -> CGFloat = { ($0 * scale).rounded() / scale }
        let height = ceil(header.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        titleView.frame = CGRect(x: px(content.minX), y: px(content.minY), width: px(textWidth), height: px(height))
        header.frame = titleView.bounds
        layoutReceived(in: content)
        if !bannerView.isHidden {
            bannerView.frame = CGRect(x: 0, y: titleView.frame.maxY + Self.bannerSpacing, width: bounds.width, height: ToolCallBannerView.height)
        }
    }

    @objc private dynamic func layoutReceived(in content: CGRect) {
        guard !received.isHidden else { return }
        let line = ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight)
        let height = received.lineHeight
        received.frame = CGRect(x: content.minX, y: titleView.frame.minY + ((line - height) / 2).rounded(), width: content.width, height: height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bounds = titleView.bounds
        titleMask.frame = bounds
        titleFade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: min(line, bounds.height))
        titleRest.frame = CGRect(x: 0, y: titleFade.frame.maxY, width: bounds.width, height: max(0, bounds.height - titleFade.frame.maxY))
        let width = max(bounds.width, 1)
        let end = min(max((bounds.width - received.contentWidth - 6) / width, 0), 1)
        titleFade.locations = [NSNumber(value: Double(max(end - 20 / width, 0))), NSNumber(value: Double(end))]
        titleFade.startPoint = CGPoint(x: laysOutRightToLeft ? 1 : 0, y: 0.5)
        titleFade.endPoint = CGPoint(x: laysOutRightToLeft ? 0 : 1, y: 0.5)
        CATransaction.commit()
    }

    @objc private dynamic func setTitleFade(_ fades: Bool, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.2)
        titleFade.colors = [UIColor.black.cgColor, (fades ? UIColor.clear : .black).cgColor]
        CATransaction.commit()
    }

    @objc private dynamic func hideReceived() {
        received.isHidden = true
        received.alpha = 1
        titleView.layer.mask = nil
    }

    private func showReceived(_ tokens: Int?, settles: Bool, animated: Bool) {
        if let tokens {
            received.show(tokens, settles: settles, animated: animated, fromZero: !showsReceived)
        }
        let shows = tokens != nil
        guard shows != showsReceived else { return }
        showsReceived = shows
        let moves = animated && window != nil && !UIAccessibility.isReduceMotionEnabled
        received.layer.removeAllAnimations()
        if shows {
            received.isHidden = false
            titleView.layer.mask = titleMask
            setNeedsLayout()
            layoutIfNeeded()
        }
        setTitleFade(shows, animated: moves)
        guard moves else {
            received.alpha = 1
            if !shows {
                hideReceived()
            }
            return
        }
        if shows {
            received.alpha = 0
        }
        UIView.animate(withDuration: 0.2) {
            self.received.alpha = shows ? 1 : 0
        } completion: { _ in
            if !self.showsReceived {
                self.hideReceived()
            }
        }
    }

    static func height(for message: ChatMessage, width: CGFloat) -> CGFloat {
        let insets = ChatMessageRow.insets(for: width)
        sizingHeader.text = message.activityTitle
        let headerHeight = ceil(sizingHeader.sizeThatFits(CGSize(width: max(1, width - insets.left - insets.right), height: .greatestFiniteMagnitude)).height)
        return headerHeight + insets.top + insets.bottom + (message.role.isThinking && message.banner != nil ? bannerSpacing + ToolCallBannerView.height : 0)
    }

    @objc private dynamic func toggle() {
        onToggle?()
    }
}
