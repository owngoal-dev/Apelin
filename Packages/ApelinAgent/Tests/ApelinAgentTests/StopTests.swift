@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("Stop ends turns and worker stop watch", .serialized)
struct StopTests {
    private static let promptly: TimeInterval = 3
    private static let rateLimited = StandInProvider.Reply.error(
        429, #"{"error":{"message":"Sorry, you have been rate-limited.","code":"rate_limited"}}"#, headers: ["retry-after": "30"],
    )

    @Test(.timeLimit(.minutes(1)))
    func `abort ends turns promptly across rate limits, offline waits, stalls, silence, and queued prompts`() async throws {
        let (busyEvents, busyReqs) = try await Self.stopScenario([Self.rateLimited]) { events, _ in events.contains(.reconnecting) }
        #expect(busyReqs == 1 && busyEvents.last == .finished(reason: .aborted))

        let (offlineEvents, _) = try await Self.stopScenario([.completion("unused")], stopServerFirst: true, network: NetworkPath { false }) { events, _ in events.contains(.waitingForNetwork) }
        #expect(offlineEvents.last == .finished(reason: .aborted))

        let (stalledEvents, _) = try await Self.stopScenario([.partialCompletion("Hello ", ending: .hold)]) { events, _ in events.contains(.textDelta("Hello ")) }
        #expect(stalledEvents.last == .finished(reason: .aborted))

        let (silentEvents, _) = try await Self.stopScenario([.silence]) { _, server in server.requests == 1 }
        #expect(silentEvents.last == .finished(reason: .aborted))

        let (queuedEvents, _) = try await Self.stopScenario([Self.rateLimited], queueing: true) { events, _ in events.contains(.reconnecting) }
        let droppedQueued = queuedEvents.contains {
            if case .queuedMessagesDropped = $0 {
                true
            } else {
                false
            }
        }
        #expect(droppedQueued && queuedEvents.count(where: Self.isFinished) == 1 && queuedEvents.last == .finished(reason: .aborted))
    }

    @Test(.timeLimit(.minutes(1)))
    func `abort ends compaction and title generation promptly`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let long = String(repeating: "The build log says the hook loaded. ", count: 1200)
        let compactServer = try #require(await StandInProvider((1 ... 3).map { .completion("Reply \($0): \(long)") } + [.silence]))
        defer { compactServer.stop() }
        let session = try await home.session(provider: .registered(compactServer.model()))
        for text in ["One", "Two", "Three"] {
            let recorded = try await Recorded(session, afterSeq: session.log.lastSeq)
            try await session.prompt(text)
            _ = await recorded.first(Self.isFinished)
            await session.waitForIdle()
        }
        let recorded = try await Recorded(session, afterSeq: session.log.lastSeq)
        try await session.compact()
        _ = await recorded.first(within: .seconds(10)) { $0 == .compactionStarted }
        try await Task.sleep(for: .milliseconds(500))
        let stopped = Date()
        await session.abort()
        let ended = try #require(await recorded.first {
            if case .compactionFinished = $0 {
                true
            } else {
                false
            }
        })
        let cancelled = recorded.events.contains {
            if case let .compactionFinished(r) = $0 {
                r.outcome == .cancelled
            } else {
                false
            }
        }
        #expect(ended.timeIntervalSince(stopped) < Self.promptly && compactServer.requests == 4 && cancelled)
        await session.close()

        let titleServer = try #require(await StandInProvider([.silence]))
        defer { titleServer.stop() }
        let titleSession = try await home.session(provider: .registered(titleServer.model()))
        await titleSession.generateTitle(for: "Make a tweak")
        try await Task.sleep(for: .milliseconds(300))
        let titleStopped = Date()
        await titleSession.abort()
        await titleSession.waitForTitle()
        #expect(Date().timeIntervalSince(titleStopped) < Self.promptly)
        await titleSession.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `worker stop watch times out deaf runs, lets responsive runs finish, and refuses foreign sessions`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }

        let deaf = StubProvider(hears: false)
        let deafWorker = try await Self.worker(deaf, home: home)
        defer { deafWorker.close() }
        try await deafWorker.session.prompt("Hi")
        #expect(await deafWorker.heard.wait(for: "messageStarted", within: .seconds(10)))
        let stopped = ContinuousClock.now
        try await deafWorker.host.agentAbort(sessionID: deafWorker.session.id)
        #expect(await deafWorker.heard.wait(for: TaskEvent.stateKind, within: .seconds(10)))
        #expect(ContinuousClock.now - stopped < .seconds(5))
        #expect(deafWorker.heard.lastPayload(TaskEvent.stateKind)?["state"]?.stringValue == TaskState.cancelled.rawValue)
        let error = try #require(deafWorker.heard.lastPayload("error"))
        #expect(error["reason"]?.stringValue == ApelinError.Reason.unstopped.rawValue && error["message"]?.stringValue?.contains("did not stop in time") == true)
        #expect(!deafWorker.heard.kinds.contains("finished"))
        try await Task.sleep(for: .milliseconds(800))
        let deafExited = deafWorker.exited.withValue { $0 }
        #expect(deafExited)
        deaf.release()
        await deafWorker.session.close()

        let worker = try await Self.worker(StubProvider(hears: true), home: home)
        defer { worker.close() }
        await #expect(throws: ApelinError.self) { try await worker.host.agentAbort(sessionID: UUID().uuidString) }
        try await worker.session.prompt("Hi")
        #expect(await worker.heard.wait(for: "messageStarted", within: .seconds(10)))
        try await worker.host.agentAbort(sessionID: worker.session.id)
        #expect(await worker.heard.wait(for: "finished", within: .seconds(5)))
        #expect(worker.heard.lastPayload("finished")?["reason"]?.stringValue == "aborted")
        try await Task.sleep(for: .milliseconds(1200))
        let responsiveExited = worker.exited.withValue { $0 }
        #expect(!worker.heard.kinds.contains(TaskEvent.stateKind) && !responsiveExited)
        await worker.session.close()
    }

    // MARK: - Helpers

    private static func isFinished(_ event: AgentSessionEvent) -> Bool {
        if case .finished = event {
            true
        } else {
            false
        }
    }

    private static func waitUntil(within limit: Duration, _ predicate: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if predicate() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private static func stopScenario(
        _ replies: [StandInProvider.Reply],
        stopServerFirst: Bool = false,
        network: NetworkPath = NetworkPath { true },
        queueing: Bool = false,
        until ready: @escaping @Sendable ([AgentSessionEvent], StandInProvider) -> Bool,
    ) async throws -> ([AgentSessionEvent], Int) {
        let server = try #require(await StandInProvider(replies))
        defer { server.stop() }
        if stopServerFirst {
            server.stop()
        }
        let home = try TemporaryHome()
        defer { home.remove() }
        let session = try await home.session(provider: .registered(server.model()), network: network)
        let recorded = try await Recorded(session)
        try await session.prompt("Hi", messageID: UUID())
        #expect(await waitUntil(within: .seconds(10)) { ready(recorded.events, server) }, "the turn never got there")
        if queueing {
            try await session.prompt("And this", messageID: UUID())
        }
        try await Task.sleep(for: .milliseconds(300))
        let stopped = Date()
        await session.abort()
        let ended = try #require(await recorded.first(Self.isFinished))
        #expect(ended.timeIntervalSince(stopped) < Self.promptly)
        let events = recorded.events
        await session.close()
        return (events, server.requests)
    }

    private static func worker(_ provider: StubProvider, home: TemporaryHome) async throws -> WorkerHarness {
        await APIRegistry.shared.register(provider, scope: provider.api)
        let session = try await home.session(provider: .registered(provider.model), fake: FakeHost())
        let (local, remote) = try WorkerChannel.makePair()
        let (hostEnd, workerEnd) = (WorkerChannel(adopting: local), WorkerChannel(adopting: remote))
        let (heard, exited) = (Heard(), LockedBox(false))
        hostEnd.onEvent { heard.add($0) }
        let state = WorkerState(stopPatience: .milliseconds(500)) { exited.withValue { $0 = true } }
        let context = WorkerContext(assignment: WorkerAssignment(role: .agent, installRoot: "/", home: home.home.path, sessionID: session.id), channel: workerEnd)
        workerEnd.onRequest { await AgentWorker.handle($0, context: context, state: state) }
        hostEnd.start(); workerEnd.start()
        try await state.serve(session, taskID: TaskID("agent-task"), context: context)
        return WorkerHarness(state: state, session: session, host: ApelinService(transport: ChannelTransport(channel: hostEnd)), heard: heard, exited: exited) {
            hostEnd.close(); workerEnd.close()
        }
    }

    private struct WorkerHarness {
        let state: WorkerState, session: AgentSession, host: ApelinService, heard: Heard, exited: LockedBox<Bool>
        let close: @Sendable () -> Void
    }

    private final class Recorded: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(Date, AgentSessionEvent)] = [], reader: Task<Void, Never>?

        init(_ session: AgentSession, afterSeq: UInt64 = 0) async throws {
            let stream = try await session.events(afterSeq: afterSeq)
            reader = Task { [weak self] in for await r in stream {
                self?.lock.withLock { self?.seen.append((Date(), r.event)) }
            } }
        }

        deinit { reader?.cancel() }
        var events: [AgentSessionEvent] {
            lock.withLock { seen.map(\.1) }
        }

        func first(within limit: Duration = .seconds(30), _ matching: @escaping @Sendable (AgentSessionEvent) -> Bool) async -> Date? {
            let found = LockedBox<Date?>(nil)
            _ = await StopTests.waitUntil(within: limit) {
                guard let hit = self.lock.withLock({ self.seen.first { matching($0.1) }?.0 }) else { return false }
                found.withValue { $0 = hit }; return true
            }
            return found.withValue { $0 }
        }
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [(kind: String, payload: ApelinCore.JSONValue?)] = []

        func add(_ frame: ChannelFrame) {
            guard let kind = frame.header.name else { return }
            let payload = frame.body.isEmpty ? nil : try? JSONCoding.decode(ApelinCore.JSONValue.self, from: frame.body)
            lock.withLock { events.append((kind, payload)) }
        }

        var kinds: [String] {
            lock.withLock { events.map(\.kind) }
        }

        func lastPayload(_ kind: String) -> ApelinCore.JSONValue? {
            lock.withLock { events.last { $0.kind == kind }?.payload }
        }

        func wait(for kind: String, within limit: Duration) async -> Bool {
            await StopTests.waitUntil(within: limit) { self.kinds.contains(kind) }
        }
    }

    private final class StubProvider: APIProvider, @unchecked Sendable {
        let api = "stop-watch-test-\(UUID().uuidString.prefix(8))", hears: Bool
        private let lock = NSLock()
        private var waiting: [(AssistantMessageStream.Continuation, Model)] = []

        init(hears: Bool) {
            self.hears = hears
        }

        var model: Model {
            Model(id: "stop-watch", api: api, provider: api)
        }

        func stream(model: Model, context _: Context, options: StreamOptions?) -> AssistantMessageStream {
            let (stream, out) = AssistantMessageStream.makeStream()
            out.push(.start(partial: Self.message(model, .stop)))
            lock.withLock { waiting.append((out, model)) }
            if hears {
                options?.cancellation?.onCancel { [weak self] _ in self?.release(.aborted) }
            }
            return stream
        }

        func release(_ reason: StopReason = .stop) {
            let open = lock.withLock { defer { waiting = [] }; return waiting }
            for (out, model) in open {
                out.end(Self.message(model, reason))
            }
        }

        private static func message(_ model: Model, _ reason: StopReason) -> AssistantMessage {
            AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id, stopReason: reason)
        }
    }
}
