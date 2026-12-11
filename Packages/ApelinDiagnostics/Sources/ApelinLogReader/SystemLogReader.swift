import ApelinDiagnosticsCore
import ApelinLogReaderSPI
import Foundation

/// Root unified-log live reader over system libraries only (LoggingSupport opened via dlopen).
/// On iOS, `OSLogStore` only supports `.currentProcessIdentifier`, so cross-process logs need the live stream.
public struct SystemLogReader: LiveLogSource {
    public init() {}

    public func listen(_ filter: LogFilter, until deadline: Date, deliver: @escaping @Sendable (LogEntry) -> Bool) throws -> LiveLogListener {
        try filter.validateMatchFields()
        let listener = LiveLogListener(deadline: deadline, deliver: deliver)
        var failure: NSString?
        let stream = ApelinLogLiveStreamOpen({ date, process, pid, subsystem, category, type, message in
            let entry = LogEntry(
                date: date,
                process: process,
                pid: pid,
                subsystem: subsystem,
                category: category,
                level: LogLevel(logType: type),
                message: message,
            )
            return filter.matches(entry) ? listener.offer(entry) : true
        }, &failure)
        guard let stream else {
            throw DiagnosticsError.unavailable(failure as String? ?? "The unified log live stream is not available.")
        }
        // Close asynchronously: ending from inside the handler holds the gate that close takes.
        let open = OpenStream(stream)
        listener.onEnd { DispatchQueue.global().async { ApelinLogLiveStreamClose(open.stream) } }
        return listener
    }

    private final class OpenStream: @unchecked Sendable {
        let stream: Any
        init(_ stream: Any) {
            self.stream = stream
        }
    }
}
