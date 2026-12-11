import Foundation

/// Smoothly climbs the displayed received-token figure toward the latest count.
struct TokenClimb: Equatable {
    static let running: TimeInterval = 5
    static let settling: TimeInterval = 0.5

    private(set) var target: Int
    private var start: Double
    private var startTime: TimeInterval
    private var duration: TimeInterval

    init(at value: Int) {
        target = value
        start = Double(value)
        startTime = 0
        duration = 0
    }

    func value(at time: TimeInterval) -> Double {
        let elapsed = time - startTime
        guard duration > 0, elapsed < duration else { return Double(target) }
        return start + (Double(target) - start) * max(0, elapsed) / duration
    }

    func figure(at time: TimeInterval) -> Int {
        Int(value(at: time).rounded(.down))
    }

    func hasArrived(at time: TimeInterval) -> Bool {
        value(at: time) >= Double(target)
    }

    mutating func aim(at count: Int, within duration: TimeInterval, at time: TimeInterval) {
        guard count != target || duration != self.duration else { return }
        let current = value(at: time)
        guard Double(count) >= current else {
            self = TokenClimb(at: count)
            return
        }
        start = current
        startTime = time
        target = count
        self.duration = duration
    }
}
