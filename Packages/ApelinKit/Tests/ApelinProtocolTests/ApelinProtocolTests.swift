import ApelinCore
@testable import ApelinProtocol
import Darwin
import Foundation
import XCTest

final class OperationTableTests: XCTestCase {
    func testEveryOperationHasItsOwnRequestTypeAndAttachKinds() {
        var seen = Set<String>()
        for op in AppOperation.allCases {
            let type = op.requestType
            XCTAssertEqual(type.operation, op, "\(type) names \(type.operation), not \(op)")
            XCTAssertTrue(seen.insert(String(describing: type)).inserted, "\(type) serves two operations")
        }
        for kind in [TaskKind.environment, .build, .install, .agent, .terminal, .logStream, .confirmLoaded, .signIn] {
            XCTAssertTrue(kind.attachOperation.requestType is any TaskAttachRequest.Type, "\(kind)")
        }
    }

    func testSignInAndProviderWireNames() throws {
        let typed = AgentSignInRespondRequest(taskID: TaskID("t"), fields: [.apiKey: "k", .baseURL: "u", .defaultModel: "m", .apiFormat: AgentOpenAICompatibleAPI.responses.rawValue])
        XCTAssertEqual(typed.values, ["apiKey": "k", "baseUrl": "u", "defaultModel": "m", "apiFormat": "responses"])
        XCTAssertEqual(AgentSignInField.apiFormat.rawValue, "apiFormat")
        XCTAssertEqual(AgentOpenAICompatibleAPI.allCases.map(\.rawValue), ["chatCompletions", "responses"])
        for format in AgentOpenAICompatibleAPI.allCases {
            XCTAssertEqual(try JSONCoding.decode(AgentOpenAICompatibleAPI.self, from: JSONCoding.encode(format)), format)
        }
        XCTAssertThrowsError(try JSONCoding.decode(AgentOpenAICompatibleAPI.self, from: Data(#""unknown""#.utf8)))
        let decoded = try JSONCoding.decode(AgentSignInRespondRequest.self, from: Data(#"{"taskID":"t","values":{"callbackURL":"http://localhost:53692/callback?code=c"}}"#.utf8))
        XCTAssertEqual(decoded.values[AgentSignInField.callbackURL.rawValue], "http://localhost:53692/callback?code=c")
        let signIn = try JSONCoding.decode(AgentSignInRequest.self, from: Data(#"{"provider":"anthropicOAuth"}"#.utf8))
        XCTAssertEqual(signIn.provider, .anthropicOAuth); XCTAssertNil(signIn.method)
        let byKey = try JSONCoding.decode(AgentSignInRequest.self, from: Data(#"{"provider":"openRouter","method":"apiKey"}"#.utf8))
        XCTAssertEqual(byKey.provider, .openRouter); XCTAssertEqual(byKey.method, .apiKey)
        XCTAssertEqual(TaskHandle(taskID: TaskID("t"), kind: .signIn).attachOperation, .agentAttach)

        let second = AgentProvider.openAICompatibleEndpoint(2)
        XCTAssertEqual(second.rawValue, "openAICompatible.2")
        XCTAssertEqual(AgentProvider(rawValue: "openAICompatible.2"), second)
        XCTAssertEqual(try JSONCoding.decode(AgentProvider.self, from: Data(#""openAICompatible.17""#.utf8)), .openAICompatibleEndpoint(17))
        XCTAssertEqual(try String(decoding: JSONCoding.encode(second), as: UTF8.self), #""openAICompatible.2""#)
        XCTAssertNotEqual(second, .openAICompatible); XCTAssertNotEqual(second, .openAICompatibleEndpoint(3))
        XCTAssertEqual(second.kind, .openAICompatible); XCTAssertEqual(AgentProvider.deepSeek.kind, .deepSeek)
        XCTAssertFalse(AgentProvider.allCases.contains(second))
        for bad in ["openAICompatible.", "openAICompatible.1", "openAICompatible.0", "openAICompatible.100",
                    "openAICompatible.02", "openAICompatible.+2", "openAICompatible.2 ", "openAICompatible.two",
                    "openAICompatible.-2", "openaicompatible.2", "deepSeek.2", "nobody"]
        {
            XCTAssertNil(AgentProvider(rawValue: bad), bad)
            XCTAssertThrowsError(try JSONCoding.decode(AgentProvider.self, from: Data("\"\(bad)\"".utf8)), bad)
        }
        XCTAssertEqual(try JSONCoding.decode(AgentSignInRequest.self, from: Data(#"{"provider":"openAICompatible.3","method":"apiKey"}"#.utf8)).provider, .openAICompatibleEndpoint(3))

        XCTAssertEqual(AgentProvider.allCases.prefix(4).map(\.rawValue), ["githubCopilot", "anthropic", "anthropicOAuth", "openAICompatible"])
        for provider in AgentProvider.allCases {
            XCTAssertEqual(try JSONCoding.decode(AgentProvider.self, from: Data("\"\(provider.rawValue)\"".utf8)), provider)
        }
        XCTAssertNil(try JSONCoding.decode(AgentAccount.self, from: Data(#"{"provider":"githubCopilot","method":"deviceCode","signedIn":false}"#.utf8)).alternativeMethods)

        XCTAssertEqual(Set(AgentProvider.retired.map(\.name)), ["antigravity"])
        XCTAssertEqual(AgentProvider.retired.map(\.storeID), ["antigravity", "agy"])
        for retired in AgentProvider.retired {
            XCTAssertNil(AgentProvider(rawValue: retired.name))
            XCTAssertThrowsError(try JSONCoding.decode(AgentProvider.self, from: Data("\"\(retired.name)\"".utf8)))
            XCTAssertThrowsError(try JSONCoding.decode(AgentOpenRequest.self, from: Data("{\"provider\":\"\(retired.name)\",\"model\":\"m\"}".utf8)))
        }
    }

    func testHandWrittenRequestsAndUIActionWire() throws {
        XCTAssertEqual(try JSONCoding.decode(ToolchainSetupRequest.self, from: Data(#"{"source":{"appleCatalog":{}},"components":["c"]}"#.utf8)).source, .appleCatalog(productID: nil))
        XCTAssertEqual(try JSONCoding.decode(UIActionRequest.self, from: Data(#"{"action":{"tap":{"x":10,"y":20}}}"#.utf8)).action, .tap(x: 10, y: 20))
        XCTAssertEqual(try JSONCoding.decode(SDKImportRequest.self, from: Data(#"{"source":{"repository":{"url":"u","branch":"b"}}}"#.utf8)).source, .repository(url: "u", branch: "b"))
        let confirm = try JSONCoding.decode(ConfirmLoadedRequest.self, from: Data(#"{"buildID":"B-1","targetID":"com.apple.springboard","trigger":"respring","imageCheck":"regionPaths"}"#.utf8))
        XCTAssertEqual(confirm.trigger, .respring); XCTAssertEqual(confirm.imageCheck, .regionPaths)
        XCTAssertNil(try JSONCoding.decode(ConfirmLoadedRequest.self, from: Data(#"{"buildID":"B-1","targetID":"SpringBoard"}"#.utf8)).imageCheck)

        XCTAssertEqual(try JSONCoding.decode(UIActionResponse.self, from: Data("{}".utf8)), UIActionResponse())
        let typed = UIActionResponse(typedTextMatches: false, fieldValues: ["Hello wrd"])
        XCTAssertEqual(try JSONCoding.decode(UIActionResponse.self, from: JSONCoding.encode(typed)), typed)
        XCTAssertEqual(try String(decoding: JSONCoding.encode(UIActionResponse()), as: UTF8.self), "{}")
    }

    func testVideoPartsCountOnceAndOldAttachmentsStillDecode() throws {
        func prompt(_ videos: [AgentVideoPart?]) -> AgentPromptRequest {
            AgentPromptRequest(sessionID: "s", text: "t", attachments: videos.enumerated().map { AgentInputAttachment(descriptor: DescriptorSlot(index: $0), name: "n", mimeType: "m", video: $1) })
        }
        func video(_ id: String, frames: Int, files: Int = 1) -> [AgentVideoPart?] {
            Array(repeating: AgentVideoPart(id: id, name: "v"), count: files) + (0 ..< frames).map { AgentVideoPart(id: id, name: "v", time: Double($0)) }
        }
        XCTAssertTrue(prompt([]).isWithinAttachmentLimits)
        XCTAssertTrue(prompt(Array(repeating: nil, count: 8)).isWithinAttachmentLimits)
        XCTAssertFalse(prompt(Array(repeating: nil, count: 9)).isWithinAttachmentLimits)
        XCTAssertTrue(prompt(video("a", frames: 8) + Array(repeating: nil, count: 7)).isWithinAttachmentLimits)
        XCTAssertFalse(prompt(video("a", frames: 8) + Array(repeating: nil, count: 8)).isWithinAttachmentLimits)
        XCTAssertFalse(prompt(video("a", frames: 9)).isWithinAttachmentLimits)
        XCTAssertFalse(prompt(video("a", frames: 1, files: 2)).isWithinAttachmentLimits)
        XCTAssertTrue(prompt((0 ..< 8).flatMap { video("\($0)", frames: 7) }).isWithinAttachmentLimits)
        XCTAssertFalse(prompt((0 ..< 8).flatMap { video("\($0)", frames: 8) }).isWithinAttachmentLimits)

        let old = try JSONDecoder().decode(AgentAttachment.self, from: Data(#"{"path":"p","name":"n","mimeType":"m"}"#.utf8))
        XCTAssertEqual(old, AgentAttachment(path: "p", name: "n", mimeType: "m"))
        XCTAssertFalse(try String(decoding: JSONEncoder().encode(old), as: UTF8.self).contains("video"))
        let sent = prompt(video("a", frames: 1))
        XCTAssertEqual(try WireRequest(sent).decode(AgentPromptRequest.self).attachments, sent.attachments)
    }

    func testApprovalModeScreenConsentAndEnvelopeRoundTrip() throws {
        for (raw, mode, asks) in [("relaxed", ApprovalMode.relaxed, false), ("confirm", .confirm, true), ("full", .full, false)] {
            XCTAssertEqual(ApprovalMode(rawValue: raw), mode)
            XCTAssertEqual(mode.asks, asks)
            XCTAssertEqual(try JSONCoding.decode(ApprovalMode.self, from: JSONCoding.encode(mode)), mode)
        }
        let open = try JSONCoding.decode(AgentOpenRequest.self, from: Data(#"{"approvalMode":"confirm"}"#.utf8))
        XCTAssertEqual(open.approvalMode, .confirm); XCTAssertNil(open.asksBeforeScreen); XCTAssertTrue(ScreenConsent.asks(open.asksBeforeScreen))
        XCTAssertFalse(try ScreenConsent.asks(WireRequest(AgentOpenRequest(asksBeforeScreen: false)).decode(AgentOpenRequest.self).asksBeforeScreen))
        XCTAssertEqual(try WireRequest(AgentPromptRequest(sessionID: "s", text: "t", asksBeforeScreen: true)).decode(AgentPromptRequest.self).asksBeforeScreen, true)
        XCTAssertNil(try WireRequest(AgentPromptRequest(sessionID: "s", text: "t")).decode(AgentPromptRequest.self).asksBeforeScreen)
        XCTAssertTrue(ScreenConsent.usesScreen(.argv(["icli", "url", "open", "https://example.com"])))
        XCTAssertTrue(ScreenConsent.usesScreen(.script(interpreter: "sh", source: "icli screen info | head")))
        XCTAssertFalse(ScreenConsent.usesScreen(.argv(["make", "all"])))

        let root = AgentRunCodeRequest(sessionID: "s", spec: .argv(["irisin-cli", "install"]), approval: .relaxed, asRoot: true)
        XCTAssertEqual(try WireRequest(root).decode(AgentRunCodeRequest.self).asRoot, true)
        let mobile = try JSONCoding.decode(AgentRunCodeRequest.self, from: Data(#"{"sessionID":"s","spec":{"argv":{"_0":["make"]}},"workingDirectory":".","timeoutSeconds":120,"approval":{"relaxed":{}}}"#.utf8))
        XCTAssertNil(mobile.asRoot)
        XCTAssertEqual(try WireRequest(AgentApproveRequest(sessionID: "s", approvalID: "a", decision: .approve, ownerVerified: true)).decode(AgentApproveRequest.self).ownerVerified, true)
        XCTAssertNil(try JSONCoding.decode(AgentApproveRequest.self, from: Data(#"{"sessionID":"s","approvalID":"a","decision":"approve"}"#.utf8)).ownerVerified)
        let pol = try WireRequest(AgentUpdatePolicyRequest(sessionID: "s", approvalMode: .relaxed, asksBeforeScreen: false)).decode(AgentUpdatePolicyRequest.self)
        XCTAssertEqual(pol.sessionID, "s"); XCTAssertEqual(pol.approvalMode, .relaxed); XCTAssertEqual(pol.asksBeforeScreen, false)
        let skillReq = try WireRequest(AgentSkillListRequest(includeBodies: false, name: "demo")).decode(AgentSkillListRequest.self)
        XCTAssertEqual(skillReq.includeBodies, false); XCTAssertEqual(skillReq.name, "demo")
        let legacySkill = try JSONCoding.decode(AgentSkill.self, from: Data(#"{"name":"s","description":"d","source":"user","body":"b","files":[]}"#.utf8))
        XCTAssertNil(legacySkill.isEnabled); XCTAssertTrue(legacySkill.isEnabledForChats)
        XCTAssertFalse(AgentSkill(name: "s", description: "d", source: .user, body: "", isEnabled: false).isEnabledForChats)
        XCTAssertEqual(RunCodeApproval.rootCommandDetail, "rootCommand")

        let req = try WireRequest(BuildStartRequest(projectID: "p1", configuration: .release))
        XCTAssertEqual(req.operation, .buildStart); XCTAssertEqual(req.protocolVersion, Wire.protocolVersion)
        XCTAssertEqual(try req.decode(BuildStartRequest.self).projectID, "p1")
        XCTAssertThrowsError(try req.decode(BuildCancelRequest.self))
    }
}

struct LoopbackTransport: ApelinTransport {
    let handler: @Sendable (WireRequest) -> WireReply
    func call(_ request: WireRequest, descriptors _: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        (handler(request), [])
    }
}

final class DescriptorTransport: ApelinTransport, @unchecked Sendable {
    let handler: @Sendable (WireRequest, [OwnedDescriptor]) -> (WireReply, [OwnedDescriptor])
    init(handler: @escaping @Sendable (WireRequest, [OwnedDescriptor]) -> (WireReply, [OwnedDescriptor])) {
        self.handler = handler
    }

    func call(_ request: WireRequest, descriptors: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        handler(request, descriptors)
    }
}

final class ServiceAndChannelTests: XCTestCase {
    func testTypedUntypedErrorsAndEventsPerTaskKind() async throws {
        let service = ApelinService(transport: LoopbackTransport { request in
            switch request.operation {
            case .hello: return .success(request.requestID, HelloResponse(installRoot: "/var/jb"))
            case .projectCreate:
                let c = try! request.decode(ProjectCreateRequest.self)
                return .success(request.requestID, ProjectCreateResponse(projectID: "id-1", name: c.name, path: "/p/\(c.name)"))
            default: return .failure(request.requestID, .unimplemented(request.operation))
            }
        })
        let hello = try await service.hello()
        XCTAssertEqual(hello.installRoot, "/var/jb")
        do { _ = try await service.toolchainStatus(); XCTFail("expected unimplemented") }
        catch let e as ApelinError { XCTAssertEqual(e.code, .unimplemented) }

        let createReq: JSONValue = .object(["templateID": .string("tweak/objc"), "name": .string("Hello"), "values": .object([:])])
        let (resp, _) = try await service.sendUntyped(.projectCreate, request: createReq)
        XCTAssertEqual(resp.value(at: "projectID"), .string("id-1"))
        do { _ = try await service.sendUntyped(.projectCreate, request: .object([:])); XCTFail("expected badRequest") }
        catch let e as ApelinError { XCTAssertEqual(e.code, .badRequest) }

        // events(of:) dispatches each TaskKind's attachOperation and replays after afterSeq.
        let all = (1 ... 5).map { TaskEvent(seq: EventSeq(UInt64($0)), kind: "log", payload: .number(Double($0))) }
        for kind in [TaskKind.environment, .build, .install, .agent, .terminal, .logStream, .confirmLoaded, .signIn] {
            let eventsService = ApelinService(transport: LoopbackTransport { request in
                XCTAssertEqual(request.operation, kind.attachOperation, "\(kind)")
                let payload = try! JSONCoding.decode(JSONValue.self, from: request.payload)
                let after = EventSeq(UInt64(payload["afterSeq"]?.doubleValue ?? 0))
                let pending = all.filter { $0.seq > after }.prefix(2)
                let last = pending.last?.seq ?? after
                return .success(request.requestID, TaskEventBatch(taskID: TaskID("t"), events: Array(pending), state: last.rawValue == 5 ? .succeeded : .running, lastSeq: last, finished: last.rawValue == 5))
            })
            var seqs: [UInt64] = []
            for try await event in eventsService.events(of: TaskHandle(taskID: TaskID("t"), kind: kind), afterSeq: EventSeq(1)) {
                seqs.append(event.seq.rawValue)
            }
            XCTAssertEqual(seqs, [2, 3, 4, 5], "\(kind)")
        }
    }

    func testConfirmLoadedReadsFinalStateAndThrowsWithoutAnswer() async throws {
        let answer = ConfirmLoadedResponse(loaded: true, evidence: [
            LoadEvidence(kind: "log", passed: true, detail: "confirmed: Marker logged by pid 55."),
            LoadEvidence(kind: "image", passed: false, detail: "notRead: the image check is off"),
        ])
        let final = try TaskEvent(seq: EventSeq(2), kind: TaskEvent.stateKind, payload: .object([
            "state": .string("succeeded"), ConfirmLoadedResponse.stateMember: JSONValue(encoding: answer),
        ]))
        let service = ApelinService(transport: LoopbackTransport { request in
            switch request.operation {
            case .confirmLoaded:
                XCTAssertEqual(try! request.decode(ConfirmLoadedRequest.self).trigger, .respring)
                return .success(request.requestID, TaskHandle(taskID: TaskID("c1"), kind: .confirmLoaded))
            case .confirmLoadedAttach:
                let attach = try! request.decode(ConfirmLoadedAttachRequest.self)
                let all = [TaskEvent(seq: EventSeq(1), kind: "stage", payload: .object(["stage": .string("listening")])), final]
                return .success(request.requestID, TaskEventBatch(taskID: attach.taskID, events: all.filter { $0.seq > attach.afterSeq }, state: .succeeded, lastSeq: EventSeq(2), finished: true))
            default: return .failure(request.requestID, .unimplemented(request.operation))
            }
        })
        let loaded = try await service.confirmLoaded(buildID: "B-1", targetID: "SpringBoard", trigger: .respring)
        XCTAssertEqual(loaded, answer)

        let interrupted = TaskEvent(seq: EventSeq(1), kind: TaskEvent.stateKind, payload: .object(["state": .string("interrupted"), "message": .string("stopped")]))
        XCTAssertThrowsError(try ConfirmLoadedResponse.from(finalState: interrupted)) { XCTAssertEqual(($0 as? ApelinError)?.code, .unavailable) }
        let failed = TaskEvent(seq: EventSeq(1), kind: TaskEvent.stateKind, payload: .object(["state": .string("failed"), "message": .string("exited")]))
        XCTAssertThrowsError(try ConfirmLoadedResponse.from(finalState: failed)) { XCTAssertEqual(($0 as? ApelinError)?.message, "exited") }
    }

    func testToolHostFilesTravelBothWaysAndMissingDescriptorErrors() async throws {
        func pipeEnd(_ text: String) -> OwnedDescriptor {
            var fds: [Int32] = [-1, -1]; XCTAssertEqual(pipe(&fds), 0)
            _ = text.withCString { write(fds[1], $0, strlen($0)) }; close(fds[1])
            return OwnedDescriptor(adopting: fds[0])
        }
        func readFD(_ fd: OwnedDescriptor) -> String {
            var buf = [UInt8](repeating: 0, count: 64)
            let count = Darwin.read(fd.rawValue, &buf, buf.count)
            return String(decoding: buf.prefix(max(0, count)), as: UTF8.self)
        }
        let service = ApelinService(transport: DescriptorTransport { request, descriptors in
            let call = try! request.decode(ToolHostCallRequest.self)
            XCTAssertEqual(call.attachments.map(\.descriptor.index), [0, 1])
            XCTAssertEqual(call.attachments.map(\.argument), ["binary", nil])
            let response = ToolHostCallResponse(text: "ok", attachments: [
                ToolHostAttachment(descriptor: DescriptorSlot(index: 1), name: "second", byteCount: 3, sha256: "sha256:b"),
                ToolHostAttachment(descriptor: DescriptorSlot(index: 0), name: "first", mimeType: "text/plain", byteCount: 3, sha256: "sha256:a"),
            ])
            return (.success(request.requestID, response), [descriptors[0], descriptors[1]])
        })
        let (response, received) = try await service.toolHostCall(ToolHostCallRequest(sessionID: "s", tool: "t"), files: [
            ToolHostOutgoingFile(descriptor: pipeEnd("one"), argument: "binary", name: "a"),
            ToolHostOutgoingFile(descriptor: pipeEnd("two")),
        ])
        XCTAssertEqual(response.text, "ok")
        XCTAssertEqual(received.map(\.attachment.name), ["second", "first"])
        XCTAssertEqual(received.map { readFD($0.descriptor) }, ["two", "one"])

        let missing = ApelinService(transport: DescriptorTransport { req, _ in
            (.success(req.requestID, ToolHostCallResponse(text: "", attachments: [ToolHostAttachment(descriptor: DescriptorSlot(index: 0), byteCount: 1, sha256: "sha256:x")])), [])
        })
        do { _ = try await missing.toolHostCall(ToolHostCallRequest(sessionID: "s", tool: "t"), files: []); XCTFail("expected error") }
        catch let e as ApelinError { XCTAssertEqual(e.code, .internal) }

        let call = try JSONCoding.decode(ToolHostCallRequest.self, from: Data(#"{"sessionID":"s","tool":"symbols","arguments":{"binary":"/usr/lib/dyld"}}"#.utf8))
        XCTAssertEqual(call.attachments, [])
        XCTAssertEqual(call.arguments.value(at: "binary"), .string("/usr/lib/dyld"))
    }

    func testWorkerChannelDescriptorsReasonsEventsAndClose() async throws {
        // Error reasons & backwards/forwards compatibility
        let (a1, b1) = try WorkerChannel.makePair()
        let (host1, worker1) = (WorkerChannel(adopting: a1), WorkerChannel(adopting: b1))
        defer { host1.close(); worker1.close() }
        host1.onRequest { req in
            (.failure(req.request.requestID, req.request.requestID == "with-reason" ? RunCodeApproval.presetRefusal : ApelinError(.denied, "no reason")), [])
        }
        host1.start(); worker1.start()
        var req = try WireRequest(ProjectCheckRequest(projectID: "p"))
        req.requestID = "with-reason"
        if case let .failure(err) = try await worker1.call(req).0.result {
            XCTAssertEqual(err.reason, .notAPreset); XCTAssertEqual(err.code, .denied)
        } else {
            XCTFail()
        }
        req.requestID = "without"
        if case let .failure(err) = try await worker1.call(req).0.result {
            XCTAssertNil(err.reason)
        } else {
            XCTFail()
        }
        let old = try JSONCoding.decode(ApelinError.self, from: Data(#"{"code":"denied","message":"m"}"#.utf8))
        XCTAssertEqual(old, ApelinError(.denied, "m"))
        XCTAssertFalse(try String(decoding: JSONCoding.encode(old), as: UTF8.self).contains("reason"))
        XCTAssertEqual(try JSONCoding.decode(ApelinError.self, from: Data(#"{"code":"denied","message":"m","reason":"later"}"#.utf8)).reason?.rawValue, "later")

        // Bidirectional descriptors
        let (a2, b2) = try WorkerChannel.makePair()
        let (host2, worker2) = (WorkerChannel(adopting: a2), WorkerChannel(adopting: b2))
        defer { host2.close(); worker2.close() }
        worker2.onRequest { req in
            var byte: UInt8 = 0
            let fd = req.descriptors.first?.rawValue ?? -1; lseek(fd, 0, SEEK_SET); _ = read(fd, &byte, 1)
            var pipes: [Int32] = [-1, -1]; pipe(&pipes)
            var out: UInt8 = byte + 1; _ = write(pipes[1], &out, 1); close(pipes[1])
            return (.success(req.request.requestID, ProjectCheckResponse(passed: req.taskID == TaskID("t1"))), [OwnedDescriptor(adopting: pipes[0])])
        }
        host2.start(); worker2.start()
        let path = NSTemporaryDirectory() + "apelin-channel-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path, contents: Data([41])); defer { unlink(path) }
        let (reply, fds) = try await host2.call(WireRequest(ProjectCheckRequest(projectID: "p")), descriptors: [OwnedDescriptor(adopting: open(path, O_RDONLY))], taskID: TaskID("t1"))
        XCTAssertTrue(try JSONCoding.decode(ProjectCheckResponse.self, from: reply.result.get()).passed)
        var got: UInt8 = 0; XCTAssertEqual(fds.count, 1); XCTAssertEqual(read(fds[0].rawValue, &got, 1), 1); XCTAssertEqual(got, 42)

        // Unhandled request -> unimplemented, events arrive, closed peer fails pending call
        let (a3, b3) = try WorkerChannel.makePair()
        let (host3, worker3) = (WorkerChannel(adopting: a3), WorkerChannel(adopting: b3))
        defer { host3.close(); worker3.close() }
        let received = expectation(description: "event")
        host3.onEvent { frame in
            XCTAssertEqual(frame.header.name, "log"); XCTAssertEqual(frame.header.taskID, TaskID("t"))
            XCTAssertEqual(try? JSONCoding.decode(JSONValue.self, from: frame.body), .string("hi"))
            received.fulfill()
        }
        host3.start(); worker3.start()
        if case let .failure(err) = try await host3.call(WireRequest(SDKListRequest())).0.result {
            XCTAssertEqual(err.code, .unimplemented)
        } else {
            XCTFail()
        }
        try worker3.sendEvent(taskID: TaskID("t"), kind: "log", payload: .string("hi"))
        await fulfillment(of: [received], timeout: 5)

        let (a4, b4) = try WorkerChannel.makePair()
        let host4 = WorkerChannel(adopting: a4); host4.start(); close(b4)
        do { _ = try await host4.call(WireRequest(SDKListRequest())); XCTFail("expected unavailable") }
        catch let e as ApelinError { XCTAssertEqual(e.code, .unavailable) }
    }
}

final class ProtocolDomainRuleTests: XCTestCase {
    func testAgentModelLimitsAndBudget() throws {
        XCTAssertTrue(AgentModelLimits().isAutomatic)
        for valid in [AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000), AgentModelLimits(contextWindow: 1024), AgentModelLimits(maxOutputTokens: 1), AgentModelLimits(), AgentModelLimits(maxOutputTokens: 140_000)] {
            XCTAssertEqual(valid.problems(), [])
        }
        XCTAssertEqual(AgentModelLimits(contextWindow: 1023).problems(), [.contextWindowOutOfRange])
        XCTAssertEqual(AgentModelLimits(contextWindow: 10_000_001).problems(), [.contextWindowOutOfRange])
        XCTAssertEqual(AgentModelLimits(maxOutputTokens: 0).problems(), [.maxOutputOutOfRange])
        XCTAssertEqual(AgentModelLimits(maxOutputTokens: 1_000_001).problems(), [.maxOutputOutOfRange])
        XCTAssertEqual(AgentModelLimits(contextWindow: 20000, maxOutputTokens: 20000).problems(), [.outputNotBelowWindow])
        XCTAssertEqual(AgentModelLimits(maxOutputTokens: 140_000).problems(automaticWindow: 131_072), [.outputNotBelowWindow])

        XCTAssertEqual(AgentModelLimits(contextWindow: 20000).warnings(), [.smallContextWindow])
        XCTAssertEqual(AgentModelLimits(contextWindow: 64000, maxOutputTokens: 40000).warnings(), [.outputTakesMostOfWindow])
        XCTAssertEqual(AgentModelLimits(maxOutputTokens: 100_000).warnings(automaticWindow: 131_072), [.outputTakesMostOfWindow])
        XCTAssertEqual(AgentModelLimits(maxOutputTokens: 512).warnings(), [.smallMaxOutput])
        XCTAssertEqual(AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000).warnings(), [])
        XCTAssertEqual(AgentModelLimits(contextWindow: 64000, maxOutputTokens: 64000).warnings(), [])

        XCTAssertEqual(AgentModelLimits(contextWindow: 20000, maxOutputTokens: 4096).sanitized, AgentModelLimits(contextWindow: 20000, maxOutputTokens: 4096))
        XCTAssertEqual(AgentModelLimits(contextWindow: 12, maxOutputTokens: 4096).sanitized, AgentModelLimits(maxOutputTokens: 4096))
        XCTAssertEqual(AgentModelLimits(contextWindow: 20000, maxOutputTokens: 20000).sanitized, AgentModelLimits(contextWindow: 20000))
        XCTAssertNil(AgentModelLimits(maxOutputTokens: -5).sanitized); XCTAssertNil(AgentModelLimits().sanitized)

        XCTAssertNil(try JSONDecoder().decode(AgentOpenRequest.self, from: Data(#"{"approvalMode":"relaxed"}"#.utf8)).modelLimits)
        XCTAssertNil(try JSONDecoder().decode(AgentPromptRequest.self, from: Data(#"{"sessionID":"s","text":"hi"}"#.utf8)).modelLimits)
        let encoded = try JSONEncoder().encode(AgentPromptRequest(sessionID: "s", text: "hi", modelLimits: AgentModelLimits(contextWindow: 20000)))
        XCTAssertEqual(try JSONDecoder().decode(AgentPromptRequest.self, from: encoded).modelLimits, AgentModelLimits(contextWindow: 20000))
        XCTAssertNil(try JSONDecoder().decode(AgentModelListResponse.self, from: Data(#"{"models":["a"]}"#.utf8)).limits)

        XCTAssertEqual(AgentModelLimits.automaticOutput(64000, window: 65000), 16250)
        XCTAssertEqual(AgentModelLimits.automaticOutput(32000, window: 1_000_000), 32000)
        XCTAssertEqual(AgentModelLimits.automaticOutput(32000, window: nil), 32000)
        XCTAssertNil(AgentModelLimits.automaticOutput(nil, window: 65000))
        XCTAssertEqual(AgentModelLimits.automaticOutput(64000, window: 1024), 256)
        XCTAssertEqual(AgentContextBudget.automaticCompaction, 0.75)
        XCTAssertEqual(AgentContextBudget.suggestions, [50, 60, 70])
        XCTAssertLessThan(AgentContextBudget.compactionFloor, AgentContextBudget.suggestions[0])
    }

    func testAgentModelLimitsReasoning() throws {
        let on = AgentModelLimits(reasoning: true)
        let off = AgentModelLimits(reasoning: false)
        XCTAssertFalse(on.isAutomatic)
        XCTAssertFalse(off.isAutomatic)
        XCTAssertEqual(on.problems(), [])
        XCTAssertEqual(off.problems(), [])
        XCTAssertEqual(on.warnings(), [])
        XCTAssertEqual(off.warnings(), [])
        XCTAssertEqual(on.sanitized, on)
        XCTAssertEqual(off.sanitized, off)
        XCTAssertEqual(AgentModelLimits(contextWindow: 10, reasoning: true).sanitized, on)
        XCTAssertEqual(AgentModelLimits(maxOutputTokens: 0, reasoning: false).sanitized, off)

        let decodedLegacy = try JSONDecoder().decode(AgentModelLimits.self, from: Data(#"{"contextWindow":20000,"maxOutputTokens":4096}"#.utf8))
        XCTAssertEqual(decodedLegacy, AgentModelLimits(contextWindow: 20000, maxOutputTokens: 4096))
        XCTAssertNil(decodedLegacy.reasoning)
        let decodedEmpty = try JSONDecoder().decode(AgentModelLimits.self, from: Data("{}".utf8))
        XCTAssertTrue(decodedEmpty.isAutomatic)

        let automaticEncoded = try String(decoding: JSONEncoder().encode(AgentModelLimits(contextWindow: 20000)), as: UTF8.self)
        XCTAssertFalse(automaticEncoded.contains("reasoning"))
        for limits in [on, off, AgentModelLimits(contextWindow: 64000, maxOutputTokens: 8192, reasoning: true)] {
            let data = try JSONEncoder().encode(limits)
            XCTAssertEqual(try JSONDecoder().decode(AgentModelLimits.self, from: data), limits)
            let open = try JSONEncoder().encode(AgentOpenRequest(provider: .openAICompatible, model: "m", modelLimits: limits))
            XCTAssertEqual(try JSONDecoder().decode(AgentOpenRequest.self, from: open).modelLimits, limits)
            let prompt = try JSONEncoder().encode(AgentPromptRequest(sessionID: "s", text: "hi", modelLimits: limits))
            XCTAssertEqual(try JSONDecoder().decode(AgentPromptRequest.self, from: prompt).modelLimits, limits)
        }
    }

    func testAgentModelLimitsImages() throws {
        for limits in [AgentModelLimits(images: true), AgentModelLimits(images: false)] {
            XCTAssertFalse(limits.isAutomatic)
            XCTAssertEqual(limits.problems(), [])
            XCTAssertEqual(limits.warnings(), [])
            XCTAssertEqual(limits.sanitized, limits)
            var broken = limits
            broken.contextWindow = 10
            XCTAssertEqual(broken.sanitized, limits)
            XCTAssertEqual(try JSONDecoder().decode(AgentModelLimits.self, from: JSONEncoder().encode(limits)), limits)
            let prompt = try JSONEncoder().encode(AgentPromptRequest(sessionID: "s", text: "hi", modelLimits: limits))
            XCTAssertEqual(try JSONDecoder().decode(AgentPromptRequest.self, from: prompt).modelLimits, limits)
        }
        XCTAssertNil(try JSONDecoder().decode(AgentModelLimits.self, from: Data(#"{"contextWindow":20000,"reasoning":true}"#.utf8)).images)
        XCTAssertFalse(try String(decoding: JSONEncoder().encode(AgentModelLimits(reasoning: true)), as: UTF8.self).contains("images"))
        XCTAssertNil(try JSONDecoder().decode(AgentModelListResponse.self, from: Data(#"{"models":["a"]}"#.utf8)).reasoningEfforts)
    }

    func testAgentToolNames() throws {
        let rule = try NSRegularExpression(pattern: "^[a-z][a-z0-9]*(_[a-z0-9]+)*$")
        for tool in AgentToolName.allCases {
            let name = tool.rawValue
            XCTAssertLessThanOrEqual(name.count, 64, name)
            XCTAssertNotNil(rule.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)), name)
            XCTAssertFalse(name.hasPrefix("mcp"), name)
            XCTAssertEqual(AgentToolName.canonical(name), tool)
        }
        XCTAssertEqual(Set(AgentToolName.allCases.map(\.rawValue)).count, AgentToolName.allCases.count)
        for (legacy, tool) in AgentToolName.legacyNames {
            XCTAssertNil(AgentToolName(rawValue: legacy), legacy)
            XCTAssertEqual(AgentToolName.canonical(legacy), tool)
        }
        XCTAssertNil(AgentToolName.canonical("mcp__server__tool"))
        XCTAssertEqual(AgentToolName(rawValue: "apelin_conversation_compact"), .conversationCompact)
        XCTAssertNil(AgentToolName.legacyNames.first { $0.value == .conversationCompact })
        XCTAssertEqual(AgentToolName(rawValue: "apelin_model_list"), .modelList)
        XCTAssertNil(AgentToolName.legacyNames.first { $0.value == .modelList })
    }

    func testModelCatalogPreferencesAndSessionSummaryModelFields() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-prefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertNil(try ModelCatalogPreferences.loadState(in: root))

        let limits = AgentModelLimits(contextWindow: 128_000, maxOutputTokens: 16384, reasoning: true, images: true)
        let state = ModelCatalogPreferences.State(providers: [
            AgentProvider.anthropic.rawValue: .init(
                enabledModels: [" claude-opus-4-6 ", "claude-sonnet-4-6", "claude-opus-4-6", ""],
                limits: ["claude-opus-4-6": limits, "automatic": AgentModelLimits()],
                reasoningEfforts: ["claude-opus-4-6": [.low, .high]],
            ),
            "retiredProvider": .init(enabledModels: ["ignored"]),
        ])
        try ModelCatalogPreferences.save(state, in: root)
        let loaded = try XCTUnwrap(try ModelCatalogPreferences.loadState(in: root))
        XCTAssertNil(loaded.providers["retiredProvider"])
        let entry = try XCTUnwrap(loaded.entry(for: .anthropic))
        XCTAssertEqual(entry.enabledModels, ["claude-opus-4-6", "claude-sonnet-4-6"])
        XCTAssertEqual(entry.limits, ["claude-opus-4-6": limits])
        XCTAssertEqual(entry.reasoningEfforts, ["claude-opus-4-6": [.low, .high]])

        let summary = AgentSessionSummary(
            sessionID: "s1", task: TaskHandle(taskID: TaskID("t1"), kind: .agent),
            projectID: "p1", projectName: "Clock", title: "Review", state: .running,
            updatedAt: Date(timeIntervalSince1970: 10), parentSessionID: "parent",
            provider: .openAICodex, model: "gpt-5.4", reasoningEffort: .high, serviceTier: .priority,
        )
        let roundTrip = try JSONDecoder().decode(AgentSessionSummary.self, from: JSONEncoder().encode(summary))
        XCTAssertEqual(roundTrip, summary)
    }

    func testErrorDescriptionExtraction() {
        let underlying = NSError(domain: "kCFErrorDomainCFNetwork", code: -1009, userInfo: ["_kCFStreamErrorCodeKey": 50, "_kCFStreamErrorDomainKey": 1])
        let wrapped = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [
            NSLocalizedDescriptionKey: "The Internet connection appears to be offline.",
            NSUnderlyingErrorKey: underlying,
            NSURLErrorFailingURLStringErrorKey: "https://example.com/v1/messages",
        ])
        XCTAssertEqual(ErrorDescription.localized(String(describing: wrapped)), "The Internet connection appears to be offline.")
        XCTAssertEqual(ErrorDescription.localized(#"Error Domain=NSURLErrorDomain Code=-1001 "The request timed out.""#), "The request timed out.")
        let plain = NSError(domain: "kCFErrorDomainCFNetwork", code: -1009)
        XCTAssertEqual(ErrorDescription.localized(String(describing: plain)), plain.localizedDescription)
        for text in ["The model provider returned an error. Try again.", "Error Domain=", #"Error Domain=X Code=one "Words""#, #"Error Domain=X Code=1 "Unclosed"#, ""] {
            XCTAssertEqual(ErrorDescription.localized(text), text)
        }
    }

    func testToolchainRecordSchemeAndSuperseding() throws {
        func rec(_ id: String, _ ver: String, _ kinds: [ToolchainComponentKind], scheme: Int?) -> ToolchainRecord {
            ToolchainRecord(id: id, version: ver, components: kinds.map { ToolchainComponent(kind: $0, selfCheckPassed: true) }, retargetScheme: scheme)
        }
        let earlier = try JSONCoding.decode(ToolchainRecord.self, from: Data(#"{"id":"a","version":"15.3","components":[{"kind":"c","selfCheckPassed":true}]}"#.utf8))
        XCTAssertNil(earlier.retargetScheme); XCTAssertTrue(earlier.predatesCurrentRetarget)
        XCTAssertFalse(rec("b", "15.3", [.c], scheme: ToolchainRecord.currentRetargetScheme).predatesCurrentRetarget)
        XCTAssertEqual(try JSONCoding.decode(ToolchainRecord.self, from: JSONCoding.encode(rec("b", "15.3", [.c], scheme: 3))).retargetScheme, 3)

        let base = rec("a", "15.3", [.c, .swift], scheme: nil)
        XCTAssertTrue(rec("b", "15.3", [.c, .swift], scheme: 3).supersedes(base))
        XCTAssertFalse(rec("b", "15.3", [.c], scheme: 3).supersedes(base))
        XCTAssertFalse(rec("b", "27.2", [.c, .swift], scheme: 3).supersedes(base))
        XCTAssertFalse(rec("b", "15.3", [.c, .swift], scheme: 2).supersedes(base))
        XCTAssertFalse(rec("a", "15.3", [.c, .swift], scheme: 3).supersedes(base))
        XCTAssertFalse(base.supersedes(rec("b", "15.3", [.c, .swift], scheme: 3)))
    }
}
