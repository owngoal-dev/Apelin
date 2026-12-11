import ApelinCore
import ApelinLogReader
import ApelinProtocol
import Foundation

public enum LogReaderWorker {
    public static func main() -> Never {
        let pump = LogStreamPump(source: SystemLogReader())
        WorkerMain.run(role: .logReader, onCancel: { taskID, _ in pump.cancel(taskID) }) { request, context in
            switch request.request.operation {
            case .logStream: serve(request, context: context, pump: pump)
            default: WorkerMain.unimplemented(request)
            }
        }
    }

    public static func serve(_ request: ChannelRequest, context: WorkerContext, pump: LogStreamPump) -> (WireReply, [OwnedDescriptor]) {
        let requestID = request.request.requestID
        do {
            guard let taskID = request.taskID else { throw ApelinError(.badRequest, "A logStream request needs a task ID.") }
            try pump.start(
                request.request.decode(LogStreamRequest.self),
                taskID: taskID,
                emit: { context.emit(taskID, $0, $1) },
                finish: { context.finish(taskID, $0, message: $1) },
            )
            return (.success(requestID, Acknowledged()), [])
        } catch let error as ApelinError {
            return (.failure(requestID, error), [])
        } catch {
            return (.failure(requestID, ApelinError(.internal, String(describing: error))), [])
        }
    }
}
