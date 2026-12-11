import UIKit

final class ShimmerLayer: CAGradientLayer {
    override init() {
        super.init()
        startPoint = CGPoint(x: 0, y: 0.5)
        endPoint = CGPoint(x: 1, y: 0.5)
        colors = [UIColor.white.withAlphaComponent(0.5).cgColor, UIColor.white.cgColor, UIColor.white.withAlphaComponent(0.5).cgColor]
        locations = [0, 0, 0]
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    @objc dynamic func start() {
        let animation = CABasicAnimation(keyPath: "locations")
        animation.fromValue = [-0.4, -0.2, 0]
        animation.toValue = [1, 1.2, 1.4]
        animation.duration = 1.5
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        add(animation, forKey: "shimmer")
    }

    @objc dynamic func stop() {
        removeAllAnimations()
    }

    @objc dynamic func fit(width: CGFloat, in bounds: CGRect, rightToLeft: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let leading = CGRect(x: bounds.minX, y: bounds.minY, width: min(bounds.width, ceil(width)), height: bounds.height)
        frame = rightToLeft ? leading.mirrored(across: bounds) : leading
        startPoint = CGPoint(x: rightToLeft ? 1 : 0, y: 0.5)
        endPoint = CGPoint(x: rightToLeft ? 0 : 1, y: 0.5)
        CATransaction.commit()
    }
}
