import QuartzCore
import UIKit

@MainActor
final class ListPacing {
    static let quietInterval: CFTimeInterval = 0.2

    private var startedAt: CFTimeInterval?
    @objc private dynamic var hasLoaded = false
    @objc private dynamic var awaitsFirstAnswer = false

    @objc dynamic func begin() {
        startedAt = CACurrentMediaTime()
    }

    @objc dynamic func beginLoad() {
        begin()
        if !hasLoaded {
            hasLoaded = true
            awaitsFirstAnswer = true
        }
    }

    @objc dynamic func animatesChange(in view: UIView) -> Bool {
        let now = CACurrentMediaTime()
        defer { startedAt = now }
        guard let startedAt, now - startedAt > Self.quietInterval else { return false }
        if awaitsFirstAnswer {
            awaitsFirstAnswer = false; return false
        }
        return view.window != nil && !UIAccessibility.isReduceMotionEnabled
    }
}
