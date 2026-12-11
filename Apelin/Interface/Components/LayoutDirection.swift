import UIKit

extension CGRect {
    func mirrored(across span: CGRect) -> CGRect {
        var rect = self
        rect.origin.x = span.minX + span.maxX - maxX
        return rect
    }
}

extension UIView {
    var laysOutRightToLeft: Bool {
        effectiveUserInterfaceLayoutDirection == .rightToLeft
    }

    func directionalFrame(_ frame: CGRect, across span: CGRect? = nil) -> CGRect {
        laysOutRightToLeft ? frame.mirrored(across: span ?? bounds) : frame
    }

    func mirrorForLayoutDirection(_ subviews: [UIView]) {
        guard laysOutRightToLeft else { return }
        for subview in subviews {
            subview.center.x = bounds.minX + bounds.maxX - subview.center.x
        }
    }

    func directionalOffset(_ dx: CGFloat) -> CGFloat {
        laysOutRightToLeft ? -dx : dx
    }
}
