import Then
import UIKit

final class ProgressRing: UIView {
    enum Appearance: Equatable {
        case waiting, progress(Double), working(Double), skipped, glyph(String)
    }

    static let diameter: CGFloat = 26
    private static let lineWidth: CGFloat = 3

    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private let glyph = UIImageView()
    private(set) var appearance = Appearance.waiting

    override init(frame: CGRect) {
        super.init(frame: frame)
        for layer in [track, arc] {
            layer.fillColor = nil
            layer.lineWidth = Self.lineWidth
            self.layer.addSublayer(layer)
        }
        arc.lineCap = .round
        arc.strokeEnd = 0
        glyph.contentMode = .scaleAspectFit
        glyph.alpha = 0
        glyph.preferredSymbolConfiguration = .init(pointSize: Self.diameter - 4, weight: .semibold)
        addSubview(glyph)
        recolor()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.diameter, height: Self.diameter)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glyph.frame = bounds
        let path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: min(bounds.width, bounds.height) / 2 - Self.lineWidth / 2, startAngle: -.pi / 2, endAngle: .pi * 3 / 2, clockwise: true).cgPath
        for layer in [track, arc] {
            layer.frame = bounds
            layer.path = path
        }
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        recolor()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        recolor()
    }

    @objc private dynamic func recolor() {
        track.strokeColor = UIColor.secondaryLabel.withAlphaComponent(0.2).resolvedColor(with: traitCollection).cgColor
        arc.strokeColor = tintColor.resolvedColor(with: traitCollection).cgColor
        glyph.tintColor = tintColor
    }

    func set(_ next: Appearance, animated: Bool) {
        guard next != appearance else { return }
        appearance = next
        let (fraction, showsRing, spins): (CGFloat, Bool, Bool) = switch next {
        case .waiting, .skipped: (0, true, false)
        case let .progress(value): (CGFloat(min(max(value, 0), 1)), true, false)
        case let .working(value): (CGFloat(min(max(value, 0.25), 0.9)), true, true)
        case .glyph: (0, false, false)
        }
        if case let .glyph(name) = next {
            glyph.image = UIImage(systemName: name)
        }
        track.lineDashPattern = next == .skipped ? [2, 4] : nil

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        arc.strokeEnd = fraction
        for layer in [track, arc] {
            layer.opacity = showsRing ? 1 : 0
        }
        CATransaction.commit()

        if spins, arc.animation(forKey: "spin") == nil {
            arc.removeAnimation(forKey: "land")
            arc.add(CABasicAnimation(keyPath: "transform.rotation.z").then {
                $0.byValue = CGFloat.pi * 2
                $0.duration = 1
                $0.repeatCount = .infinity
                $0.isRemovedOnCompletion = false
            }, forKey: "spin")
        } else if !spins, arc.animation(forKey: "spin") != nil {
            let angle = (arc.presentation()?.value(forKeyPath: "transform.rotation.z") as? CGFloat) ?? 0
            arc.removeAnimation(forKey: "spin")
            if animated {
                let target: CGFloat = angle > 0 ? .pi * 2 : 0
                arc.add(CABasicAnimation(keyPath: "transform.rotation.z").then {
                    $0.fromValue = angle
                    $0.toValue = target
                    $0.duration = Double((target - angle) / (.pi * 2))
                    $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
                }, forKey: "land")
            }
        }

        let shrunk = CGAffineTransform(scaleX: 0.6, y: 0.6)
        let settle = {
            self.glyph.alpha = showsRing ? 0 : 1
            self.glyph.transform = showsRing ? shrunk : .identity
        }
        if animated, case .glyph = next {
            glyph.transform = shrunk
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.6, initialSpringVelocity: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: settle)
        } else {
            settle()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, case .working = appearance else { return }
        let working = appearance
        appearance = .waiting
        set(working, animated: false)
    }
}
