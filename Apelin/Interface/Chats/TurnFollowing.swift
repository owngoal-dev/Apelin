import ApelinProtocol
import CoreGraphics
import Foundation

/// Auto-scroll policy while a turn streams: slow replies follow to the bottom;
/// fast replies stop once the turn's user message reaches the top inset.
enum TurnFollowing {
    static let fastTokensPerSecond = 50.0
    static let paceWindow: TimeInterval = 1

    static func turnMessage(in rows: [ChatMessage]) -> UUID? {
        rows.last { $0.role == .user && !$0.isQueued }?.id
    }

    static func replyTokens(in rows: [ChatMessage], after message: UUID) -> Double {
        guard let start = rows.lastIndex(where: { $0.id == message }) else { return 0 }
        return rows[rows.index(after: start)...].filter { $0.role == .assistant }.reduce(0) { $0 + TokenEstimate.tokens(in: $1.text) }
    }

    static func move(pace: Pace, offset: CGFloat, latest: CGFloat, messageTop: CGFloat, topInset: CGFloat) -> Move {
        guard pace.isFast else { return .latest }
        let limit = messageTop - topInset
        return latest < limit ? .latest : .stop(max(offset, limit))
    }

    enum Move: Equatable {
        case latest, stop(CGFloat)
    }

    struct Pace {
        private var first: (time: TimeInterval, tokens: Double)?
        private var last: (time: TimeInterval, tokens: Double)?

        mutating func observe(tokens: Double, at time: TimeInterval) {
            guard tokens > 0 else { return }
            let sample = (time, tokens)
            first = first ?? sample
            last = sample
        }

        var tokensPerSecond: Double? {
            guard let first, let last, last.time - first.time >= TurnFollowing.paceWindow else { return nil }
            return (last.tokens - first.tokens) / (last.time - first.time)
        }

        var isFast: Bool {
            (tokensPerSecond ?? 0) > TurnFollowing.fastTokensPerSecond
        }
    }
}
