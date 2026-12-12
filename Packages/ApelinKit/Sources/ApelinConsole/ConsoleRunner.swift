import ApelinCore
import ApelinProtocol
import Foundation

/// Headless script runner over `ApelinService` (scripts and their format: Documents/Console/scripts/).
public actor ConsoleRunner {
    public static let launchArgument = "-apelin-console"
    public static let defaultRespringPause: TimeInterval = 15

    private static let defaultTimeout: Double = 1800
    private static let runIDLength = 22 // yyyyMMdd-HHmmss-xxxxxx

    private let service: ApelinService
    private let folder: DataFolder
    private let log: any ConsoleLogSink
    private let respringPause: TimeInterval
    private var draining = false
    private var activeRuns: Set<String> = []

    public init(service: ApelinService, folder: DataFolder, log: any ConsoleLogSink = UnifiedLogSink(), respringPause: TimeInterval = ConsoleRunner.defaultRespringPause) {
        self.service = service; self.folder = folder; self.log = log; self.respringPause = respringPause
    }

    public func runLaunchScript(arguments: [String]) async {
        if let index = arguments.firstIndex(of: Self.launchArgument), arguments.indices.contains(index + 1) {
            let path = arguments[index + 1]
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.console.appendingPathComponent(path)
            await run(scriptAt: url)
        }
        await resumeInterrupted()
        await drainInbox()
    }

    public func drainInbox() async {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        prepareFolders()
        while let next = nextInboxScript() {
            await run(scriptAt: next, claimed: true)
        }
    }

    @discardableResult
    public func run(scriptAt source: URL) async -> String? {
        await run(scriptAt: source, claimed: false)
    }

    // MARK: Running

    @discardableResult
    private func run(scriptAt source: URL, claimed: Bool) async -> String? {
        prepareFolders()
        let runID = Self.makeRunID()
        activeRuns.insert(runID)
        defer { activeRuns.remove(runID) }
        let scriptURL: URL
        if claimed {
            scriptURL = folder.consoleRunning.appendingPathComponent("\(runID)-\(source.lastPathComponent)")
            do { try FileManager.default.moveItem(at: source, to: scriptURL) } catch { return nil }
        } else {
            scriptURL = source
        }

        let output = ConsoleOutput(url: folder.consoleOut.appendingPathComponent("\(runID).jsonl"), runID: runID, log: log)
        output.write("run.start", ["script": .string(source.lastPathComponent)])

        var failedStep: Int?
        do {
            let script = try JSONCoding.decode(ConsoleScript.self, from: Data(contentsOf: scriptURL))
            if let name = script.name {
                output.write("run.name", ["name": .string(name)])
            }
            failedStep = try await runSteps(script.steps, output: output)
        } catch is CancellationError {
            // Stopped during respring wait: leave output open and claimed script in `running/`.
            output.close()
            return runID
        } catch {
            output.write("run.invalid", ["error": .string(String(describing: error))])
            failedStep = -1
        }
        end(output, failedStep: failedStep)
        if claimed {
            try? FileManager.default.moveItem(at: scriptURL, to: folder.consoleDone.appendingPathComponent(scriptURL.lastPathComponent))
        }
        return runID
    }

    private func runSteps(_ steps: [ConsoleStep], from start: Int = 0, results carried: [String: ConsoleStepResult] = [:], previous carriedPrevious: ConsoleStepResult? = nil, output: ConsoleOutput) async throws -> Int? {
        var results = carried
        var previous = carriedPrevious
        for (index, step) in steps.enumerated() where index >= start {
            let header = Self.header(step, index: index)
            output.write("step.start", header)
            let started = Date()

            let result: ConsoleStepResult
            do {
                let request = try ConsoleSubstitution.apply(step.request ?? .object([:]), results: results)
                result = try await perform(step, request: request, index: index, previous: previous, results: results, output: output)
            } catch {
                result = ConsoleStepResult(ok: false, error: Self.errorJSON(error))
            }
            Self.writeResult(result, header: header, started: started, output: output)
            if let label = step.label {
                results[label] = result
            }
            previous = result
            if !result.ok, step.allowError != true {
                return index
            }
            if step.op == AppOperation.respring.rawValue, result.ok {
                try await waitForRespring(index: index, output: output)
            }
        }
        return nil
    }

    private func waitForRespring(index: Int, output: ConsoleOutput) async throws {
        if respringPause > 0 {
            try await Task.sleep(nanoseconds: UInt64(respringPause * 1_000_000_000))
        }
        try Task.checkCancellation()
        output.write("step.note", [
            "index": .number(Double(index)),
            "note": .string("respringSurvived"),
            "message": .string("the app was still running \(Int(respringPause)) s after the respring; going on"),
        ])
    }

    private func perform(_ step: ConsoleStep, request: JSONValue, index: Int, previous: ConsoleStepResult?, results: [String: ConsoleStepResult], output: ConsoleOutput) async throws -> ConsoleStepResult {
        if let builtin = ConsoleBuiltin(rawValue: step.op) {
            switch builtin {
            case .wait:
                try await Task.sleep(nanoseconds: UInt64(max(0, request["seconds"]?.doubleValue ?? 1) * 1_000_000_000))
                return ConsoleStepResult(ok: true)
            case .expect:
                let expectation = try request.decode(ConsoleExpectation.self)
                guard let subject = expectation.step.flatMap({ results[$0] }) ?? previous else {
                    throw ConsoleFailure("expect has no step to look at")
                }
                if let problem = Self.check(expectation, against: subject) {
                    return ConsoleStepResult(ok: false, error: .object(["code": .string("expectationFailed"), "message": .string(problem)]))
                }
                return ConsoleStepResult(ok: true)
            }
        }

        guard let operation = AppOperation(rawValue: step.op) else { throw ApelinError(.unknownOperation, step.op) }
        if let reason = Self.deniedReason(operation: operation, request: request) {
            throw ApelinError(.denied, reason)
        }

        let (response, _) = try await service.sendUntyped(operation, request: request)
        guard step.follow != false else { return ConsoleStepResult(ok: true, response: response) }
        let timeout = step.timeoutSeconds ?? Self.defaultTimeout
        if let kind = Self.attachedKind(operation), let batch = try? response.decode(TaskEventBatch.self) {
            return await follow(batch, kind: kind, response: response, index: index, timeout: timeout, output: output)
        }
        guard let handle = Self.taskHandle(in: response, nested: step.follow == true) else {
            return ConsoleStepResult(ok: true, response: response)
        }
        // Record task handle before reading events so relaunch resumes cleanly.
        Self.writeTask(handle, response: response, index: index, output: output)
        return await follow(handle, response: response, index: index, timeout: timeout, output: output)
    }

    private static func deniedReason(operation: AppOperation, request: JSONValue) -> String? {
        switch operation {
        case .agentAPIConfiguration: "API configuration is available only in the provider editing form."
        case .gitCredentialSet: "A git credential is saved only in Settings ▸ Git."
        case .devicePasscodeSave: "The device passcode is saved and tested only in Apelin's Settings."
        case .feedbackStar: "Apelin is starred only from the app, when the reader taps Star Now."
        case .agentApprove where (request["ownerVerified"] ?? .null) != .null:
            "A command that runs as root is approved only in the conversation, after the device owner's check."
        case .agentOpen, .agentPrompt:
            request["approvalMode"]?.stringValue == ApprovalMode.full.rawValue
                ? "Full mode is turned on in the app, after the device owner's check; the console does not set it." : nil
        default: nil
        }
    }

    private static func writeTask(_ handle: TaskHandle, response: JSONValue, index: Int, output: ConsoleOutput) {
        output.write("step.task", ["index": .number(Double(index)), "taskID": .string(handle.taskID.rawValue), "kind": .string(handle.kind.rawValue), "response": response])
    }

    private static func writeEvent(_ event: JSONValue, taskID: TaskID, index: Int, output: ConsoleOutput) {
        output.write("step.event", ["index": .number(Double(index)), "taskID": .string(taskID.rawValue), "event": event])
    }

    private static func taskEndedError(_ state: String) -> JSONValue {
        .object(["code": .string("taskEnded"), "message": .string("the task ended \(state)")])
    }

    private func follow(_ batch: TaskEventBatch, kind: TaskKind, response: JSONValue, index: Int, timeout: Double, output: ConsoleOutput) async -> ConsoleStepResult {
        let handle = TaskHandle(taskID: batch.taskID, kind: kind)
        if !batch.finished {
            Self.writeTask(handle, response: response, index: index, output: output)
        }
        let earlier = batch.events.map { (try? JSONValue(encoding: $0)) ?? .null }
        for event in earlier {
            Self.writeEvent(event, taskID: handle.taskID, index: index, output: output)
        }
        guard batch.finished else {
            return await follow(handle, response: response, index: index, timeout: timeout, afterSeq: batch.lastSeq, earlier: earlier, output: output)
        }
        let ok = batch.state == .succeeded
        return ConsoleStepResult(ok: ok, response: response, error: ok ? nil : Self.taskEndedError(batch.state.rawValue), events: earlier, state: batch.state.rawValue)
    }

    private func follow(_ handle: TaskHandle, response: JSONValue?, index: Int, timeout: Double, afterSeq: EventSeq = .start, earlier: [JSONValue] = [], output: ConsoleOutput) async -> ConsoleStepResult {
        let service = service
        let reader = Task { () -> ([JSONValue], String?, Error?) in
            var events = earlier
            var state = earlier.last { $0["kind"]?.stringValue == TaskEvent.stateKind }?["payload"]?["state"]?.stringValue
            do {
                for try await event in service.events(of: handle, afterSeq: afterSeq) {
                    let json = (try? JSONValue(encoding: event)) ?? .null
                    events.append(json)
                    Self.writeEvent(json, taskID: handle.taskID, index: index, output: output)
                    if event.kind == TaskEvent.stateKind, let name = event.payload?["state"]?.stringValue {
                        state = name
                    }
                }
                return (events, state, nil)
            } catch {
                return (events, state, error)
            }
        }
        // Returns whether it fired so cancelling after reader finishes cannot turn success into timeout.
        let watchdog = Task { () -> Bool in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return false }
            reader.cancel()
            return true
        }
        let (events, state, error) = await reader.value
        watchdog.cancel()
        let timedOut = await watchdog.value

        var result = ConsoleStepResult(ok: true, response: response, events: events, state: state)
        if timedOut {
            result.ok = false; result.error = .object(["code": .string("timeout"), "message": .string("the task did not finish in \(Int(timeout)) s")])
        } else if let error {
            result.ok = false; result.error = Self.errorJSON(error)
        } else if let state, state != TaskState.succeeded.rawValue {
            result.ok = false; result.error = Self.taskEndedError(state)
        }
        return result
    }

    // MARK: Resuming

    public func resumeInterrupted() async {
        prepareFolders()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.consoleRunning.path)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
        for name in names {
            let scriptURL = folder.consoleRunning.appendingPathComponent(name)
            let runID = String(name.prefix(Self.runIDLength))
            guard runID.count == Self.runIDLength, !activeRuns.contains(runID) else { continue }
            let outURL = folder.consoleOut.appendingPathComponent("\(runID).jsonl")
            let lines = Self.readLines(outURL)
            let done = folder.consoleDone.appendingPathComponent(name)
            guard !lines.contains(where: { $0["type"]?.stringValue == "run.end" }) else {
                try? FileManager.default.moveItem(at: scriptURL, to: done)
                continue
            }

            activeRuns.insert(runID)
            let output = ConsoleOutput(url: outURL, runID: runID, log: log, append: true)
            let replay = Self.replay(lines)
            let script = FileManager.default.contents(atPath: scriptURL.path).flatMap { try? JSONCoding.decode(ConsoleScript.self, from: $0) }
            let failedStep: Int?
            do {
                if let script, let following = replay.following, script.steps.indices.contains(following.index) {
                    failedStep = try await resumeFollowing(following, script: script, replay: replay, output: output)
                } else if let script, let last = replay.lastResult, last.op == "respring", last.result.ok,
                          replay.lastStarted == last.index, !replay.resumedAfterLastResult
                {
                    output.write("run.resumed", ["fromStep": .number(Double(last.index + 1))])
                    failedStep = try await runSteps(script.steps, from: last.index + 1, results: replay.results, previous: last.result, output: output)
                } else {
                    output.write("run.interrupted", ["lastStep": replay.lastStarted.map { .number(Double($0)) } ?? .null])
                    failedStep = replay.lastStarted ?? -1
                }
            } catch {
                output.close()
                activeRuns.remove(runID)
                return
            }
            end(output, failedStep: failedStep)
            activeRuns.remove(runID)
            try? FileManager.default.moveItem(at: scriptURL, to: done)
        }
    }

    private func resumeFollowing(_ following: Replay.Following, script: ConsoleScript, replay: Replay, output: ConsoleOutput) async throws -> Int? {
        let step = script.steps[following.index]
        let afterSeq = following.events.compactMap { $0["seq"]?.doubleValue }.max().map { EventSeq(UInt64($0)) } ?? .start
        output.write("run.resumed", ["fromStep": .number(Double(following.index)), "taskID": .string(following.handle.taskID.rawValue), "afterSeq": .number(Double(afterSeq.rawValue))])
        let started = Date()
        let result = await follow(following.handle, response: following.response, index: following.index, timeout: step.timeoutSeconds ?? Self.defaultTimeout, afterSeq: afterSeq, earlier: following.events, output: output)
        Self.writeResult(result, header: Self.header(step, index: following.index), started: started, output: output)
        if !result.ok, step.allowError != true {
            return following.index
        }
        var results = replay.results
        if let label = step.label {
            results[label] = result
        }
        return try await runSteps(script.steps, from: following.index + 1, results: results, previous: result, output: output)
    }

    // MARK: Replay & Helpers

    struct Replay {
        struct Following {
            var index: Int
            var handle: TaskHandle
            var response: JSONValue?
            var events: [JSONValue]
        }

        var results: [String: ConsoleStepResult] = [:]
        var lastResult: (index: Int, op: String, result: ConsoleStepResult)?
        var lastStarted: Int?
        var resumedAfterLastResult = false
        var following: Following?
    }

    static func replay(_ lines: [JSONValue]) -> Replay {
        var replay = Replay()
        var events: [Int: [JSONValue]] = [:]
        var tasks: [Int: (TaskHandle, JSONValue?)] = [:]
        var finished = Set<Int>()
        for line in lines {
            if line["type"]?.stringValue == "run.resumed" {
                replay.resumedAfterLastResult = true
            }
            guard let index = line["index"]?.doubleValue.map({ Int($0) }) else { continue }
            switch line["type"]?.stringValue {
            case "step.start":
                replay.lastStarted = index; events[index] = nil; tasks[index] = nil; finished.remove(index)
            case "step.task":
                if let taskID = line["taskID"]?.stringValue, let kind = line["kind"]?.stringValue.flatMap(TaskKind.init(rawValue:)) {
                    tasks[index] = (TaskHandle(taskID: TaskID(taskID), kind: kind), line["response"])
                }
            case "step.event":
                if let event = line["event"] {
                    events[index, default: []].append(event)
                }
            case "step.result":
                finished.insert(index)
                replay.resumedAfterLastResult = false
                let result = ConsoleStepResult(ok: line["ok"] == .bool(true), response: line["response"], error: line["error"], events: events[index] ?? [], state: line["state"]?.stringValue)
                if let label = line["label"]?.stringValue {
                    replay.results[label] = result
                }
                replay.lastResult = (index, line["op"]?.stringValue ?? "", result)
            default: break
            }
        }
        if let index = replay.lastStarted, !finished.contains(index), let (handle, response) = tasks[index] {
            replay.following = Replay.Following(index: index, handle: handle, response: response, events: events[index] ?? [])
        }
        return replay
    }

    private static func readLines(_ url: URL) -> [JSONValue] {
        guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? JSONCoding.decode(JSONValue.self, from: Data($0)) }
    }

    private static func header(_ step: ConsoleStep, index: Int) -> [String: JSONValue] {
        var header: [String: JSONValue] = ["index": .number(Double(index)), "op": .string(step.op)]
        if let label = step.label {
            header["label"] = .string(label)
        }
        return header
    }

    private static func writeResult(_ result: ConsoleStepResult, header: [String: JSONValue], started: Date, output: ConsoleOutput) {
        var line = header
        line["ok"] = .bool(result.ok)
        line["durationMs"] = .number((Date().timeIntervalSince(started) * 1000).rounded())
        if let response = result.response {
            line["response"] = response
        }
        if let error = result.error {
            line["error"] = error
        }
        if let state = result.state {
            line["state"] = .string(state)
        }
        output.write("step.result", line)
    }

    private func end(_ output: ConsoleOutput, failedStep: Int?) {
        var end: [String: JSONValue] = ["ok": .bool(failedStep == nil)]
        if let failedStep, failedStep >= 0 {
            end["failedStep"] = .number(Double(failedStep))
        }
        output.write("run.end", end)
        output.close()
    }

    private static func taskHandle(in response: JSONValue, nested: Bool) -> TaskHandle? {
        if let handle = try? response.decode(TaskHandle.self) {
            return handle
        }
        if nested, let inner = response["task"], let handle = try? inner.decode(TaskHandle.self) {
            return handle
        }
        return nil
    }

    private static func attachedKind(_ operation: AppOperation) -> TaskKind? {
        switch operation {
        case .environmentAttach: .environment
        case .buildAttach: .build
        case .agentAttach: .agent
        case .ptyAttach: .terminal
        case .logStream: .logStream
        case .confirmLoadedAttach: .confirmLoaded
        default: nil
        }
    }

    private static func check(_ expectation: ConsoleExpectation, against subject: ConsoleStepResult) -> String? {
        if let ok = expectation.ok, ok != subject.ok {
            return "ok is \(subject.ok), expected \(ok)"
        }
        if let code = expectation.errorCode, subject.error?["code"]?.stringValue != code {
            return "error code is \(subject.error?["code"]?.stringValue ?? "none"), expected \(code)"
        }
        if let state = expectation.state, subject.state != state {
            return "state is \(subject.state ?? "none"), expected \(state)"
        }
        if let path = expectation.path {
            let value = subject.json.value(at: path)
            if let exists = expectation.exists, exists != (value != nil) {
                return "\(path) \(exists ? "is missing" : "exists")"
            }
            if let expected = expectation.equals, value != expected {
                let actual = value.flatMap { try? JSONCoding.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? "missing"
                return "\(path) is \(actual)"
            }
        }
        return nil
    }

    private static func errorJSON(_ error: Error) -> JSONValue {
        if let error = error as? ApelinError {
            return .object(["code": .string(error.code.rawValue), "message": .string(error.message)])
        }
        return .object(["code": .string("console"), "message": .string(String(describing: error))])
    }

    private static func makeRunID() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date()) + "-" + UUID().uuidString.prefix(6).lowercased()
    }

    private func prepareFolders() {
        try? FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true)
        for url in [folder.consoleInbox, folder.consoleRunning, folder.consoleDone, folder.consoleOut] {
            do { try folder.makeLevels(to: url) } catch { log.problem("cannot prepare \(url.path): \(String(describing: error))") }
        }
    }

    private func nextInboxScript() -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.consoleInbox.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().first
            .map { folder.consoleInbox.appendingPathComponent($0) }
    }
}
