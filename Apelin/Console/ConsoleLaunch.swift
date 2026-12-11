import ApelinConsole
import ApelinCore
import ApelinProtocol
import UIKit

extension ConsoleRunner {
    static let shared = ConsoleRunner(service: .app, folder: .app, log: UnifiedLogSink())
}

/// Runs launch and inbox console scripts on background tasks while keeping the screen awake.
enum ConsoleLaunch {
    @MainActor private static var running = 0

    static func start() {
        let arguments = CommandLine.arguments
        run { await ConsoleRunner.shared.runLaunchScript(arguments: arguments) }
        _ = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            run { await ConsoleRunner.shared.drainInbox() }
        }
    }

    private static func run(_ body: @escaping @Sendable () async -> Void) {
        Task.detached(priority: .utility) {
            await adjustRunning(1)
            await body()
            await adjustRunning(-1)
        }
    }

    @MainActor
    private static func adjustRunning(_ delta: Int) {
        running += delta
        UIApplication.shared.isIdleTimerDisabled = running > 0
    }
}
