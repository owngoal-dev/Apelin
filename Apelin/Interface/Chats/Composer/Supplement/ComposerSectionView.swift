import UIKit

class ComposerSectionView: UIView {
    @objc dynamic var preferredHeight: CGFloat = 0 {
        didSet {
            guard preferredHeight != oldValue else { return }
            preferredHeightDidChange()
        }
    }

    required init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        initializeViews()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    @objc dynamic func initializeViews() {
        setNeedsLayout()
    }

    @objc dynamic func preferredHeightDidChange() {
        (superview as? ComposerSectionView)?.subviewHeightDidChange()
    }

    @objc dynamic func subviewHeightDidChange() {
        setNeedsLayout()
        if UIView.inheritedAnimationDuration == 0 {
            layoutIfNeeded()
        }
    }

    @objc dynamic func performAnimated(_ update: @escaping () -> Void) {
        if window != nil, !UIAccessibility.isReduceMotionEnabled {
            doWithAnimation(update)
        } else {
            UIView.performWithoutAnimation(update)
        }
    }
}
