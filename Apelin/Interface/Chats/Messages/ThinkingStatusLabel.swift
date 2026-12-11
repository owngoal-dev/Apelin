import LitextAnimation
import UIKit

/// Activity summary title that rate-limits on-screen text transitions to 1 Hz and shimmers while thinking.
final class ThinkingStatusLabel: LTXAnimatableLabel {
    @objc dynamic var text: String? {
        didSet { requestText() }
    }

    @objc dynamic var onShownTextChange: ((_ animated: Bool) -> Void)?
    @objc private dynamic var shown: String?
    @objc private dynamic var shownIdentity: AnyHashable?
    @objc private dynamic var lastChange: Date = .distantPast
    private var pending: DispatchWorkItem?
    private let shimmer = ShimmerLayer()

    @objc dynamic var isThinking = false {
        didSet {
            if isThinking != oldValue {
                updateShimmer()
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        animator = LTXNumericTransitionAnimator()
        animationPolicy = LTXNumericTransitionAnimator.policy
        isSelectable = false
        isAccessibilityElement = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateShimmer),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil,
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    @objc private dynamic func requestText() {
        guard text != shown || pending != nil else { return }
        pending?.cancel()
        pending = nil
        let onSameRow = window != nil && shownIdentity == animationIdentity
        let wait = onSameRow ? lastChange.addingTimeInterval(1).timeIntervalSinceNow : -1
        guard wait > 0 else {
            show(animated: onSameRow)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pending = nil
            show(animated: window != nil)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    @objc private dynamic func show(animated: Bool) {
        shownIdentity = animationIdentity
        guard text != shown else { return }
        shown = text
        if animated {
            lastChange = Date()
        }
        updateText(animated: animated)
    }

    @objc private dynamic func updateText(animated: Bool) {
        let paragraph = NSMutableParagraphStyle()
        if laysOutRightToLeft {
            paragraph.alignment = .right
        }
        let animates = animated && !UIAccessibility.isReduceMotionEnabled
        setAttributedText(NSAttributedString(string: shown ?? "", attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body),
            .foregroundColor: layer.mask == nil ? UIColor.label.withAlphaComponent(0.5) : .label,
            .paragraphStyle: paragraph,
        ]), animated: animates)
        setNeedsLayout()
        onShownTextChange?(animates)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateText(animated: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = ceil(NSAttributedString(string: shown ?? "", attributes: [.font: UIFont.preferredFont(forTextStyle: .body)]).size().width)
        shimmer.fit(width: width, in: bounds, rightToLeft: laysOutRightToLeft)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateShimmer()
    }

    @objc private dynamic func updateShimmer() {
        shimmer.stop()
        let shimmers = isThinking && window != nil && !UIAccessibility.isReduceMotionEnabled
        if shimmers != (layer.mask != nil) {
            layer.mask = shimmers ? shimmer : nil
            updateText(animated: false)
        }
        if shimmers {
            shimmer.start()
        }
    }
}
