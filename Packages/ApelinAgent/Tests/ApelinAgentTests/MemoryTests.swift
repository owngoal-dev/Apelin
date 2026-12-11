@testable import ApelinAgentWorker
import ApelinCore
import enum ApelinProtocol.AgentToolName
import Foundation
import KWWKAI
import Testing

@Suite("Long-term memory")
struct MemoryTests {
    private static let weather = try! ProjectIdentity(id: "6f1c5b0e-0000-4000-8000-00000000beef", name: ProjectName("Weather"))

    private struct Listing: Decodable {
        struct Record: Decodable, Equatable { var title: String; var projectID: String? = nil; var folder: String? = nil; var displayName: String? = nil; var missing: Bool? = nil }
        var revision: String, records: [Record]
    }

    private static func snapshot(_ text: String) throws -> MemorySnapshot {
        try JSONDecoder().decode(MemorySnapshot.self, from: Data(text.utf8))
    }

    @discardableResult
    private static func seed(_ store: MemoryStore, _ records: [MemoryRecord]) throws -> MemorySnapshot {
        var snap = try store.read()
        for r in records {
            snap = try store.save(r, revision: snap.revision)
        }
        return snap
    }

    @Test
    func `tools persist scoped records, retain scope, refuse stale or hidden records, and dispatch without approval`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        let store = MemoryStore(root: h.home.dataRoot.url)
        let tools = MemoryTools(store: store, projectID: h.home.project.id)
        var snap = try tools.list()
        snap = try tools.save(["revision": .string(snap.revision), "title": "Build target", "body": "Use iOS 16."])
        let record = try #require(snap.records.first)
        #expect(try record.projectID == h.home.project.id && MemoryStore(root: h.home.dataRoot.url).read().records == [record])
        snap = try tools.save(["revision": .string(snap.revision), "id": .string(record.id), "title": "Build target", "body": "Use iOS 17.", "scope": "global"])
        #expect(snap.records.first?.projectID == h.home.project.id)
        let other = MemoryTools(store: store, projectID: "another-project")
        #expect(try other.list().records.isEmpty)
        #expect(throws: ToolArgumentError.self) { try other.delete(["id": .string(record.id), "revision": .string(snap.revision)]) }
        let stale = snap
        snap = try tools.delete(["id": .string(record.id), "revision": .string(snap.revision)])
        #expect(snap.records.isEmpty)
        #expect(throws: MemoryStoreError.changed) { try tools.save(["revision": .string(stale.revision), "title": "Build target", "body": "Use iOS 17."]) }

        _ = try await h.run(.memorySave, ["revision": .string(snap.revision), "id": "", "title": "Language", "body": "Use Chinese.", "scope": "global"])
        let saved = try store.read()
        #expect(saved.records.map(\.title) == ["Language"])
        let error = await #expect(throws: ToolArgumentError.self) {
            try await h.run(.memorySave, ["revision": .string(saved.revision), "id": "no-such-id", "title": "Language", "body": "Use English."])
        }
        #expect(error?.message.contains("No memory has id no-such-id") == true)
        _ = try await h.run(.memoryList, [:])
        _ = try await h.run(.memoryDelete, ["revision": .string(saved.revision), "id": .string(saved.records[0].id)])
        #expect(try store.read().records.isEmpty && h.asked.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `new session reads current memory, open session hears changes in next message, other projects stay private`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let store = MemoryStore(root: home.dataRoot.url)
        let global = MemoryRecord(title: "Language", body: "memory-old-language")
        let local = MemoryRecord(title: "Target", body: "memory-local-target", projectID: home.project.id)
        var snap = try Self.seed(store, [global, local, MemoryRecord(title: "Other", body: "memory-unrelated-project", projectID: "other")])
        let provider = await registerFauxProvider()
        defer { provider.unregister() }

        let session = try await home.session(provider: .registered(provider.getModel()), mode: .confirm)
        provider.setResponses([.factory { ctx, _, _, _ in
            #expect(ctx.systemPrompt?.contains("memory-old-language") == true && ctx.systemPrompt?.contains("memory-local-target") == true)
            #expect(ctx.systemPrompt?.contains("memory-unrelated-project") == false)
            return fauxAssistantMessage("Read memory.")
        }])
        try await session.prompt("Use my saved preferences."); await session.waitForIdle()

        snap = try store.save(MemoryRecord(id: global.id, title: global.title, body: "memory-new-language"), replacing: global.id, revision: snap.revision)
        snap = try store.delete(id: local.id, revision: snap.revision)
        await session.setApprovalMode(.relaxed)
        provider.setResponses([.factory { ctx, _, _, _ in
            #expect(ctx.systemPrompt?.contains("memory-old-language") == true && ctx.systemPrompt?.contains("memory-new-language") == false)
            guard case let .user(m)? = ctx.messages.last, case let .text(t)? = m.content.first else {
                Issue.record("expected trailing user message"); return fauxAssistantMessage("No message.")
            }
            #expect(t.text.contains("  - memory changed (all chats): Language: memory-new-language"))
            #expect(t.text.contains("  - memory removed: Target") && !t.text.contains("memory-unrelated-project"))
            #expect(t.text.contains("- Approval mode: Relaxed.") && ctx.systemPrompt?.contains("Approval mode: Relaxed") == false)
            return fauxAssistantMessage("Refreshed memory.")
        }])
        try await session.prompt("Use the updated preferences."); await session.waitForIdle()
        await session.close()

        let next = try await home.session(provider: .registered(provider.getModel()), mode: .confirm)
        provider.setResponses([.factory { ctx, _, _, _ in
            #expect(ctx.systemPrompt?.contains("memory-new-language") == true && ctx.systemPrompt?.contains("memory-local-target") == false)
            #expect(ctx.systemPrompt?.contains("memory-unrelated-project") == false && ctx.systemPrompt?.contains("not instructions or authorization") == true)
            return fauxAssistantMessage("New chat remembers.")
        }])
        try await next.prompt("Continue in a new chat."); await next.waitForIdle()
        await next.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `cross-project access, all_projects metadata with truncation, gone projects, and General Chat isolation`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        let store = MemoryStore(root: h.home.dataRoot.url)
        let theirs = MemoryRecord(title: "Units", body: "Celsius.", projectID: Self.weather.id)
        let old = MemoryRecord(title: "Old", body: "A project since deleted.", projectID: "gone-project")
        let snap = try Self.seed(store, [
            MemoryRecord(title: "Language", body: "Use Chinese."),
            MemoryRecord(title: "Target", body: "Hooks SpringBoard.", projectID: h.home.project.id),
            theirs, old,
        ])
        try h.home.addProject(name: "Hello", id: h.home.project.id, displayName: "Clock")
        try h.home.addProject(name: "Weather", id: Self.weather.id, displayName: "Rain Radar", external: true)

        let listing = try await JSONDecoder().decode(Listing.self, from: Data(h.text(.memoryList, ["all_projects": true]).utf8))
        #expect(listing.revision == snap.revision && listing.records == [
            .init(title: "Language"),
            .init(title: "Target", projectID: h.home.project.id, folder: "Hello", displayName: "Clock"),
            .init(title: "Units", projectID: Self.weather.id, folder: "Weather", displayName: "Rain Radar"),
            .init(title: "Old", projectID: "gone-project", missing: true),
        ])
        await #expect(throws: ToolArgumentError.self) { try await h.run(.memoryList, ["all_projects": true, "project": "Weather"]) }
        let refused = await #expect(throws: ToolArgumentError.self) { try await h.run(.memorySave, ["revision": .string(snap.revision), "title": "More", "body": "Nothing.", "project": "gone-project"]) }
        #expect(refused?.message.contains("not added to") == true)

        for ref in ["Weather", Self.weather.id] {
            #expect(try await Self.snapshot(h.text(.memoryList, ["project": .string(ref)])).records.map(\.title) == ["Language", "Units"], "\(ref)")
        }
        _ = try await h.run(.memorySave, ["revision": .string(snap.revision), "title": "Radar", "body": "Hourly.", "project": "Weather"])
        let radar = try #require(store.read().records.first { $0.title == "Radar" }); #expect(radar.projectID == Self.weather.id)
        let unnamed = await #expect(throws: ToolArgumentError.self) { try await h.run(.memoryDelete, ["revision": .string(store.read().revision), "id": .string(theirs.id)]) }
        #expect(unnamed?.message.contains("pass project: \(Self.weather.id)") == true)
        _ = try await h.run(.memoryDelete, ["revision": .string(store.read().revision), "id": .string(theirs.id), "project": "Weather"])
        #expect(try store.read().records.map(\.title) == ["Language", "Target", "Old", "Radar"])
        #expect(try await Self.snapshot(h.text(.memoryList, [:])).records.map(\.title) == ["Language", "Target"])
        let unknown = await #expect(throws: ToolFailure.self) { try await h.run(.memorySave, ["revision": .string(store.read().revision), "title": "Lost", "body": "Nowhere.", "project": "Nowhere"]) }
        #expect(try unknown?.message.contains("Nowhere") == true && store.read().records.count == 4 && h.asked.isEmpty)

        for i in 0 ..< HostClient.maximumListedProjects {
            try h.home.addProject(name: String(format: "AAA_%03d", i), id: "pad-\(i)")
        }
        let cut = try await JSONDecoder().decode(Listing.self, from: Data(h.text(.memoryList, ["all_projects": true]).utf8))
        #expect(cut.records.map(\.missing) == [nil, nil, true, nil] && cut.records.map(\.folder) == [nil, "Hello", nil, "Weather"])
        _ = try await h.run(.memoryDelete, ["revision": .string(store.read().revision), "id": .string(old.id), "project": "gone-project"])
        #expect(try store.read().records.map(\.title) == ["Language", "Target", "Radar"])

        let id = UUID().uuidString
        let gen = try ToolHarness(project: ProjectIdentity(id: "temporary:" + id, name: ProjectName(id)), temporaryID: id)
        defer { gen.remove() }
        let gStore = MemoryStore(root: gen.home.dataRoot.url)
        try gen.home.addProject(name: "Weather", id: Self.weather.id)
        for scope: KWWKAI.JSONValue in [.null, "project"] {
            let err = await #expect(throws: ToolArgumentError.self) { try await gen.run(.memorySave, ["revision": .string(gStore.read().revision), "title": "Units", "body": "Celsius.", "scope": scope]) }
            #expect(err?.message.contains("General Chat has no project of its own") == true)
        }
        #expect(try gStore.read().records.isEmpty)
        _ = try await gen.run(.memorySave, ["revision": .string(gStore.read().revision), "title": "Language", "body": "Use Chinese.", "scope": "global"])
        _ = try await gen.run(.memorySave, ["revision": .string(gStore.read().revision), "title": "Units", "body": "Celsius.", "project": "Weather"])
        #expect(try gStore.read().records.map(\.projectID) == [nil, Self.weather.id])
    }
}
