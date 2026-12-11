@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// Behavioral coverage for Ask Before Using the Screen, device unlock, root commands,
/// and host preset-refusal fallback.
@Suite("Screen consent, root commands, and preset fallback")
struct ScreenAndRootConsentTests {
    @Test
    func `Ask Before Using the Screen gates UI tree, UI actions, unlock, and icli/uiopen/uishoot in every mode`() async throws {
        let root = try TemporaryHome()
        defer { root.remove() }
        let scoped = try ScopedRoot(root.projectURL)

        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let on = ApprovalPolicy(mode: mode, presets: ApprovalPresets(readTools: Set(AgentToolName.allCases.filter { $0.risk == .readOnly }), systemTools: [.deviceRespring, .screenInteract], commands: [CommandPreset(name: "icli", executable: "icli")]), asksBeforeScreen: true)
            let treeVerdict = on.evaluate(InvocationFacts(tool: .local(.screenReadTree), detail: .screenControl(.readTree(targetID: nil))), root: scoped)
            let actVerdict = on.evaluate(InvocationFacts(tool: .local(.screenInteract), detail: .screenControl(.interact(targetID: nil, action: .pressButton("unlock")))), root: scoped)
            let icliVerdict = on.evaluate(InvocationFacts(tool: .local(.shellRun), pathCheck: .inside, command: .argv(["icli", "app", "launch", "com.apple.Preferences"]), detail: .screenControl(.command(.argv(["icli", "app", "launch", "com.apple.Preferences"]), asRoot: false))), root: scoped)
            let lsVerdict = on.evaluate(InvocationFacts(tool: .local(.shellRun), pathCheck: .inside, command: .argv(["ls"])), root: scoped)
            guard case .ask(_, .screenControl(.readTree)) = treeVerdict,
                  case let .ask(unlockReason, .screenControl(.interact(_, .pressButton("unlock")))) = actVerdict,
                  case let .ask(icliReason, .screenControl(.command)) = icliVerdict
            else {
                Issue.record("expected screenControl ask in \(mode)")
                continue
            }
            #expect(unlockReason.contains("Unlocks the device"))
            #expect(icliReason.contains("com.apple.Preferences"))
            if mode != .confirm {
                #expect(lsVerdict == .allow(.relaxed))
            }
        }

        // Setting off lets Relaxed/Full run screen tools without asking; declined screen call reaches nothing
        let h = try ToolHarness(mode: .full, asksBeforeScreen: true, decision: .deny(reason: "no"))
        defer { h.remove() }
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.screenReadTree) }
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.screenInteract, ["action": "press_button", "button": "unlock"]) }
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.shellRun, ["argv": ["icli", "screen", "info"]]) }
        #expect(h.fake.requests(ReadUITreeRequest.self).isEmpty && h.fake.requests(ApelinProtocol.UIActionRequest.self).isEmpty && h.fake.requests(AgentRunCodeRequest.self).isEmpty)

        await h.runner.setAsksBeforeScreen(false)
        _ = try await h.run(.screenReadTree)
        _ = try await h.run(.screenInteract, ["action": "press_button", "button": "unlock"])
        #expect(h.fake.requests(ReadUITreeRequest.self).count == 1 && h.fake.requests(ApelinProtocol.UIActionRequest.self).count == 1)

        // SystemState reflects the setting while SystemPrompt omits it
        let stateOn = SystemState.make(SystemState.facts(.device, mode: .confirm, asksBeforeScreen: true))
        let stateOff = SystemState.make(SystemState.facts(.device, mode: .confirm, asksBeforeScreen: false))
        #expect(stateOn != stateOff && stateOn.contains("Ask Before Using the Screen: on") && stateOff.contains("Ask Before Using the Screen: off"))
    }

    @Test
    func `shell_run as root asks in Strict and Relaxed, runs free in Full, and asks again after leaving Full`() async throws {
        // Mobile call never sets asRoot
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let h = try ToolHarness(mode: mode, decision: .approve(.once))
            defer { h.remove() }
            _ = try await h.run(.shellRun, ["argv": ["ls"]])
            #expect(h.fake.requests(AgentRunCodeRequest.self).last?.asRoot == nil)
        }

        // Root asks in Confirm & Relaxed with .rootCommand, runs free in Full
        for mode in [ApprovalMode.confirm, .relaxed] {
            let h = try ToolHarness(mode: mode, decision: .approve(.once))
            defer { h.remove() }
            _ = try await h.run(.shellRun, ["argv": ["irisin-cli", "list"], "cwd": ".", "root": true])
            let card = try #require(h.asked.last)
            #expect(!card.allowsSessionScope)
            if case .rootCommand(.argv(["irisin-cli", "list"])) = card.detail {} else {
                Issue.record("expected rootCommand")
            }
            #expect(h.fake.requests(AgentRunCodeRequest.self).last?.asRoot == true)
        }

        let full = try ToolHarness(mode: .full, decision: .approve(.once))
        defer { full.remove() }
        _ = try await full.run(.shellRun, ["argv": ["irisin-cli", "list"], "root": true])
        #expect(full.asked.isEmpty && full.fake.requests(AgentRunCodeRequest.self).last?.asRoot == true)
        _ = await full.runner.setMode(.relaxed)
        _ = try await full.run(.shellRun, ["argv": ["irisin-cli", "list"], "root": true])
        #expect(full.asked.count == 1)
    }

    @Test
    func `host preset refusal asks the user, retries with approval, and never remembers refusal`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        let refusePresets = LockedBox(true)
        h.fake.on(.agentRunCode) { req in
            let r = try req.decode(AgentRunCodeRequest.self)
            if refusePresets.withValue({ $0 }), case .preset = r.approval {
                throw ApelinError(.denied, "host does not count this preset", reason: .notAPreset)
            }
            return (AgentRunCodeResponse(exitCode: 0, stdout: "ok", stderr: ""), [])
        }

        _ = try await h.run(.shellRun, ["argv": ["ls"]])
        #expect(h.asked.count == 1)
        let sent = h.fake.requests(AgentRunCodeRequest.self)
        #expect(sent.count == 2 && sent[0].approval == .preset("ls"))
        if case .user = sent[1].approval {} else {
            Issue.record("expected user approval retry")
        }

        // Once host accepts presets again, goes straight through as preset without asking
        refusePresets.withValue { $0 = false }
        _ = try await h.run(.shellRun, ["argv": ["ls"]])
        #expect(h.asked.count == 1 && h.fake.requests(AgentRunCodeRequest.self).last?.approval == .preset("ls"))

        // Declining fallback throws and does not retry
        refusePresets.withValue { $0 = true }
        h.fake.clearRequests()
        h.setDecision(.deny(reason: "no"))
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.shellRun, ["argv": ["ls"]]) }
        #expect(h.fake.requests(AgentRunCodeRequest.self).count == 1)
    }
}
