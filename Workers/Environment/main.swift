import ApelinEnvironment
import ApelinProtocol

// apelin-environment: toolchains, SDKs, git, distribution, and transfer, as mobile.
private final class WorkerBox: @unchecked Sendable {
    private let lock = PthreadLock()
    private var made: EnvironmentWorker?
    func worker(_ context: WorkerContext) -> EnvironmentWorker {
        lock.withLock { made ?? { let w = EnvironmentWorker(context: context); made = w; return w }() }
    }
}

private let box = WorkerBox()

WorkerMain.run(
    role: .environment,
    onCancel: { taskID, context in box.worker(context).cancel(taskID) },
    handler: { request, context in await box.worker(context).handle(request) },
)
