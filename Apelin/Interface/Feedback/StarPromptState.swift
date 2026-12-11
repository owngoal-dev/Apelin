import Foundation

struct StarPromptState: Codable, Equatable {
    static let buildsBetweenAsks = 10
    static let maximumAsks = 3
    static let checkInterval: TimeInterval = 24 * 60 * 60

    var builds = 0
    var timesAsked = 0
    var lastCheck: Date?
    var isDone = false

    var isOpen: Bool {
        !isDone && timesAsked < Self.maximumAsks
    }

    func mayCheck(at now: Date) -> Bool {
        guard isOpen, builds >= Self.buildsBetweenAsks else { return false }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= Self.checkInterval || now < lastCheck
    }

    mutating func count(_ completed: Int) {
        if isOpen {
            builds += completed
        }
    }

    mutating func recordCheck(at now: Date) {
        lastCheck = now
    }

    mutating func recordAsk() {
        timesAsked += 1; builds = 0
    }

    mutating func finish() {
        isDone = true
    }
}
