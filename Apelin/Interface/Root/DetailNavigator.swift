import SnapKit
import Then
import UIKit

final class DetailNavigator: UINavigationController {
    override func viewDidLoad() {
        super.viewDidLoad()
        viewControllers = [NothingSelectedController()]
        navigationBar.prefersLargeTitles = false
    }

    @objc dynamic func show(_ page: UIViewController) {
        guard topViewController !== page else { return }
        let fadePlaceholder = viewControllers.first is NothingSelectedController && !(page is NothingSelectedController)
        parent?.view.layoutIfNeeded()
        view.layoutIfNeeded()
        let placeholder = fadePlaceholder && view.window != nil && !UIAccessibility.isReduceMotionEnabled
            ? view.snapshotView(afterScreenUpdates: false) : nil

        UIView.performWithoutAnimation {
            setViewControllers([page], animated: false)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            page.view.layoutIfNeeded()
        }
        guard let placeholder else { return }
        placeholder.frame = view.bounds
        placeholder.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        placeholder.isUserInteractionEnabled = false
        placeholder.accessibilityElementsHidden = true
        view.addSubview(placeholder)
        UIView.animate(withDuration: 0.2, animations: { placeholder.alpha = 0 }, completion: { _ in placeholder.removeFromSuperview() })
    }
}

final class NothingSelectedController: UIViewController {
    private static let iconSide: CGFloat = 88
    private static let iconRadius = iconSide * 0.2237
    private let icon = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .pageBackground
        icon.layer.shadowColor = UIColor.black.cgColor
        icon.layer.shadowOpacity = 0.06
        icon.layer.shadowRadius = 4
        icon.layer.shadowOffset = CGSize(width: 0, height: 1)
        icon.isAccessibilityElement = true
        icon.accessibilityLabel = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        icon.accessibilityTraits = .image
        let image = UIImageView(image: UIImage(named: "AppIconMark")).then {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = Self.iconRadius
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        icon.addSubview(image)
        view.addSubview(icon)
        image.snp.makeConstraints { $0.edges.equalToSuperview() }
        icon.snp.makeConstraints { $0.center.equalTo(view.safeAreaLayoutGuide); $0.size.equalTo(Self.iconSide) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        icon.layer.shadowPath = UIBezierPath(roundedRect: icon.bounds, cornerRadius: Self.iconRadius).cgPath
    }
}
