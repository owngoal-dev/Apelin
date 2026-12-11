import Foundation

public protocol LiveLogSource: Sendable {
    func listen(_ filter: LogFilter, until deadline: Date, deliver: @escaping @Sendable (LogEntry) -> Bool) throws -> LiveLogListener
}

public final class LiveLogListener: @unchecked Sendable {
    private let condition = NSCondition()
    private let deliver: @Sendable (LogEntry) -> Bool
    private let deadline: Date
    @objc private dynamic var done = false
    private var failure: DiagnosticsError?
    @objc private dynamic var dropped = false
    @objc private dynamic var onEnd: (() -> Void)?

    public init(deadline: Date, deliver: @escaping @Sendable (LogEntry) -> Bool) {
        self.deadline = deadline
        self.deliver = deliver
    }

    @objc public dynamic func onEnd(_ body: @escaping () -> Void) {
        let already = condition.withLock {
            if !done {
                onEnd = body
            }
            return done
        }
        if already {
            body()
        }
    }

    @discardableResult
    public func offer(_ entry: LogEntry) -> Bool {
        let more: Bool? = condition.withLock {
            guard !done else { return nil }
            return deliver(entry)
        }
        guard let more else { return false }
        if !more {
            finish()
        }
        return more
    }

    @objc public dynamic func markDropped() {
        condition.withLock { dropped = true }
    }

    public func finish(_ error: DiagnosticsError? = nil) {
        let end: (() -> Void)? = condition.withLock {
            guard !done else { return nil }
            done = true
            failure = error
            let handler = onEnd
            onEnd = nil
            condition.broadcast()
            return handler
        }
        end?()
    }

    @objc public dynamic var isFinished: Bool {
        condition.withLock { done }
    }

    @objc public dynamic func settle(until date: Date) {
        condition.withLock {
            while !done, condition.wait(until: date) {}
        }
    }

    @discardableResult
    public func wait() throws -> Bool {
        condition.lock()
        while !done {
            if !condition.wait(until: deadline), Date() >= deadline {
                condition.unlock()
                finish()
                condition.lock()
            }
        }
        let failure = failure
        let dropped = dropped
        condition.unlock()
        if let failure {
            throw failure
        }
        return dropped
    }
}
