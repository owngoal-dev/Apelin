import LitextAnimation
import UIKit

/// Trailing received-token counter ("653 ↓") that climbs smoothly with rolling monospaced digits.
final class ReceivedTokensView: UIView {
    private let symbol = UIImageView(image: UIImage(systemName: "arrow.down"))
    private let label = LTXAnimatableLabel()
    private var climb = TokenClimb(at: 0)
    private var shownFigure: Int?
    @objc private dynamic var timer: Timer?
    private static let color = UIColor.label.withAlphaComponent(0.5)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        symbol.tintColor = Self.color
        symbol.contentMode = .center
        label.animator = LTXNumericTransitionAnimator()
        label.animationPolicy = LTXNumericTransitionAnimator.policy
        label.isSelectable = false
        [label, symbol].forEach(addSubview)
        applyFont()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    @objc dynamic func show(_ tokens: Int, settles: Bool = false, animated: Bool = false, fromZero: Bool = false) {
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            timer?.invalidate()
            timer = nil
            climb = TokenClimb(at: tokens)
            draw(tokens, rolls: false)
            return
        }
        if fromZero {
            show(0)
        }
        climb.aim(at: tokens, within: settles ? TokenClimb.settling : TokenClimb.running, at: CACurrentMediaTime())
        tick()
    }

    @objc private dynamic func tick() {
        let now = CACurrentMediaTime()
        draw(climb.figure(at: now), rolls: true)
        if climb.hasArrived(at: now) {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    self.tick()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, timer != nil {
            show(climb.target)
        }
    }

    @objc dynamic static func spoken(_ tokens: Int) -> String {
        tokens == 1
            ? String(localized: "1 token received")
            : String(localized: "\(tokens.formatted(.number)) tokens received")
    }

    @objc dynamic var contentWidth: CGFloat {
        let figure = NSAttributedString(string: climb.target.formatted(.number), attributes: [.font: figureFont])
        return ceil(figure.size().width + 3 + symbol.intrinsicContentSize.width)
    }

    @objc dynamic var lineHeight: CGFloat {
        ceil(max(symbol.intrinsicContentSize.height, figureFont.lineHeight))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let symbolWidth = symbol.intrinsicContentSize.width
        let figureHeight = ceil(figureFont.lineHeight)
        symbol.frame = directionalFrame(CGRect(x: bounds.width - symbolWidth, y: 0, width: symbolWidth, height: bounds.height))
        label.frame = directionalFrame(CGRect(x: 0, y: ((bounds.height - figureHeight) / 2).rounded(), width: max(0, bounds.width - symbolWidth - 3), height: figureHeight))
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyFont()
    }

    @objc private dynamic var figureFont: UIFont {
        .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
    }

    @objc private dynamic func applyFont() {
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: figureFont)
        if let current = shownFigure {
            shownFigure = nil
            draw(current, rolls: false)
        }
        setNeedsLayout()
    }

    @objc private dynamic func draw(_ figure: Int, rolls: Bool) {
        guard figure != shownFigure else { return }
        shownFigure = figure
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = laysOutRightToLeft ? .left : .right
        paragraph.lineBreakMode = .byClipping
        let text = NSAttributedString(string: figure.formatted(.number), attributes: [
            .font: figureFont, .foregroundColor: Self.color, .paragraphStyle: paragraph,
        ])
        label.setAttributedText(text, animated: rolls && window != nil && !UIAccessibility.isReduceMotionEnabled)
    }
}
