import UIKit

extension UIView {
    var hostingViewController: UIViewController? {
        var next: UIResponder? = self
        while let current = next {
            if let controller = current as? UIViewController {
                return controller
            }
            next = current.next
        }
        return nil
    }

    func doWithAnimation(duration: TimeInterval = 0.5, _ execute: @escaping () -> Void, completion: @escaping () -> Void = {}) {
        let root = window ?? self
        let nested = UIView.inheritedAnimationDuration > 0
        if !nested {
            root.layoutIfNeeded()
        }
        UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 1.0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            execute()
            if !nested {
                root.layoutIfNeeded()
            }
        } completion: { _ in completion() }
    }

    /// Shows or hides this view where another takes its place without cross-fading during a layout spring.
    func handOver(visible: Bool) {
        let alpha: CGFloat = visible ? 1 : 0
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { self.alpha = alpha; return }
        UIView.animate(
            withDuration: visible ? 0.2 : 0.1, delay: visible ? 0.15 : 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction, .overrideInheritedDuration, .overrideInheritedCurve],
        ) { self.alpha = alpha }
    }
}
