@testable import ApelinAgentWorker
import ApelinCore
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("Prompt caching")
struct PromptCacheTests {
    private struct Request: Sendable {
        var systemPrompt: String?; var tools: [Tool]?; var messages: [Message]; var sessionID: String?
    }

    private static let zone = TimeZone(identifier: "Asia/Shanghai")!
    private static let beforeMidnight = Date(timeIntervalSince1970: 1_792_857_480)

    private static func capture(_ requests: LockedBox<[Request]>, _ message: AssistantMessage) -> FauxResponseStep {
        .factory { context, options, _, _ in
            requests.withValue { $0.append(Request(systemPrompt: context.systemPrompt, tools: context.tools, messages: context.messages, sessionID: options?.sessionId)) }
            return message
        }
    }

    private static func withRecorder(furnished: Bool = false, _ body: (TemporaryHome, FauxProviderRegistration, LockedBox<[Request]>) async throws -> Void) async throws {
        let home = try furnished ? furnishedHome() : TemporaryHome()
        defer { home.remove() }
        let provider = await registerFauxProvider()
        defer { provider.unregister() }
        try await body(home, provider, LockedBox<[Request]>([]))
    }

    private static func furnishedHome() throws -> TemporaryHome {
        let home = try TemporaryHome()
        _ = try EnvironmentContextTests.register(in: home)
        try home.write("AGENTS.md", "Build with apelin_project_build.")
        try saveSkill(home, "theme-colours", "Use for theme work.", folder: "theme", body: "Use the palette.")
        let store = MemoryStore(root: home.dataRoot.url)
        let snap = try store.save(MemoryRecord(title: "Language", body: "Reply in Chinese."), revision: store.read().revision)
        try store.save(MemoryRecord(title: "Target", body: "Hooks SpringBoard only.", projectID: home.project.id), revision: snap.revision)
        return home
    }

    private static func saveSkill(_ home: TemporaryHome, _ name: String, _ description: String, folder: String? = nil, body: String = "Body.") throws {
        let dir = home.dataRoot.skills.appendingPathComponent(folder ?? name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: \(name)\ndescription: \(description)\n---\n\(body)\n".write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    private static func isPrefix(_ prefix: [Message], of messages: [Message]) -> Bool {
        prefix.count <= messages.count && Array(messages.prefix(prefix.count)) == prefix
    }

    private static func source(_ clock: LockedBox<Date>) -> SystemStateSource {
        SystemStateSource(languages: { ["zh-Hans-CN", "en-US"] }, region: { "CN" }, now: { clock.withValue { $0 } }, timeZone: { zone })
    }

    private static func text(_ message: Message) -> String? {
        guard case let .user(user) = message else { return nil }
        return user.content.compactMap {
            if case let .text(c) = $0 {
                c.text
            } else {
                nil
            }
        }.joined()
    }

    private static func block(_ text: String) -> String? {
        guard let s = text.range(of: SystemState.openingTag), let e = text.range(of: SystemState.closingTag, range: s.upperBound ..< text.endIndex) else { return nil }
        return String(text[s.lowerBound ..< e.upperBound])
    }

    private static func changes(_ block: String) -> [String] {
        block.components(separatedBy: "\n").filter { $0.hasPrefix("  - ") }
    }

    private static func send(_ session: AgentSession, _ text: String) async throws {
        try await session.prompt(text, messageID: UUID()); await session.waitForIdle()
    }

    private static func runRemoval(_ session: AgentSession, onApproval: (ApprovalRequest) async throws -> Void) async throws {
        let stream = try await session.events(afterSeq: 0)
        try await session.prompt("remove it")
        for await record in stream {
            if case let .approvalRequested(request) = record.event {
                try await onApproval(request)
            }
            if case .finished = record.event {
                break
            }
        }
        await session.waitForIdle()
    }

    @Test(.timeLimit(.minutes(1)))
    func `the system prompt and tools stay the same while memory, skills, instructions, environment, date and mode change, each said once`() async throws {
        try await Self.withRecorder(furnished: true) { home, provider, requests in
            let clock = LockedBox(Self.beforeMidnight)
            provider.setResponses([
                Self.capture(requests, fauxAssistantMessage(blocks: [
                    fauxToolCall(name: "file_list", arguments: ["reason": "Look at the project", "path": "."], id: "call-1"),
                    fauxToolCall(name: "apelin_notification_send", arguments: ["reason": "Say it is done", "body": "The list is ready."], id: "call-2"),
                ], stopReason: .toolUse)),
                Self.capture(requests, fauxAssistantMessage("Listed.")), Self.capture(requests, fauxAssistantMessage("Again.")),
                Self.capture(requests, fauxAssistantMessage("Still.")), Self.capture(requests, fauxAssistantMessage("Reopened.")),
            ])
            let id = UUID().uuidString
            var session = try await home.session(id: id, provider: .registered(provider.getModel()), mode: .confirm, systemState: Self.source(clock))
            try await Self.send(session, "List the project.")
            clock.withValue { $0 = Self.beforeMidnight.addingTimeInterval(5 * 60) }
            let store = MemoryStore(root: home.dataRoot.url)
            var rev = try store.save(MemoryRecord(title: "Editor", body: "Prefers tabs."), revision: store.read().revision).revision
            rev = try store.save(MemoryRecord(title: "Other", body: "Not this project's.", projectID: "another-project"), revision: rev).revision
            try Self.saveSkill(home, "release-notes", "Use for writing release notes.")
            try home.write("AGENTS.md", "Build with apelin_project_build, then confirm it loaded.")
            try FileManager.default.removeItem(at: home.dataRoot.url.appendingPathComponent("SDKs/.registry/\(EnvironmentContextTests.olderSDKID).json"))
            await session.setApprovalMode(.relaxed)
            try await Self.send(session, "And again.")
            clock.withValue { $0 = Self.beforeMidnight.addingTimeInterval(6 * 60) }
            try await Self.send(session, "Third.")
            var log = try await session.log.records(afterSeq: 0)
            await session.close()
            clock.withValue { $0 = Self.beforeMidnight.addingTimeInterval(7 * 60) }
            session = try await home.session(id: id, provider: .registered(provider.getModel()), mode: .confirm, systemState: Self.source(clock))
            await session.setApprovalMode(.relaxed)
            try await Self.send(session, "Once more.")
            log += try await session.log.records(afterSeq: log.last?.seq ?? 0)
            await session.close()

            let sent = requests.withValue { $0 }
            try #require(sent.count == 5)
            for (index, req) in sent.prefix(4).enumerated() {
                #expect(req.systemPrompt == sent[0].systemPrompt && req.tools == sent[0].tools, "request \(index)")
            }
            for (index, req) in sent.enumerated() {
                #expect(req.sessionID == id && (index == 0 || Self.isPrefix(sent[index - 1].messages, of: req.messages)), "request \(index)")
            }
            let prompt = try #require(sent[0].systemPrompt)
            for s in ["Reply in Chinese.", "Hooks SpringBoard only.", "theme-colours", "Build with apelin_project_build.", "# Environment", "# Approval modes"] {
                #expect(prompt.contains(s), "\(s)")
            }
            for c in ["2026-10-2", "Approval mode:", SystemState.closingTag, "Prefers tabs.", "release-notes"] {
                #expect(!prompt.contains(c), "\(c)")
            }
            let reopened = try #require(sent[4].systemPrompt)
            #expect(reopened != prompt && sent[4].tools == sent[0].tools && !reopened.contains("Not this project's.") && !reopened.contains(EnvironmentContextTests.olderSDKID))
            for change in ["Prefers tabs.", "release-notes", "then confirm it loaded.", "# Approval modes"] {
                #expect(reopened.contains(change), "\(change)")
            }
            let lastMessages = try #require(sent.last).messages
            let users = lastMessages.compactMap(Self.text)
            let blocks = users.compactMap(Self.block)
            try #require(users.count == 4 && blocks.count == 4)
            #expect(blocks[0].contains("- Local time: Saturday 2026-10-24 23:58, Asia/Shanghai (UTC+08:00).") && blocks[0].contains("- Approval mode: Strict."))
            #expect(blocks[1].contains("- Local time: Sunday 2026-10-25 00:03, Asia/Shanghai (UTC+08:00).") && blocks[1].contains("- Approval mode: Relaxed."))
            #expect(blocks[2].contains("- Local time: Sunday 2026-10-25 00:04, Asia/Shanghai (UTC+08:00).") && blocks[3].contains("- Local time: Sunday 2026-10-25 00:05, Asia/Shanghai (UTC+08:00)."))
            for b in blocks {
                #expect(b.contains("; preferred: zh-Hans-CN, en-US; region CN.") && b.contains("- Write to the user in the language they write in, progress notes included; when that is unclear, in Chinese"))
            }
            let told = Self.changes(blocks[1])
            for e in ["  - memory added (all chats): Editor: Prefers tabs.", "  - skill added: release-notes (user): Use for writing release notes.", "  - project instructions: AGENTS.md is now:", "  - environment:"] {
                #expect(told.contains(e), "\(told)")
            }
            #expect(blocks[1].contains("Build with apelin_project_build, then confirm it loaded.") && blocks[1].contains("    - no longer: \(EnvironmentContextTests.olderSDKID): iOS 17.0") && !blocks[1].contains("Not this project's."))
            #expect(Self.changes(blocks[0]).isEmpty && Self.changes(blocks[2]).isEmpty && Self.changes(blocks[3]).isEmpty && users[0].hasPrefix(ProjectContext.openingTag))
            for (user, typed) in zip(users, ["List the project.", "And again.", "Third.", "Once more."]) {
                #expect(user.hasSuffix(SystemState.closingTag + "\n\n" + typed))
            }
            #expect(log.compactMap {
                if case let .userMessage(_, text, _) = $0.event {
                    text
                } else {
                    nil
                }
            } == ["List the project.", "And again.", "Third.", "Once more."])
            #expect(log.contains {
                if case .notice = $0.event {
                    true
                } else {
                    false
                }
            } && lastMessages.count(where: {
                if case .system = $0 {
                    true
                } else {
                    false
                }
            }) == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `agent's own memory and skill saves are skipped in deltas while external and same-title local saves are reported`() async throws {
        try await Self.withRecorder { home, provider, requests in
            let store = MemoryStore(root: home.dataRoot.url)
            provider.setResponses([
                .factory { _, _, _, _ in
                    try fauxAssistantMessage(blocks: [
                        fauxToolCall(name: "apelin_memory_save", arguments: ["reason": "Remember it", "revision": .string(store.read().revision), "title": "Editor", "body": "Prefers tabs.", "scope": "global"], id: "save"),
                        fauxToolCall(name: "apelin_skill_save", arguments: ["reason": "Keep it", "name": "release-notes", "description": "Use for release notes.", "instructions": "Write them."], id: "skill"),
                    ], stopReason: .toolUse)
                },
                .factory { _, _, _, _ in
                    try store.save(MemoryRecord(title: "Language", body: "Reply in Chinese."), revision: store.read().revision)
                    return fauxAssistantMessage("Saved.")
                },
                Self.capture(requests, fauxAssistantMessage("Next.")),
            ])
            let session = try await home.session(provider: .registered(provider.getModel()), mode: .relaxed)
            try await Self.send(session, "Remember that I prefer tabs.")
            try await Self.send(session, "Go on.")
            await session.close()
            let last = try #require(requests.withValue { $0 }.last?.messages.compactMap(Self.text).last.flatMap(Self.block))
            #expect(Self.changes(last) == ["  - memory added (all chats): Language: Reply in Chinese."])
            #expect(try store.read().records.map(\.title).sorted() == ["Editor", "Language"])
        }
        try await Self.withRecorder { home, provider, requests in
            let store = MemoryStore(root: home.dataRoot.url)
            let weather = try home.addProject(name: "Weather", id: "6f1c5b0e-0000-4000-8000-00000000beef")
            provider.setResponses([
                .factory { _, _, _, _ in
                    try store.save(MemoryRecord(title: "Build", body: "Runs make.", projectID: home.project.id), revision: store.read().revision)
                    return try fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_memory_save", arguments: ["reason": "Note it there", "revision": .string(store.read().revision), "title": "Build", "body": "Runs cmake.", "project": "Weather"], id: "save")], stopReason: .toolUse)
                },
                .message(fauxAssistantMessage("Saved.")),
                Self.capture(requests, fauxAssistantMessage("Next.")),
            ])
            let session = try await home.session(provider: .registered(provider.getModel()), mode: .confirm)
            try await Self.send(session, "Note Weather's build.")
            try await Self.send(session, "Go on.")
            await session.close()
            let last = try #require(requests.withValue { $0 }.last?.messages.compactMap(Self.text).last.flatMap(Self.block))
            #expect(Self.changes(last) == ["  - memory added (this project): Build: Runs make."])
            #expect(try store.read().records.map(\.projectID) == [home.project.id, weather.id])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a change a dropped message carried is told again, and a compaction takes the prompt afresh`() async throws {
        try await Self.withRecorder { home, provider, requests in
            let store = MemoryStore(root: home.dataRoot.url)
            let long = String(repeating: "The build log says the hook loaded. ", count: 1200)
            provider.setResponses([
                .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_package_remove", arguments: ["reason": "Remove it", "installation_id": "inst-1"])], stopReason: .toolUse)),
                Self.capture(requests, fauxAssistantMessage("First: " + long)),
                .message(fauxAssistantMessage("Second: " + long)), .message(fauxAssistantMessage("Third: " + long)),
                .message(fauxAssistantMessage("The user removed a package and keeps its logs.")),
                Self.capture(requests, fauxAssistantMessage("Carrying on from the summary.")),
            ])
            let session = try await home.session(provider: .registered(provider.getModel()), mode: .confirm)
            try await Self.runRemoval(session) { _ in
                try store.save(MemoryRecord(title: "Logs", body: "Keep the logs."), revision: store.read().revision)
                try await session.prompt("and keep the logs", messageID: UUID())
                await session.abort()
            }
            for text in ["one", "two", "three"] {
                try await Self.send(session, text)
            }
            try store.save(MemoryRecord(title: "Editor", body: "Prefers tabs."), revision: store.read().revision)
            try await session.compact()
            await session.waitForIdle()
            try await Self.send(session, "four")
            await session.close()

            let sent = requests.withValue { $0 }
            try #require(sent.count == 2)
            let one = try #require(sent[0].messages.compactMap(Self.text).last.flatMap(Self.block))
            let four = try #require(sent[1].messages.compactMap(Self.text).last.flatMap(Self.block))
            #expect(Self.changes(one) == ["  - memory added (all chats): Logs: Keep the logs."] && Self.changes(four).isEmpty)
            #expect(sent[1].systemPrompt?.contains("Prefers tabs.") == true && sent[1].systemPrompt?.contains("Keep the logs.") == true && sent[0].systemPrompt?.contains("Keep the logs.") == false)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a queued message, a steer and another conversation's message each carry their block, and the app sees only the text`() async throws {
        try await Self.withRecorder { home, provider, requests in
            let clock = LockedBox(Self.beforeMidnight)
            provider.setResponses([
                Self.capture(requests, fauxAssistantMessage(blocks: [fauxToolCall(name: "apelin_package_remove", arguments: ["reason": "Remove it", "installation_id": "inst-1"])], stopReason: .toolUse)),
                Self.capture(requests, fauxAssistantMessage("Removed, and the logs kept.")), Self.capture(requests, fauxAssistantMessage("It was inst-1.")), Self.capture(requests, fauxAssistantMessage("Reviewed.")),
            ])
            let session = try await home.session(provider: .registered(provider.getModel()), mode: .confirm, systemState: Self.source(clock))
            try await Self.runRemoval(session) { request in
                clock.withValue { $0 = Self.beforeMidnight.addingTimeInterval(60) }
                try await session.prompt("and keep the logs", messageID: UUID())
                try await session.steer("and say which")
                try await session.approve(requestID: request.id, decision: .approve(.once))
            }
            let sender = ConversationSender(sessionID: "opener-session", title: "Plan the tweak")
            try await session.prompt("Review it", from: sender); await session.waitForIdle()
            let events = try await session.log.records(afterSeq: 0).map(\.event)
            await session.close()
            let sent = requests.withValue { $0 }
            try #require(sent.count == 4)
            let lastMessages = try #require(sent.last).messages
            let users = lastMessages.compactMap(Self.text)
            for typed in ["remove it", "and keep the logs", "and say which", sender.prefix + "\nReview it"] {
                #expect(users.first { $0.hasSuffix(SystemState.closingTag + "\n\n" + typed) }.flatMap(Self.block) != nil, "\(typed)")
            }
            #expect(users.first { $0.hasSuffix("and keep the logs") }.map { $0.contains("Saturday 2026-10-24 23:59") } == true)
            for index in 1 ..< sent.count {
                #expect(Self.isPrefix(sent[index - 1].messages, of: sent[index].messages))
            }
            for event in events {
                switch event {
                case let .promptSubmitted(t, _), let .userMessage(_, t, _), let .userMessageQueued(_, t, _), let .steered(t): #expect(!t.contains(SystemState.openingTag))
                default: break
                }
            }
            #expect(events.contains(.steered(text: "and say which")) && events.contains(.promptSubmitted(text: "Review it", from: "opener-session")))
        }
    }

    @Test
    func `system state preferences, block size, memory isolation and cache wait bound hold`() throws {
        let source = SystemStateSource.preferences { key -> Any? in
            switch key { case "AppleLanguages": ["zh-Hans-CN", "en-US"]; case "AppleLocale": "zh_CN"; default: nil }
        }
        #expect(source.languages() == ["zh-Hans-CN", "en-US"] && source.region() == "CN")
        #expect(SystemStateSource.preferences { $0 == "AppleLanguages" ? ["pt-BR"] : nil }.region() == "BR" && SystemStateSource.preferences { _ in nil }.region() == nil)
        #expect(SystemState.region(locale: "en_GB@calendar=gregorian") == "GB" && SystemState.region(language: "es-419") == "419" && HostClient.maximumConversationWaitSeconds <= 180)
        let block = try SystemState.make(SystemState.Facts(languages: ["<script>", "en_US", "fr-FR"], region: "us", date: Self.beforeMidnight, timeZone: #require(TimeZone(identifier: "UTC")), mode: .full))
        #expect(!block.contains("<script>") && block.contains("; preferred: en-US, fr-FR; region US.") && block.contains("- Local time: Saturday 2026-10-24 15:58, GMT (UTC+00:00).") && block.contains("- Approval mode: Full.") && block.hasSuffix(SystemState.closingTag + "\n\n") && block.utf8.count < 440)
        let none = SystemState.make(SystemState.Facts(languages: [], region: nil, date: Self.beforeMidnight, timeZone: Self.zone, mode: .confirm))
        #expect(none.contains("- System language: not known.") && none.contains("- Write to the user in the language they write in, progress notes included.\n"))

        let home = try Self.furnishedHome()
        defer { home.remove() }
        let config = AgentSessionConfiguration(project: home.project, provider: .githubCopilot(model: "m"), approval: ApprovalPolicy(mode: .confirm), dataRoot: home.dataRoot)
        let root = try ScopedRoot(home.projectURL)
        let skills = SkillCatalog.load(userDirectory: home.dataRoot.skills).skills
        let prompt = { AgentSession.systemPrompt(config, root: root, skills: skills, device: .current) }
        let before = prompt()
        let store = MemoryStore(root: home.dataRoot.url)
        var snap = try store.save(MemoryRecord(title: "Other", body: "Another project's fact.", projectID: "another-project"), revision: store.read().revision)
        #expect(prompt() == before && !before.contains(snap.revision))
        snap = try store.save(MemoryRecord(title: "Editor", body: "Prefers tabs."), revision: snap.revision)
        let after = prompt()
        let memory = try #require(before.range(of: "# Long-term memory"))
        #expect(after != before && after.contains("Prefers tabs.") && after.hasPrefix(before[..<memory.lowerBound]))
    }

    @Test(.timeLimit(.minutes(1)))
    func `the user's instructions changed in Settings reach an open session once, as a delta, and the prompt stays the same`() async throws {
        try await Self.withRecorder { home, provider, requests in
            provider.setResponses((0 ..< 4).map { Self.capture(requests, fauxAssistantMessage("Reply \($0).")) })
            let store = CustomInstructionsStore(root: home.dataRoot.url)
            try store.save("Check my premises first.", for: .allChats, replacing: "")
            let id = UUID().uuidString
            var session = try await home.session(id: id, provider: .registered(provider.getModel()), mode: .confirm)
            try await Self.send(session, "One.")
            try store.save("Say when the evidence is thin.", for: .allChats, replacing: "Check my premises first.")
            try store.save("Package each patch on its own.", for: .project(home.project.id), replacing: "")
            try await Self.send(session, "Two.")
            try await Self.send(session, "Three.")
            await session.close()
            session = try await home.session(id: id, provider: .registered(provider.getModel()), mode: .confirm)
            try await Self.send(session, "Four.")
            await session.close()

            let sent = requests.withValue { $0 }
            try #require(sent.count == 4)
            let prompt = try #require(sent[0].systemPrompt)
            #expect(prompt.contains("## For all conversations\nCheck my premises first."))
            for index in 1 ..< 3 {
                #expect(sent[index].systemPrompt == prompt && sent[index].tools == sent[0].tools && Self.isPrefix(sent[index - 1].messages, of: sent[index].messages))
            }
            let blocks = sent[2].messages.compactMap(Self.text).compactMap(Self.block)
            try #require(blocks.count == 3)
            #expect(Self.changes(blocks[0]).isEmpty && Self.changes(blocks[2]).isEmpty)
            #expect(Self.changes(blocks[1]) == ["  - the user's instructions for all conversations are now:", "  - the user's instructions for this project are now:"])
            #expect(blocks[1].contains("are now:\n    Say when the evidence is thin.") && blocks[1].contains("are now:\n    Package each patch on its own."))
            let reopened = try #require(sent[3].systemPrompt)
            #expect(reopened.contains("## For all conversations\nSay when the evidence is thin.") && reopened.contains("## For this project\nPackage each patch on its own.") && !reopened.contains("Check my premises first."))
        }
    }
}
