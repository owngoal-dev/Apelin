import Then
import UIKit

/// Navigation controller for sheets that holds its initial preferred size across pushes.
final class SheetNavigationController: UINavigationController {
    private var heldSize: CGSize?

    @objc dynamic func holdPreferredContentSize(_ size: CGSize) {
        super.preferredContentSize = size
        heldSize = super.preferredContentSize
    }

    override var preferredContentSize: CGSize {
        get { heldSize ?? super.preferredContentSize }
        set { super.preferredContentSize = newValue }
    }
}

extension UIViewController {
    func presentAsFormSheet(_ viewController: SheetNavigationController, size: CGSize = CGSize(width: 555, height: 555), usesDetents: Bool = true) {
        viewController.modalPresentationStyle = .formSheet
        let window = viewIfLoaded?.window?.traitCollection ?? traitCollection
        if window.horizontalSizeClass == .compact, usesDetents {
            viewController.sheetPresentationController?.do {
                $0.detents = [.large()]
                $0.prefersGrabberVisible = true
                $0.prefersScrollingExpandsWhenScrolledToEdge = true
                $0.prefersEdgeAttachedInCompactHeight = true
                $0.widthFollowsPreferredContentSizeWhenEdgeAttached = true
            }
        } else if presentingViewController == nil {
            viewController.holdPreferredContentSize(size)
        }
        present(viewController, animated: true)
    }

    func presentPageAsFormSheet(_ page: UIViewController, openedAt deeper: UIViewController? = nil) {
        let navigation = SheetNavigationController(rootViewController: page)
        page.navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "xmark"),
            primaryAction: UIAction { [weak navigation] _ in navigation?.dismiss(animated: true) },
        ).then { $0.accessibilityLabel = String(localized: "Close") }
        if let deeper {
            navigation.pushViewController(deeper, animated: false)
        }
        presentAsFormSheet(navigation)
    }
}
