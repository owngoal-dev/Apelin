@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("Scripted session")
struct ScriptedSessionTests {
    private static let removalStep = FauxResponseStep.message(fauxAssistantMessage(
        blocks: [fauxToolCall(name: "apelin_package_remove", arguments: ["reason": "Remove it", "installation_id": "inst-1"])],
        stopReason: .toolUse,
    ))

    private static func withFaux(_ body: (TemporaryHome, FauxProviderRegistration) async throws -> Void) async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        try await body(home, faux)
    }

    private static func open(_ home: TemporaryHome, _ faux: FauxProviderRegistration, id: String = UUID().uuidString, fake: FakeHost = .standard(), digests: MockDigestLedger = MockDigestLedger()) async throws -> AgentSession {
        try await home.session(id: id, provider: .registered(faux.getModel()), mode: .confirm, fake: fake, digests: digests)
    }

    private static func runRemoval(_ session: AgentSession, onApproval: (ApprovalRequest) async throws -> Void) async throws -> [AgentSessionEvent] {
        let stream = try await session.events(afterSeq: 0)
        try await session.prompt("remove it")
        var events: [AgentSessionEvent] = []
        for await record in stream {
            events.append(record.event)
            if case let .approvalRequested(request) = record.event {
                try await onApproval(request)
            }
            if case .finished = record.event {
                break
            }
        }
        return events
    }

    @Test(.timeLimit(.minutes(1)))
    func `a greeting leaves a placeholder available for a later project goal`() async throws {
        try await Self.withFaux { home, provider in
            try home.write("apelin-project.json", #"{"displayName":"\#(home.project.name.rawValue)","autoName":true}"#)
            provider.setResponses([.message(fauxAssistantMessage(#"{"title":"Greeting","projectName":null}"#))])
            let session = try await Self.open(home, provider)
            var events = try await session.events(afterSeq: 0)
            await session.generateTitle(for: "Hello")
            for await record in events {
                if case .titleUpdated = record.event {
                    break
                }
            }
            var records = try await session.log.records(afterSeq: 0)
            let after = try #require(records.last?.seq)
            provider.setResponses([.message(fauxAssistantMessage(#"{"title":"Build a widget","projectName":"Weather Widget"}"#))])
            events = try await session.events(afterSeq: after)
            await Task.yield()
            await session.generateTitle(for: "Build a weather widget in this project")
            for await record in events {
                if case .projectNameSuggested = record.event {
                    break
                }
            }
            records = try await session.log.records(afterSeq: 0)
            #expect(records.count(where: {
                if case .titleUpdated = $0.event {
                    true
                } else {
                    false
                }
            }) == 1 && records.contains { $0.event == .projectNameSuggested("Weather Widget") })
            await session.close()
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func `only a semantic project-name candidate can rename a placeholder`(_ hasProjectIntent: Bool) async throws {
        try await Self.withFaux { home, provider in
            provider.setResponses([.message(fauxAssistantMessage(hasProjectIntent ? #"{"title":"Build a weather widget","projectName":"Weather Widget"}"# : #"{"title":"Greeting","projectName":null}"#))])
            let session = try await Self.open(home, provider)
            let events = try await session.events(afterSeq: 0)
            await session.generateTitle(for: hasProjectIntent ? "Build a weather widget for this project" : "Hello")
            for await record in events {
                if case .titleUpdated = record.event {
                    break
                }
            }
            let names = try await session.log.records(afterSeq: 0).compactMap {
                if case let .projectNameSuggested(name) = $0.event {
                    name
                } else {
                    nil
                }
            }
            #expect(names == (hasProjectIntent ? ["Weather Widget"] : []))
            #expect(try await session.log.readTranscript().isEmpty)
            await session.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `fenced titles, title miss cap, and model-switch title generation stay out of the transcript`() async throws {
        #expect(AgentSession.unfenced("```json\n{\"title\":\"A\"}\n```") == "{\"title\":\"A\"}" && AgentSession.unfenced("```\n{\"title\":\"A\"}\n```") == "{\"title\":\"A\"}" && AgentSession.unfenced("{\"title\":\"A\"}") == "{\"title\":\"A\"}")
        try await Self.withFaux { home, provider in
            let asked = LockedBox(0)
            let unnamed = FauxResponseStep.factory { _, _, _, _ in asked.withValue { $0 += 1 }; return fauxAssistantMessage("```\nnot a title\n```") }
            provider.setResponses(Array(repeating: unnamed, count: AgentSession.maximumTitleMisses + 2))
            let session = try await Self.open(home, provider)
            for _ in 0 ..< AgentSession.maximumTitleMisses + 2 {
                await session.generateTitle(for: "Explain the title view"); await session.waitForTitle()
            }
            #expect(asked.withValue { $0 } == AgentSession.maximumTitleMisses)

            provider.setResponses([.message(fauxAssistantMessage("```json\n{\"title\":\"Title view\",\"projectName\":null}\n```"))])
            let named = try await Self.open(home, provider)
            await named.generateTitle(for: "Explain the title view")
            await named.waitForTitle()
            #expect(try await named.log.records(afterSeq: 0).contains { $0.event == .titleUpdated("Title view") })

            let selected = await registerFauxProvider()
            defer { selected.unregister() }
            selected.setResponses([.message(fauxAssistantMessage("\"Inspect the title view\""))])
            let switched = try await Self.open(home, provider)
            try await switched.configure(provider: .registered(selected.getModel()), thinking: .off, credentials: DeliveredCredentialSource())
            let events = try await switched.events(afterSeq: 0)
            await switched.generateTitle(for: "Inspect the title view and explain its layout")
            var title: String?
            for await record in events {
                if case let .titleUpdated(value) = record.event {
                    title = value; break
                }
            }
            let transcriptEmpty = try await switched.log.readTranscript().isEmpty
            #expect(title == "Inspect the title view" && transcriptEmpty)
            await session.close(); await named.close(); await switched.close()
        }
    }

    @Test
    func `file_edit → apelin_project_build → apelin_package_install → apelin_package_confirm_loaded through a mock host`() async throws {
        try await Self.withFaux { home, faux in
            try home.write("Sources/Tweak.m", "static BOOL enabled = NO;\n")
            faux.setResponses([
                .message(fauxAssistantMessage(blocks: [fauxText("Enabling the hook."), fauxToolCall(name: "file_edit", arguments: ["reason": "Turn the hook on", "path": "Sources/Tweak.m", "old_text": "enabled = NO", "new_text": "enabled = YES"])], stopReason: .toolUse)),
                .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_project_build", arguments: ["reason": "Build it", "configuration": "debug"])], stopReason: .toolUse)),
                .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_package_install", arguments: ["reason": "Install it", "artifact_id": "artifact-1", "artifact_digest": "deb-digest-1"])], stopReason: .toolUse)),
                .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_package_confirm_loaded", arguments: ["reason": "Check it loaded", "build_id": "build-1", "target": "SpringBoard"])], stopReason: .toolUse)),
                .message(fauxAssistantMessage("Installed and loaded in SpringBoard.")),
            ])
            let ledger = MockDigestLedger()
            await ledger.change(.packaging, to: "packaging-with-postinst")
            let fake = FakeHost.standard()
            let id = UUID().uuidString
            let session = try await Self.open(home, faux, id: id, fake: fake, digests: ledger)
            let stream = try await session.events(afterSeq: 0)
            let app = Task { () -> [SessionEventRecord] in
                var seen: [SessionEventRecord] = []
                for await record in stream {
                    seen.append(record)
                    if case let .approvalRequested(request) = record.event {
                        await ledger.record(request, decision: .approve(.once))
                        try? await session.approve(requestID: request.id, decision: .approve(.once))
                    }
                    if case .finished = record.event {
                        break
                    }
                }
                return seen
            }
            try await session.prompt("Turn the hook on, build, install and check it loaded.")
            let records = await app.value
            await session.waitForIdle()

            #expect(try home.read("Sources/Tweak.m") == "static BOOL enabled = YES;\n" && fake.operations.first == .gitStatus && fake.requests(BuildStartRequest.self).count == 1)
            let installReq = try #require(fake.requests(InstallPackageRequest.self).first)
            let confirmReq = try #require(fake.requests(ConfirmLoadedRequest.self).first)
            #expect(installReq.artifactID == "artifact-1" && installReq.digest == "deb-digest-1" && confirmReq.buildID == "build-1" && confirmReq.targetID == "SpringBoard")

            let events = records.map(\.event)
            #expect(records.map(\.seq) == Array(1 ... UInt64(records.count)) && events.first == .promptSubmitted(text: "Turn the hook on, build, install and check it loaded."))
            let toolOrder = events.compactMap { event -> String? in
                switch event {
                case let .toolCallStarted(c): "start:\(c.name)"
                case let .toolCallFinished(r): "end:\(r.name)\(r.isError ? ":error" : "")"
                case let .approvalRequested(r): "ask:\(r.tool)"
                case .approvalResolved: "resolved"
                default: nil
                }
            }
            let patchCall = events.compactMap {
                if case let .toolCallStarted(c) = $0, c.name == "file_edit" {
                    c
                } else {
                    nil
                }
            }.first
            let patchResult = events.compactMap {
                if case let .toolCallFinished(r) = $0, r.name == "file_edit" {
                    r
                } else {
                    nil
                }
            }.first
            #expect(patchCall?.arguments.contains("Turn the hook on") == true && patchResult?.output.split(separator: "\n").first?.hasSuffix("(1 replacement, +1 -1)") == true)
            #expect(toolOrder == ["start:file_edit", "end:file_edit", "start:apelin_project_build", "end:apelin_project_build", "start:apelin_package_install", "ask:apelin_package_install", "resolved", "end:apelin_package_install", "start:apelin_package_confirm_loaded", "end:apelin_package_confirm_loaded"])
            #expect(events.contains(.messageFinished(text: "Installed and loaded in SpringBoard.")) && events.last == .finished(reason: .completed))

            let lastSeq = await session.log.lastSeq
            await session.close()
            faux.setResponses([.message(fauxAssistantMessage("Still loaded."))])
            let resumed = try await Self.open(home, faux, id: id, fake: fake, digests: ledger)
            #expect(try await resumed.log.readTranscript().count >= 9)
            let replay = try await resumed.events(afterSeq: lastSeq)
            try await resumed.prompt("Is it still loaded?")
            var tail: [SessionEventRecord] = []
            for await record in replay {
                tail.append(record); if case .finished = record.event {
                    break
                }
            }
            #expect(tail.first?.seq == lastSeq + 1 && tail.contains { $0.event == .messageFinished(text: "Still loaded.") })
            await resumed.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `abort while waiting, queued message during run, and queued message dropped on abort behave cleanly`() async throws {
        try await Self.withFaux { home, faux in
            faux.setResponses([Self.removalStep, .message(fauxAssistantMessage("never reached"))])
            let fake = FakeHost.standard()
            let s1 = try await Self.open(home, faux, fake: fake)
            let e1 = try await Self.runRemoval(s1) { _ in await s1.abort() }
            #expect(e1.last == .finished(reason: .aborted) && fake.operations == [.gitStatus, .installationList])
            #expect(await s1.pendingApprovals.isEmpty)
            await s1.close()

            faux.setResponses([Self.removalStep, .message(fauxAssistantMessage("Removed, and noted."))])
            let s2 = try await Self.open(home, faux)
            let queuedID = UUID()
            let e2 = try await Self.runRemoval(s2) { req in
                try await s2.prompt("and keep the logs", messageID: queuedID)
                try await s2.approve(requestID: req.id, decision: .approve(.once))
            }
            let queuedAt = try #require(e2.firstIndex {
                if case .userMessageQueued(queuedID, "and keep the logs", _) = $0 {
                    true
                } else {
                    false
                }
            })
            let takenAt = try #require(e2.firstIndex {
                if case .userMessage(queuedID, "and keep the logs", _) = $0 {
                    true
                } else {
                    false
                }
            })
            let toolDoneAt = try #require(e2.firstIndex {
                if case .toolCallFinished = $0 {
                    true
                } else {
                    false
                }
            })
            #expect(queuedAt < toolDoneAt && toolDoneAt < takenAt)
            await s2.close()

            faux.setResponses([Self.removalStep, .message(fauxAssistantMessage("never reached"))])
            let s3 = try await Self.open(home, faux)
            let droppedID = UUID()
            let e3 = try await Self.runRemoval(s3) { _ in
                try await s3.prompt("and keep the logs", messageID: droppedID)
                await s3.abort()
            }
            #expect(e3.contains(.queuedMessagesDropped(ids: [droppedID])))
            await s3.waitForIdle()
            let recorded = try await s3.log.records(afterSeq: 0).map(\.event)
            #expect(recorded.count(where: { $0 == .finished(reason: .aborted) }) == 1 && !recorded.contains {
                if case .userMessage(droppedID, _, _) = $0 {
                    true
                } else {
                    false
                }
            })
            await s3.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a message queued when the run fails starts the next run, and is read once`() async throws {
        try await Self.withFaux { home, faux in
            let entered = AsyncStream<Void>.makeStream()
            let queued = AsyncStream<Void>.makeStream()
            let seen = LockedBox("")
            faux.setResponses([
                .factory { _, _, _, _ in
                    entered.continuation.yield()
                    for await _ in queued.stream {
                        break
                    }
                    return fauxAssistantMessage("", stopReason: .error, errorMessage: "400 invalid_request_error: malformed request")
                },
                .factory { context, _, _, _ in
                    let text = context.messages.compactMap { message -> String? in
                        guard case let .user(user) = message else { return nil }
                        return user.content.compactMap {
                            if case let .text(c) = $0 {
                                c.text
                            } else {
                                nil
                            }
                        }.joined()
                    }.joined(separator: "\n")
                    seen.withValue { $0 = text }
                    return fauxAssistantMessage("Kept them.")
                },
            ])
            let session = try await Self.open(home, faux)
            let stream = try await session.events(afterSeq: 0)
            try await session.prompt("build it", messageID: UUID())
            for await _ in entered.stream {
                break
            }
            let later = UUID()
            try await session.prompt("and keep the logs", messageID: later)
            queued.continuation.yield()
            var events: [AgentSessionEvent] = []
            var finished: [FinishReason] = []
            for await record in stream {
                events.append(record.event)
                if case .queuedMessagesDropped = record.event {
                    break
                }
                if case let .finished(reason) = record.event {
                    finished.append(reason); if finished.count == 2 {
                        break
                    }
                }
            }
            #expect(finished == [.failed, .completed] && !events.contains {
                if case .queuedMessagesDropped = $0 {
                    true
                } else {
                    false
                }
            })
            let failedAt = try #require(events.firstIndex { $0 == .finished(reason: .failed) })
            let takenAt = try #require(events.firstIndex {
                if case .userMessage(later, "and keep the logs", _) = $0 {
                    true
                } else {
                    false
                }
            })
            #expect(failedAt < takenAt && seen.withValue { $0 }.components(separatedBy: "and keep the logs").count == 2)
            await session.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `lost connection records localized description and missing credentials refuse to open`() async throws {
        try await Self.withFaux { home, faux in
            let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [
                NSLocalizedDescriptionKey: "The Internet connection appears to be offline.",
                NSUnderlyingErrorKey: NSError(domain: "kCFErrorDomainCFNetwork", code: -1009),
            ])
            var reply = fauxAssistantMessage("", stopReason: .error, errorMessage: String(describing: offline))
            reply.failure = ProviderFailure(message: String(describing: offline), shouldRetry: false)
            faux.setResponses([.message(reply)])
            let session = try await Self.open(home, faux)
            let stream = try await session.events(afterSeq: 0)
            try await session.prompt("build it", messageID: UUID())
            var errors: [String] = []
            for await record in stream {
                if case let .error(message, _) = record.event {
                    errors.append(message)
                }
                if case .finished = record.event {
                    break
                }
            }
            #expect(errors == ["The Internet connection appears to be offline."])
            await session.close()
            await #expect(throws: ProviderResolutionError.missingCredentials("github-copilot")) {
                _ = try await home.session(provider: .githubCopilot(model: "claude-sonnet-5.5"), mode: .confirm)
            }
        }
    }
}
