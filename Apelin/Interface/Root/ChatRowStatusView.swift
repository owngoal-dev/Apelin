import UIKit

final class ChatRowStatusView: UIView {
    enum Status {
        case working, unread
    }

    private static let dotDiameter: CGFloat = 10
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let dot = UIView()

    init() {
        super.init(frame: .zero)
        spinner.sizeToFit()
        frame.size = spinner.bounds.size
        isAccessibilityElement = false
        isUserInteractionEnabled = false
        spinner.frame = bounds
        dot.backgroundColor = .systemYellow
        dot.bounds.size = CGSize(width: Self.dotDiameter, height: Self.dotDiameter)
        dot.center = CGPoint(x: bounds.midX, y: bounds.midY)
        dot.layer.cornerRadius = Self.dotDiameter / 2
        addSubview(spinner)
        addSubview(dot)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    func show(_ status: Status?) {
        status == .working ? spinner.startAnimating() : spinner.stopAnimating()
        dot.isHidden = status != .unread
    }
}
