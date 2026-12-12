import Foundation

enum Patience {
    static func answer<T: Sendable>(within seconds: Double, of operation: @escaping @Sendable () async -> T) async -> T? {
        let slot = Slot<T?>()
        return await withCheckedContinuation { continuation in
            slot.wait(continuation)
            Task { await slot.fill(operation()) }
            Task {
                do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
                slot.fill(nil)
            }
        }
    }

    private final class Slot<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?

        func wait(_ continuation: CheckedContinuation<T, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func fill(_ value: T) {
            lock.withLock { defer { continuation = nil }; return continuation }?.resume(returning: value)
        }
    }
}
