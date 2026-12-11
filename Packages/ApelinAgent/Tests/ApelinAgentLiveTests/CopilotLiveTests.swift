@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// Talks to GitHub Copilot for real. Skipped unless APELIN_LIVE_OAUTH_PATH
/// names a kwwk-format credential file with a `github-copilot` entry.
@Suite("Live: Copilot", .enabled(if: ProcessInfo.processInfo.environment["APELIN_LIVE_OAUTH_PATH"] != nil))
struct CopilotLiveTests {
    static let model = "claude-sonnet-5.5"

    @Test(.timeLimit(.minutes(3)))
    func `one tool-call round trip with Claude Sonnet 5.5 through Copilot`() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["APELIN_LIVE_OAUTH_PATH"])
        let store = try OAuthStore(url: URL(fileURLWithPath: path))
        let entry = try #require(await store.credentials(for: CredentialProviderID.githubCopilot), "no github-copilot entry")
        let credentials = DeliveredCredentialSource([CredentialProviderID.githubCopilot: entry])

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let dataRoot = ApelinDataRoot(home: home)
        let project = try ProjectIdentity(id: "live", name: ProjectName("Live"))
        let projectURL = dataRoot.project(named: project.name)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        let word = "pelican-\(Int.random(in: 1000 ... 9999))"
        try "\(word)\n".write(to: projectURL.appendingPathComponent("secret-word.txt"), atomically: true, encoding: .utf8)

        let session = try await AgentSession(
            configuration: AgentSessionConfiguration(
                project: project,
                provider: .githubCopilot(model: Self.model),
                approval: ApprovalPolicy(mode: .confirm),
                dataRoot: dataRoot,
                maxTurns: 4,
            ),
            host: HostClient(service: ApelinService(transport: NoHostTransport()), sessionID: "live", project: project, projectURL: projectURL),
            credentials: credentials,
        )
        let stream = try await session.events(afterSeq: 0)
        try await session.prompt("Use the file_read tool to read secret-word.txt, then reply with only the word it contains.")

        var toolCalls: [String] = []
        var finalText = ""
        var errors: [String] = []
        var finish: FinishReason?
        for await record in stream {
            switch record.event {
            case let .toolCallStarted(call): toolCalls.append(call.name)
            case let .messageFinished(text) where !text.isEmpty: finalText = text
            case let .error(message, _): errors.append(message)
            case let .finished(reason): finish = reason
            default: break
            }
            if finish != nil {
                break
            }
        }
        await session.close()

        #expect(errors.isEmpty, "\(errors)")
        #expect(finish == .completed)
        #expect(toolCalls.contains("file_read"))
        #expect(finalText.contains(word))
    }
}

private struct NoHostTransport: ApelinTransport {
    struct Unexpected: Error {}
    func call(_: WireRequest, descriptors _: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        throw Unexpected()
    }
}
