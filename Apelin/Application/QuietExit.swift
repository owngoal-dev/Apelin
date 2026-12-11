import UIKit

/// Suspends to the home screen, waits for the animation, runs cleanup, then exits cleanly.
enum QuietExit {
    private static let animation: TimeInterval = 1

    @MainActor
    static func run(cleanup: @escaping @MainActor () -> Void = {}) {
        let application = UIApplication.shared
        let task = application.beginBackgroundTask()
        // UIApplication responds to `suspend`; NSXPCConnection supplies the public selector name.
        application.perform(#selector(NSXPCConnection.suspend))
        DispatchQueue.main.asyncAfter(deadline: .now() + animation) {
            cleanup()
            application.endBackgroundTask(task)
            exit(EXIT_SUCCESS)
        }
    }
}
