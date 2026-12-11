import ApelinBuild
import ApelinProtocol

// apelin-build: extensions, templates, projects, and builds, as mobile.
private final class WorkerBox: @unchecked Sendable {
    private let lock = PthreadLock()
    private var stored: BuildWorker?
    var made: BuildWorker? {
        lock.withLock { stored }
    }

    func worker(for assignment: WorkerAssignment) -> BuildWorker {
        lock.withLock { stored ?? { let w = BuildWorker(assignment: assignment); stored = w; return w }() }
    }
}

private let box = WorkerBox()

WorkerMain.run(
    role: .build,
    onCancel: { taskID, context in box.worker(for: context.assignment).cancel(taskID) },
    onClose: { box.made?.killAll() },
) { request, context in
    await box.worker(for: context.assignment).handle(request) { context.emit($0, $1, $2) }
}
