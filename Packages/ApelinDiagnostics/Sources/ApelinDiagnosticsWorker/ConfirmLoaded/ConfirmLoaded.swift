import ApelinDiagnosticsCore
import Foundation

struct LoadConfirmationRequest: Hashable, Sendable {
    var marker: String
    var markerSubsystem: String?
    var targetExecutable: String
    var targetBundleIdentifier: String?
    var dylibPath: String
    var filterPlist: Data?
    var coreFoundationVersion: Double?
    var logWindow: TimeInterval = 15

    var markerFilter: LogFilter {
        LogFilter(
            subsystem: markerSubsystem,
            process: targetExecutable,
            messageContains: marker,
            duration: min(logWindow, LogFilter.durationRange.upperBound),
            maxEntries: 20,
        )
    }
}

enum EvidenceStatus: String, Sendable { case confirmed, absent, unavailable, notRead }

struct Evidence: Hashable, Sendable {
    var status: EvidenceStatus
    var detail: String
}

struct ProcessEvidence: Hashable, Sendable {
    var status: EvidenceStatus
    var detail: String
    var runningAtStart: [Int32]
    var startedDuring: [Int32]
    var watchedSeconds: TimeInterval
}

struct LoadConfirmation: Hashable, Sendable {
    var marker: Evidence
    var image: Evidence
    var filter: Evidence
    var process: ProcessEvidence?
    var triggerFailure: String?
    var isLoaded: Bool {
        marker.status == .confirmed
    }
}

final class LoadCheckStop: @unchecked Sendable {
    private let lock = NSLock()
    @objc private dynamic var stopped = false
    private var listener: LiveLogListener?

    @objc dynamic func stop() {
        let active = lock.withLock { stopped = true; return listener }
        active?.finish()
    }

    @objc dynamic var isStopped: Bool {
        lock.withLock { stopped }
    }

    func watch(_ listener: LiveLogListener) {
        let alreadyStopped = lock.withLock { self.listener = listener; return stopped }
        if alreadyStopped {
            listener.finish()
        }
    }
}

/// Checks marker log line, static filter plist, and target process presence.
/// The target's image list is NEVER read: on the iOS 27.0.1 vphone (roothide), reading SpringBoard's
/// image list panicked the kernel ("VM entry ... lock is invalid", vm_entry_lock.c:168) both via
/// task-port dyld image infos and via `proc_pidinfo PROC_PIDREGIONPATHINFO`.
struct ConfirmLoaded: Sendable {
    enum Stage: String, Sendable { case listening, trigger }

    static let defaultLookInterval: TimeInterval = 1
    static let imageNotRead = Evidence(
        status: .notRead,
        detail: "The target's image list is never read, on any iOS version: reading it panicked the kernel on a test device.",
    )

    private let logs: any LiveLogSource
    private let processes: (any ProcessListSource)?
    private let lookInterval: TimeInterval

    init(logs: any LiveLogSource, processes: (any ProcessListSource)? = nil, lookInterval: TimeInterval = defaultLookInterval) {
        self.logs = logs
        self.processes = processes
        self.lookInterval = lookInterval
    }

    func run(
        _ request: LoadConfirmationRequest,
        trigger: (@Sendable () throws -> Void)? = nil,
        stage: (@Sendable (Stage) -> Void)? = nil,
        stop: LoadCheckStop? = nil,
    ) -> LoadConfirmation {
        let filter = Self.evaluateFilter(request)
        var watch = processes.map { ProcessWatch(source: $0, target: request.targetExecutable, interval: lookInterval) }

        let markerFilter = request.markerFilter
        let heard = Heard()
        let deadline = Date().addingTimeInterval(request.logWindow)
        stage?(.listening)
        let listening = Result {
            try logs.listen(markerFilter, until: deadline) { entry in
                guard markerFilter.matches(entry) else { return true }
                heard.append(entry)
                return false
            }
        }
        if case let .success(listener) = listening {
            stop?.watch(listener)
        }
        var triggerError: Error?
        if let trigger, stop?.isStopped != true {
            stage?(.trigger)
            do { try trigger() } catch { triggerError = error }
        }
        let ended: Result<Bool, Error> = switch listening {
        case let .success(listener):
            Result {
                while !listener.isFinished, Date() < deadline {
                    listener.settle(until: min(deadline, Date().addingTimeInterval(lookInterval)))
                    if !listener.isFinished {
                        watch?.look()
                    }
                }
                return try listener.wait()
            }
        case let .failure(error):
            .failure(error)
        }
        let entries = heard.entries
        watch?.saw(entries.map(\.pid))
        return LoadConfirmation(
            marker: Self.evaluateMarker(heard: entries, ended: ended, request: request),
            image: Self.imageNotRead,
            filter: filter,
            process: watch?.evidence(),
            triggerFailure: triggerError.map { "\($0)" },
        )
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [LogEntry] = []
        func append(_ entry: LogEntry) {
            lock.withLock { stored.append(entry) }
        }

        var entries: [LogEntry] {
            lock.withLock { stored }
        }
    }

    static func evaluateMarker(heard: [LogEntry], ended: Result<Bool, Error>, request: LoadConfirmationRequest) -> Evidence {
        let hits = heard.filter(request.markerFilter.matches)
        if !hits.isEmpty {
            let pids = Set(hits.map(\.pid)).sorted().map(String.init).joined(separator: ", ")
            return Evidence(status: .confirmed, detail: "Marker logged by pid \(pids).")
        }
        switch ended {
        case let .failure(error):
            return Evidence(status: .unavailable, detail: "The log read failed: \(error.localizedDescription)")
        case .success(true):
            return Evidence(
                status: .unavailable,
                detail: "The system ended the log stream before the window did, and no line containing \"\(request.marker)\" from \(request.targetExecutable) was heard while it ran.",
            )
        case .success(false):
            return Evidence(
                status: .absent,
                detail: "No line containing \"\(request.marker)\" from \(request.targetExecutable) in \(Int(request.logWindow)) s.",
            )
        }
    }

    static func evaluateFilter(_ request: LoadConfirmationRequest) -> Evidence {
        guard let data = request.filterPlist else {
            return Evidence(status: .unavailable, detail: "No filter plist was given.")
        }
        let filter: InjectionFilter
        do {
            filter = try InjectionFilter(data: data)
        } catch {
            return Evidence(status: .unavailable, detail: "The filter plist could not be read: \(error).")
        }
        let match = filter.evaluate(for: FilterTarget(
            bundleIdentifier: request.targetBundleIdentifier,
            executableName: request.targetExecutable,
            coreFoundationVersion: request.coreFoundationVersion,
        ))
        let status: EvidenceStatus = switch match.verdict {
        case .matches: .confirmed
        case .doesNotMatch: .absent
        case .undetermined: .unavailable
        }
        return Evidence(status: status, detail: match.notes.joined(separator: " "))
    }
}

private struct ProcessWatch {
    private let source: any ProcessListSource
    private let target: String
    private let interval: TimeInterval
    private let began = Date()
    private var failure: String?
    private var failedLooks = 0
    private var runningAtStart: [Int32] = []
    private var startedDuring: [Int32] = []

    init(source: any ProcessListSource, target: String, interval: TimeInterval) {
        self.source = source
        self.target = target
        self.interval = interval
        do {
            runningAtStart = try source.processes().filter { $0.runs(target) }.map(\.pid).sorted()
        } catch {
            failure = (error as? DiagnosticsError)?.localizedDescription ?? "\(error)"
        }
    }

    mutating func look() {
        guard failure == nil else { return }
        guard let rows = try? source.processes() else { failedLooks += 1; return }
        saw(rows.filter { $0.runs(target) }.map(\.pid).sorted())
    }

    mutating func saw(_ pids: [Int32]) {
        guard failure == nil else { return }
        for pid in pids where !runningAtStart.contains(pid) && !startedDuring.contains(pid) {
            startedDuring.append(pid)
        }
    }

    func evidence(at end: Date = Date()) -> ProcessEvidence {
        let watched = max(0, end.timeIntervalSince(began))
        func make(_ status: EvidenceStatus, _ detail: String) -> ProcessEvidence {
            ProcessEvidence(status: status, detail: detail, runningAtStart: runningAtStart, startedDuring: startedDuring, watchedSeconds: watched)
        }
        func format(_ pids: [Int32]) -> String {
            (pids.count == 1 ? "pid " : "pids ") + pids.map(String.init).joined(separator: ", ")
        }
        if let failure {
            return make(.unavailable, "The process list could not be read: \(failure)")
        }
        switch (runningAtStart.isEmpty, startedDuring.isEmpty) {
        case (false, true):
            return make(.confirmed, "\(target) was running when the check began (\(format(runningAtStart))).")
        case (false, false):
            return make(.confirmed, "\(target) was running when the check began (\(format(runningAtStart))) and started again during it (\(format(startedDuring))).")
        case (true, false):
            return make(.confirmed, "\(target) was not running when the check began and started during it (\(format(startedDuring))).")
        case (true, true):
            let missed = failedLooks == 0 ? "" : " \(failedLooks) of those looks could not read the list."
            return make(.absent, "No process named \(target) ran while the check looked: none when it began, and none in \(Int(watched.rounded())) s of looks every \(String(format: "%g", interval)) s after it.\(missed) A process that starts and exits between two looks without logging the marker is not seen.")
        }
    }
}
