@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// Behavioral coverage for conversation tools (same project, cross-project approval,
/// General Chat) and environment tools (toolchain/SDK setup, import, and manifest rebinding).
@Suite("Conversation and environment tools")
struct ConversationAndEnvironmentToolsTests {
    @Test
    func `same-project conversations run free in Confirm; cross-project asks and refuses self-send`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        let other = try h.home.addProject(name: "Other", id: "p-other")

        let created = try await h.text(.conversationCreate, ["prompt": "Check headers", "title": "Headers"])
        #expect(created.contains("child-session") && created.contains("isThisProject") && h.asked.isEmpty)

        _ = try await h.run(.conversationSend, ["session_id": "child-session", "text": "Also check ARM64"])
        _ = try await h.run(.conversationList)
        _ = try await h.run(.conversationStop, ["session_id": "child-session", "close": true])
        #expect(h.asked.isEmpty)

        // Self-send & empty prompt/text refused
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.conversationSend, ["session_id": .string(h.runner.sessionID), "text": "hi"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.conversationCreate, ["prompt": "   "]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.conversationSend, ["session_id": "child-session", "text": "   "]) }

        // Cross-project asks every time, never session-scoped, naming target project and prompt
        _ = try await h.run(.conversationCreate, ["prompt": "Fix build", "project": "Other"])
        let card = try #require(h.asked.last)
        #expect(!card.allowsSessionScope && card.reason.contains("Other") && card.reason.contains("Fix build"))
        #expect(h.fake.requests(AgentOpenRequest.self).last?.projectID == other.id)

        // General Chat requires `project` for create/send/read, allows list without it
        let tempID = UUID().uuidString
        let general = try ProjectIdentity(id: "temporary:" + tempID, name: ProjectName(tempID))
        let gh = try ToolHarness(project: general, temporaryID: tempID, mode: .confirm)
        defer { gh.remove() }
        _ = try await gh.run(.conversationList)
        await #expect(throws: ToolArgumentError.self) { _ = try await gh.run(.conversationCreate, ["prompt": "hi"]) }
    }

    @Test
    func `toolchain setup, SDK import, self-test, and project_set_environment validation & rebinding`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        try h.home.write("apelin-project.json", """
        {
          "projectID": "\(h.home.project.id)",
          "displayName": "Hello",
          "environment": {
            "toolchain": { "id": "clt-16.4-c", "digest": "sha256:old-tc" },
            "sdk": { "id": "iPhoneOS18.2", "digest": "sha256:old-sdk" }
          }
        }
        """)

        let installedTC = ToolchainRecord(
            id: "clt-16.4-c", version: "16.4", components: [ToolchainComponent(kind: .c, selfCheckPassed: true)], path: "/tc",
            origin: "082-16", newestSDK: "18.5", retargetScheme: ToolchainRecord.currentRetargetScheme,
        )
        h.fake.on(.toolchainStatus, reply: ToolchainStatusResponse(toolchains: [installedTC], defaultID: "clt-16.4-c", activeTasks: []))
        h.fake.on(.toolchainCatalog, reply: ToolchainCatalogResponse(products: [
            ToolchainCatalogProduct(productID: "082-27", version: "27.0", size: 900_000_000, unsupportedReason: "Requires iOS 26.0."),
            ToolchainCatalogProduct(productID: "082-16", version: "16.4", size: 800_000_000, newestSDK: "18.5"),
            ToolchainCatalogProduct(productID: "082-15", version: "15.3", size: 700_000_000, newestSDK: "17.4", supportsSwift: true),
        ]))
        h.fake.on(.sdkList, reply: SDKListResponse(
            sdks: [SDKRecord(id: "iPhoneOS18.2", canonicalName: "iPhoneOS18.2", version: "18.2", path: "/sdk", digest: "sha256:old-sdk")],
            sources: [SDKSourceStatus(name: "OwnGoal", url: "https://github.com/owngoal-dev/iOS-SDKs.git", enabled: true, branchPrefix: "sdk/", branches: ["sdk/iPhoneOS17.5"])],
        ))

        // Already-installed toolchain, unsupported release, and already-registered SDK refused before asking
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.toolchainSetup, ["version": "16.4"]) }
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.toolchainSetup, ["version": "27.0"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.sdkImport, ["version": "18.2"]) }
        #expect(h.asked.isEmpty)

        // Valid toolchain setup & SDK import ask once with non-session scope
        h.fake.onTask(.toolchainSetup, taskID: "tc-1", events: [("stage", .object(["stage": .string("ready")])), stateEvent(.succeeded)])
        _ = try await h.run(.toolchainSetup, ["version": "15.3", "swift": true])
        #expect(h.asked.count == 1 && !h.asked[0].allowsSessionScope)
        #expect(h.fake.requests(ToolchainSetupRequest.self).last?.components == [.c, .swift])

        h.fake.onTask(.sdkImport, taskID: "sdk-1", events: [("stage", .object(["stage": .string("done")])), stateEvent(.succeeded)])
        _ = try await h.run(.sdkImport, ["version": "17.5"])
        #expect(h.asked.count == 2 && !h.asked[1].allowsSessionScope)
        #expect(h.fake.requests(SDKImportRequest.self).last?.source == .repository(url: "https://github.com/owngoal-dev/iOS-SDKs.git", branch: "sdk/iPhoneOS17.5"))

        // apelin_project_set_environment runs free in Confirm, refuses on environment.* error, rebinds manifest cleanly
        h.fake.on(.projectCheck, reply: ProjectCheckResponse(
            passed: false,
            diagnostics: [ProjectDiagnostic(code: "environment.incompatible", severity: .error, message: "SDK too new")],
            environment: ProjectEnvironmentBinding(
                toolchain: ProjectComponentBinding(id: "clt-16.4-c", digest: "sha256:new-tc"),
                sdk: ProjectComponentBinding(id: "iPhoneOS27.0", digest: "sha256:new-sdk"),
            ),
        ))
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.projectSetEnvironment, ["sdk_id": "iPhoneOS27.0"]) }

        h.fake.on(.projectCheck, reply: ProjectCheckResponse(
            passed: true,
            diagnostics: [],
            environment: ProjectEnvironmentBinding(
                toolchain: ProjectComponentBinding(id: "clt-16.4-c", digest: "sha256:new-tc"),
                sdk: ProjectComponentBinding(id: "iPhoneOS17.5", digest: "sha256:new-sdk"),
            ),
        ))
        let bound = try await h.text(.projectSetEnvironment, ["sdk_id": "iPhoneOS17.5"])
        #expect(bound.contains("iPhoneOS17.5") && h.asked.count == 2)
        let manifest = try h.home.read("apelin-project.json")
        #expect(manifest.contains("iPhoneOS17.5") && manifest.contains("sha256:new-sdk") && manifest.contains("\"Hello\""))
    }
}
