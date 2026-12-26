import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

// Agent session suites: AgentConversationRules, AgentConversationList, AgentSessionLineage,
// AgentNotices/AgentNoticeText/AgentNoticeTrack, AgentOpenTurns, and AgentHostRun.

func agentConversationChecks() async throws {
    // MARK: AgentConversationRules & AgentSessionTable

    do {
        let project = ResolvedProject(id: "p-conversations", name: "Conversations", path: scratchPath + "/Conversations")
        let other = ResolvedProject(id: "p-other", name: "Other", path: scratchPath + "/Other")
        let third = ResolvedProject(id: "p-third", name: "Third", path: scratchPath + "/Third")
        let tempProj = ResolvedProject(id: "temporary:\(UUID().uuidString)", name: "t", path: scratchPath)
        let table = AgentSessionTable()
        let env = await SessionHostTestEnv.make("conv", projectID: project.id, projectName: project.name, projectPath: project.path, table: table)

        let opener = await env.session("c-opener", mode: .confirm)
        let asked = AgentOpenRequest(
            projectID: "p-other", projectName: "Other", temporaryID: UUID().uuidString, sessionID: UUID().uuidString,
            provider: .anthropic, model: "claude-sonnet-5-5", approvalMode: .relaxed, reasoningEffort: .high,
            serviceTier: .priority, modelLimits: AgentModelLimits(contextWindow: 64000, maxOutputTokens: 8192),
            prompt: "Write the README", closeWhenFinished: true, title: "  Docs\nsecond line",
        )
        let child = try AgentConversationRules.childOpen(asked, opener: opener, target: project)
        check(child.projectID == project.id && child.projectName == project.name && child.temporaryID == nil && child.sessionID == nil && child.closeWhenFinished == nil && child.approvalMode == .confirm, "childOpen binds host project, strips temp/session/headless and inherits opener mode")
        check(child.provider == .anthropic && child.model == "claude-sonnet-5-5" && child.reasoningEffort == .high && child.serviceTier == .priority && child.modelLimits == AgentModelLimits(contextWindow: 64000, maxOutputTokens: 8192) && child.prompt == "Write the README" && child.title == "Docs", "childOpen forwards model settings, prompt and single-line title")

        let relaxed = await env.session("c-relaxed", mode: .relaxed)
        let full = await env.session("c-full", mode: .full)
        try check(AgentConversationRules.childOpen(AgentOpenRequest(approvalMode: .full, prompt: "go"), opener: opener, target: other).approvalMode == .confirm, "Strict opener never yields Full child")
        try check(AgentConversationRules.childOpen(AgentOpenRequest(approvalMode: .confirm, prompt: "go"), opener: relaxed, target: project).approvalMode == .relaxed, "Relaxed opener yields Relaxed child")
        try check(AgentConversationRules.childOpen(AgentOpenRequest(approvalMode: .confirm, prompt: "go"), opener: full, target: other).approvalMode == .full, "Full opener yields Full child")

        let crossChild = try AgentConversationRules.childOpen(AgentOpenRequest(prompt: "Import the repository"), opener: opener, target: other)
        let general = await env.session("c-general", project: tempProj)
        let fromGeneral = try AgentConversationRules.childOpen(AgentOpenRequest(prompt: "Import the repository"), opener: general, target: project)
        check(crossChild.projectID == other.id && crossChild.approvalMode == .confirm && fromGeneral.projectID == project.id, "cross-project and General Chat opens succeed")

        let deep = await env.session("c-deep", parent: "c-opener", depth: AgentConversations.maximumDepth)
        let middle = await env.session("c-middle", parent: "c-opener", depth: AgentConversations.maximumDepth - 1)
        check((try? AgentConversationRules.childOpen(AgentOpenRequest(prompt: "go"), opener: middle, target: project)) != nil, "depth below cap opens")
        for (label, req, op, tgt, code) in [
            ("empty prompt", AgentOpenRequest(prompt: " \n "), opener, project, ApelinError.Code.badRequest),
            ("general to temp", AgentOpenRequest(prompt: "go"), general, tempProj, .denied),
            ("project to temp", AgentOpenRequest(prompt: "go"), opener, tempProj, .denied),
            ("depth cap same", AgentOpenRequest(prompt: "go"), deep, project, .denied),
            ("depth cap other", AgentOpenRequest(prompt: "go"), deep, other, .denied),
        ] {
            expectError(label, code: code) { _ = try AgentConversationRules.childOpen(req, opener: op, target: tgt) }
        }

        func otherAsk(_ tool: String, action: String, projectID: String, sessionID: String? = nil, text: String) -> JSONValue {
            var d: [String: JSONValue] = ["action": .string(action), "projectID": .string(projectID), "projectName": .string("Other"), "text": .string(text)]
            if let sessionID {
                d["sessionID"] = .string(sessionID)
            }
            return .object(["tool": .string(tool), "detail": .object([AgentConversationRules.otherProjectDetail: .object(d)])])
        }
        let openAsk = otherAsk("apelin_conversation_create", action: "create", projectID: other.id, text: "Import the repository")
        check(AgentConversationRules.coversOpen(crossChild, target: other, asked: openAsk)
            && !AgentConversationRules.coversOpen(crossChild, target: third, asked: openAsk)
            && !AgentConversationRules.coversOpen(AgentOpenRequest(prompt: "Delete everything"), target: other, asked: openAsk)
            && !AgentConversationRules.coversOpen(crossChild, target: other, asked: otherAsk("apelin_conversation_send", action: "send", projectID: other.id, text: "Import the repository")), "coversOpen matches exact project, prompt and tool")

        let capped = ResolvedProject(id: "p-capped", name: "Capped", path: scratchPath + "/Capped")
        var kids: [AgentSessionTable.Entry] = []
        for i in 0 ..< AgentConversations.maximumOpenChildren - 1 {
            await kids.append(env.session("c-kid-\(i)", project: capped, parent: "c-opener", depth: 1))
        }
        _ = await env.session("c-app-session", project: capped)
        let (r1, r2, rOther) = await (table.reserveChild(project: capped.id, registry: env.registry), table.reserveChild(project: capped.id, registry: env.registry), table.reserveChild(project: project.id, registry: env.registry))
        await table.releaseChild(project: project.id)
        await table.add(AgentSessionTable.Entry(sessionID: "c-kid-last", task: env.registry.create(kind: .agent, owner: .agent, ownerKey: "c-kid-last"), project: capped, mode: .confirm, createdAt: Date(), parentSessionID: "c-opener", depth: 1), releasingReservation: true)
        let rFull = await table.reserveChild(project: capped.id, registry: env.registry)
        await env.registry.finish(kids[0].task.taskID, .succeeded)
        let rFreed = await table.reserveChild(project: capped.id, registry: env.registry)
        await table.releaseChild(project: capped.id)
        check(r1 && !r2 && rOther && !rFull && rFreed, "child reservation cap tracks held slots, running children and ended releases")

        let target = await env.session("c-target")
        let elsewhere = await env.session("c-elsewhere", project: other)
        let elsewhere2 = await env.session("c-elsewhere-2", project: other)
        let tempTarget = await env.session("c-temp-target", project: tempProj)
        let sent = AgentPromptRequest(sessionID: "c-target", text: "Review Tweak.x", messageID: UUID(), provider: .openAI, model: "gpt", reasoningEffort: .max, serviceTier: .ultrafast, modelLimits: AgentModelLimits(contextWindow: 20000), approvalMode: .full, fromSessionID: "c-forged")
        let rewritten = try AgentConversationRules.childPrompt(sent, sender: opener, target: target, descriptorCount: 0)
        check(rewritten.sessionID == "c-target" && rewritten.text == "Review Tweak.x" && rewritten.fromSessionID == "c-opener" && rewritten.approvalMode == nil && rewritten.asksBeforeScreen == nil && rewritten.attachments == nil && rewritten.messageID == nil && rewritten.provider == .openAI && rewritten.model == "gpt" && rewritten.reasoningEffort == .max && rewritten.serviceTier == .ultrafast && rewritten.modelLimits == AgentModelLimits(contextWindow: 20000), "childPrompt rewrites sender, strips privileged fields, and preserves explicit model switch")
        let plainSend = try AgentConversationRules.childPrompt(AgentPromptRequest(sessionID: "c-target", text: "Continue"), sender: opener, target: target, descriptorCount: 0)
        check(plainSend.provider == nil && plainSend.model == nil && plainSend.reasoningEffort == nil && plainSend.serviceTier == nil && plainSend.modelLimits == nil, "childPrompt leaves model fields nil when not switching")
        expectError("partial model switch without provider", code: .badRequest) { _ = try AgentConversationRules.childPrompt(AgentPromptRequest(sessionID: "c-target", text: "Switch", model: "gpt"), sender: opener, target: target, descriptorCount: 0) }
        expectError("partial model switch without model", code: .badRequest) { _ = try AgentConversationRules.childPrompt(AgentPromptRequest(sessionID: "c-target", text: "Switch", provider: .openAI), sender: opener, target: target, descriptorCount: 0) }
        check(CallerPolicy.allows(.worker(.agent, instance: "c-opener"), .agentAccountList), "agent worker can list signed-in accounts/models")

        let toElsewhere = try AgentConversationRules.childPrompt(AgentPromptRequest(sessionID: "c-elsewhere", text: "Build it"), sender: opener, target: elsewhere, descriptorCount: 0)
        let sendAsk = otherAsk("apelin_conversation_send", action: "send", projectID: other.id, sessionID: "c-elsewhere", text: "Build it")
        check(toElsewhere.fromSessionID == "c-opener" && AgentConversationRules.coversSend(toElsewhere, target: elsewhere, asked: sendAsk) && !AgentConversationRules.coversSend(AgentPromptRequest(sessionID: "c-elsewhere", text: "Push it"), target: elsewhere, asked: sendAsk) && !AgentConversationRules.coversSend(toElsewhere, target: elsewhere2, asked: sendAsk), "coversSend matches exact target and text")

        let attached = AgentPromptRequest(sessionID: "c-target", text: "x", attachments: [AgentInputAttachment(descriptor: DescriptorSlot(index: 0), name: "a", mimeType: "text/plain")])
        for (label, req, tgt, desc, code) in [
            ("descriptors", sent, target as AgentSessionTable.Entry?, 1, ApelinError.Code.badRequest),
            ("attachments", attached, target, 0, .badRequest),
            ("self message", AgentPromptRequest(sessionID: "c-opener", text: "x"), opener, 0, .badRequest),
            ("temp target", AgentPromptRequest(sessionID: "c-temp-target", text: "x"), tempTarget, 0, .denied),
            ("unknown target", AgentPromptRequest(sessionID: "c-gone", text: "x"), nil, 0, .notFound),
            ("empty text", AgentPromptRequest(sessionID: "c-target", text: " "), target, 0, .badRequest),
        ] {
            expectError(label, code: code) { _ = try AgentConversationRules.childPrompt(req, sender: opener, target: tgt, descriptorCount: desc) }
        }
        let fromApp = AgentConversationRules.appPrompt(sent)
        check(fromApp.fromSessionID == nil && fromApp.approvalMode == .full && fromApp.model == "gpt", "appPrompt strips only forged sender")

        let mine = await env.session("c-mine", parent: "c-opener", depth: 1)
        check((try? AgentConversationRules.mayStop(mine, caller: opener, sessionID: "c-mine")) != nil, "opener stops child")
        for (label, tgt, caller, id) in [("app session", target, opener, "c-target"), ("sibling child", mine, target, "c-mine"), ("opener", opener, mine, "c-opener")] {
            expectError("stop \(label)", code: .denied) { try AgentConversationRules.mayStop(tgt, caller: caller, sessionID: id) }
        }

        let named = await table.entry(task: target.task.taskID)
        let build = await env.registry.create(kind: .build, owner: .build)
        let nonConv = await table.entry(task: build.taskID)
        check(named?.sessionID == "c-target" && (try? AgentConversationRules.mayRead(target.task.taskID, target: target, caller: opener)) != nil && (try? AgentConversationRules.mayRead(elsewhere.task.taskID, target: elsewhere, caller: opener, reachable: true)) != nil && (try? AgentConversationRules.mayRead(elsewhere.task.taskID, target: elsewhere, caller: relaxed)) != nil, "mayRead allows own, reachable and relaxed")
        expectError("read unreached", code: .denied) { try AgentConversationRules.mayRead(elsewhere.task.taskID, target: elsewhere, caller: opener) }
        expectError("read temp", code: .denied) { try AgentConversationRules.mayRead(tempTarget.task.taskID, target: tempTarget, caller: relaxed, reachable: true) }
        expectError("read non-conversation", code: .denied) { try AgentConversationRules.mayRead(build.taskID, target: nonConv, caller: opener) }

        await table.setTitle("Docs pass", session: "c-mine")
        await table.setModel(provider: .anthropic, model: "claude-opus-4-6", reasoningEffort: .high, serviceTier: .priority, session: "c-mine")
        let (listed, genListed, allListed) = await (table.summaries(registry: env.registry, projectID: project.id), table.summaries(registry: env.registry, projectID: tempProj.id), table.summaries(registry: env.registry))
        let mineSummary = listed.first { $0.sessionID == "c-mine" }
        check(!listed.isEmpty && listed.allSatisfy { $0.projectID == project.id && $0.projectName == project.name } && mineSummary?.parentSessionID == "c-opener" && mineSummary?.title == "Docs pass" && mineSummary?.provider == .anthropic && mineSummary?.model == "claude-opus-4-6" && mineSummary?.reasoningEffort == .high && mineSummary?.serviceTier == .priority && listed.first { $0.sessionID == "c-target" }?.parentSessionID == nil && genListed.allSatisfy { $0.projectName == nil } && allListed.contains { $0.projectID == other.id }, "summaries filter by project and include title/parent/projectName/model")

        let evt = AgentConversationRules.openedEvent(sessionID: "c-mine", task: mine.task, title: "Docs", prompt: "Write", provider: .anthropic, model: "claude-opus-4-6", reasoningEffort: .high, serviceTier: .priority)
        let evtOther = AgentConversationRules.openedEvent(sessionID: "s", task: mine.task, title: nil, prompt: "p", project: other)
        check(evt["sessionID"]?.stringValue == "c-mine" && evt["task"]?["taskID"]?.stringValue == mine.task.taskID.rawValue && evt["title"]?.stringValue == "Docs" && evt["prompt"]?.stringValue == "Write" && evt["provider"]?.stringValue == "anthropic" && evt["model"]?.stringValue == "claude-opus-4-6" && evt["reasoningEffort"]?.stringValue == "high" && evt["serviceTier"]?.stringValue == "priority" && evtOther["title"] == nil && evtOther["projectID"]?.stringValue == other.id && evtOther["projectName"]?.stringValue == other.name, "openedEvent carries expected fields")
        check(AgentConversationRules.title(String(repeating: "x", count: 200))?.count == AgentConversationRules.maximumTitleLength && AgentConversationRules.title(" \n ") == nil, "title bounded and trimmed")
    }

    // MARK: AgentConversationList (stored sessions across restart) & AgentSessionLineage

    do {
        let home = scratchPath + "/stored-home"
        let data = DataFolder(home: home)
        for (name, id) in [("Docs", "p-docs"), ("Far", "p-far"), ("Many", "p-many")] {
            write(data.projects.path + "/\(name)/apelin-project.json", #"{"projectID":"\#(id)"}"#)
        }
        let docs = try AgentProjects.resolve(home: home, projectID: "p-docs", projectName: nil)
        func stored(_ projectID: String) -> String {
            let s = UUID().uuidString.lowercased()
            write(data.sessions.path + "/\(s)/session.json", #"{"id":"\#(s)","project":{"id":"\#(projectID)","name":"x"}}"#)
            return s
        }
        let state = scratch.appendingPathComponent("stored-state")
        let tasksDir = state.appendingPathComponent("tasks")

        let earlier = TaskRegistry(directory: tasksDir); await earlier.load()
        let titled = stored("p-docs"); let titledTask = await earlier.create(kind: .agent, owner: .agent, ownerKey: titled)
        await earlier.append(titledTask.taskID, kind: "title", payload: .object(["text": .string("Docs pass")]))

        let child = stored("p-docs"); let childFirst = await earlier.create(kind: .agent, owner: .agent, ownerKey: child)
        await earlier.finish(childFirst.taskID, .succeeded); usleep(2000)
        let childTask = await earlier.create(kind: .agent, owner: .agent, ownerKey: child)
        await earlier.append(childTask.taskID, kind: "prompt", payload: .object(["text": .string("Write")]))
        AgentSessionLineage.save(.init(parentSessionID: titled, depth: 1), session: child, state: state)

        let distant = stored("p-far"); let distantTask = await earlier.create(kind: .agent, owner: .agent, ownerKey: distant)
        let temp = stored("temporary:" + UUID().uuidString); let tempTask = await earlier.create(kind: .agent, owner: .agent, ownerKey: temp)
        let linked = UUID().uuidString.lowercased()
        write(scratchPath + "/stored-elsewhere/session.json", #"{"project":{"id":"p-docs"}}"#)
        symlink(scratchPath + "/stored-elsewhere", data.sessions.path + "/" + linked)
        let linkedTask = await earlier.create(kind: .agent, owner: .agent, ownerKey: linked)
        _ = await earlier.create(kind: .agent, owner: .agent, ownerKey: UUID().uuidString.lowercased())
        let caller = stored("p-docs"); let callerEarlier = await earlier.create(kind: .agent, owner: .agent, ownerKey: caller)

        let registry = TaskRegistry(directory: tasksDir)
        for rec in await registry.load() {
            await registry.interrupt(rec.id)
        }
        let table = AgentSessionTable()
        func addSession(_ id: String, in proj: ResolvedProject, mode: ApprovalMode) async -> AgentSessionTable.Entry {
            let e = await AgentSessionTable.Entry(sessionID: id, task: registry.create(kind: .agent, owner: .agent, ownerKey: id), project: proj, mode: mode, createdAt: Date())
            await table.add(e); return e
        }
        func list(_ e: AgentSessionTable.Entry, project: String? = nil, reg: TaskRegistry = registry) async throws -> AgentListResponse {
            try await AgentConversationList.list(AgentListRequest(projectName: project), caller: e, table: table, registry: reg, home: home, state: state)
        }

        let own = await addSession(caller, in: docs, mode: .confirm)
        let listed = try await list(own)
        let titledRow = listed.sessions.first { $0.sessionID == titled }
        let childRow = listed.sessions.first { $0.sessionID == child }
        check(Set(listed.sessions.dropLast().map(\.sessionID)) == [titled, child] && listed.sessions.last?.sessionID == caller && listed.unreachedProjects == nil && titledRow?.task == titledTask && titledRow?.state == .interrupted && titledRow?.title == "Docs pass" && titledRow?.projectID == "p-docs" && titledRow?.projectName == "Docs" && childRow?.task == childTask && childRow?.parentSessionID == titled && listed.sessions.first { $0.sessionID == caller }?.task == own.task, "project list shows stored metadata, lineage and running task precedence")

        let buildTask = await registry.create(kind: .build, owner: .build, ownerKey: titled)
        let readsStored = await (try? AgentConversationList.mayAttach(titledTask.taskID, caller: own, table: table, registry: registry, home: home)) != nil
        check(readsStored, "stored session task is attachable")
        for (label, id) in [("earlier reopened", childFirst.taskID), ("running earlier", callerEarlier.taskID), ("temporary", tempTask.taskID), ("symlinked", linkedTask.taskID), ("unreached project", distantTask.taskID), ("non-conversation", buildTask.taskID)] {
            await expectErrorAsync("mayAttach denies \(label)", code: .denied) { try await AgentConversationList.mayAttach(id, caller: own, table: table, registry: registry, home: home) }
        }

        await expectErrorAsync("unreached project list denied", code: .denied) { _ = try await list(own, project: "Far") }
        _ = await table.allowProject("p-far", session: caller)
        let farListed = try await list(own, project: "Far")
        let readsFar = await (try? AgentConversationList.mayAttach(distantTask.taskID, caller: own, table: table, registry: registry, home: home)) != nil
        check(farListed.sessions.map(\.sessionID) == [distant] && readsFar, "allowProject unlocks listing and reading other project")

        let genID = UUID().uuidString.lowercased()
        let general = await addSession(genID, in: ResolvedProject(id: "temporary:" + genID, name: genID, path: data.root.path + "/Temporary/" + genID), mode: .confirm)
        let gStrict = try await list(general)
        _ = await table.allowProject("p-docs", session: genID)
        let gReached = try await list(general)
        let relID = UUID().uuidString.lowercased()
        let relGen = await addSession(relID, in: ResolvedProject(id: "temporary:" + relID, name: relID, path: data.root.path + "/Temporary/" + relID), mode: .relaxed)
        let gAll = try await list(relGen)
        check(gStrict.sessions.isEmpty && gStrict.unreachedProjects == 3 && Set(gReached.sessions.map(\.sessionID)) == [titled, child, caller] && gReached.unreachedProjects == 2 && Set(gAll.sessions.map(\.sessionID)) == [titled, child, distant, caller] && gAll.unreachedProjects == nil && gAll.sessions.allSatisfy { $0.projectName != nil }, "General Chat respects reachability and counts unreached projects")

        var many: [String] = []
        let later = TaskRegistry(directory: tasksDir); await later.load()
        for _ in 0 ... AgentConversationList.maximumStoredSessions {
            let s = stored("p-many")
            await later.finish(later.create(kind: .agent, owner: .agent, ownerKey: s).taskID, .succeeded)
            many.append(s)
            if many.count == 1 {
                usleep(2000)
            }
        }
        let manyListed = try await list(relGen, project: "Many", reg: later)
        check(manyListed.sessions.count == AgentConversationList.maximumStoredSessions && !manyListed.sessions.contains { $0.sessionID == many[0] } && zip(manyListed.sessions, manyListed.sessions.dropFirst()).allSatisfy { $0.updatedAt <= $1.updatedAt }, "stored sessions capped at \(AgentConversationList.maximumStoredSessions), oldest first")

        let linState = scratch.appendingPathComponent("lineage-state")
        let sID = UUID().uuidString; let linRec = AgentSessionLineage.Record(parentSessionID: UUID().uuidString, depth: 2)
        AgentSessionLineage.save(linRec, session: sID, state: linState)
        var st = stat(); let folder = linState.appendingPathComponent("agent-sessions")
        check(AgentSessionLineage.load(session: sID, state: linState) == linRec && FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(sID).json").path) && stat(folder.path, &st) == 0 && st.st_mode & 0o777 == 0o700 && AgentSessionLineage.load(session: UUID().uuidString, state: linState) == nil, "lineage persists in 0700 folder")
        let escaped = linState.appendingPathComponent("x.json")
        AgentSessionLineage.save(linRec, session: "../x", state: linState)
        check(!FileManager.default.fileExists(atPath: escaped.path), "non-UUID lineage writes nothing")
        try JSONCoding.encode(linRec).write(to: escaped)
        check(AgentSessionLineage.load(session: "../x", state: linState) == nil, "non-UUID lineage reads nothing")
    }
}

func agentNoticeChecks() async {
    let session = "0b9d3c1e-6a64-4c2f-9d3e-2f1a7c5b8e10"

    for (input, expected): (String, String?) in [
        ("Done. The tweak builds.\n\nMore below.", "Done. The tweak builds."),
        ("## Summary\n\nThe **tweak** hides the `dock`, see [the log](https://example.com/log).", "The tweak hides the dock, see the log."),
        ("```swift\nlet x = 1\n```\nIt compiles.", "It compiles."), ("It compiles:\n```\nok\n```\nand runs.", "It compiles:"),
        ("- Built it\n- [x] Installed *it*", "Built it Installed it"), ("> Quoted\nline", "Quoted line"),
        ("snake_case_name stays", "snake_case_name stays"), ("```\nonly code\n```", nil), ("  \n\n---\n| a | b |\n", nil),
    ] {
        check(AgentNoticeText.excerpt(input) == expected, "excerpt(\(input.prefix(20)))")
    }
    let cut = AgentNoticeText.excerpt(String(repeating: "word ", count: 60)) ?? ""
    check(cut.count <= AgentNoticeText.excerptLength && cut.hasSuffix("word…") && AgentNoticeText.excerpt(String(repeating: "x", count: 400))?.count == AgentNoticeText.excerptLength, "excerpt truncation boundaries")
    check(AgentNoticeText.reason(arguments: #"{"path":"a","reason":" Check the hook "}"#) == "Check the hook" && AgentNoticeText.reason(arguments: #"{"path":"a"}"#) == nil && AgentNoticeText.reason(arguments: "not json") == nil, "reason extraction")

    let none = AgentNoticeMarks()
    var track = AgentNoticeTrack(sessionID: session)
    _ = track.take("prompt", payload: .object(["id": .string("m"), "text": .string("Hide the dock\nplease")]), title: nil, posted: none)
    _ = track.take("toolCall", payload: .object(["id": .string("c1"), "tool": .string("apelin_project_build"), "arguments": .string(#"{"reason":"Build to check"}"#)]), title: nil, posted: none)
    let appr = track.take("approvalRequested", payload: .object(["approvalID": .string("a1"), "toolCallID": .string("c1"), "reason": .string("Gate reason")]), title: nil, posted: none)
    check(appr == AgentNotice(identifier: "\(session).approval.1", sessionID: session, title: .verbatim("Hide the dock"), subtitle: .key("Approval Required"), body: .verbatim("Build to check")) && appr?.link == "apelin://conversation/\(session)", "approval notice uses first prompt and call reason")

    _ = track.take("message", payload: .object(["text": .string("I will build it.")]), title: nil, posted: none)
    _ = track.take("message", payload: .object(["text": .string("```\nlog\n```")]), title: nil, posted: none)
    let fin = track.take("finished", payload: .object(["reason": .string("completed")]), title: "Dock Hider", posted: none)
    let quiet = track.take("finished", payload: .object(["reason": .string("completed")]), title: "Dock Hider", posted: none)
    let stopped = track.take("finished", payload: .object(["reason": .string("aborted")]), title: "Dock Hider", posted: none)
    _ = track.take("error", payload: .object(["message": .string("Provider error.")]), title: nil, posted: none)
    let failed = track.take("finished", payload: .object(["reason": .string("failed")]), title: nil, posted: none)
    let gate = track.take("approvalRequested", payload: .object(["approvalID": .string("a2"), "toolCallID": .string("c1"), "reason": .string("Not a preset.")]), title: nil, posted: none)
    check(fin == AgentNotice(identifier: "\(session).turn.1", sessionID: session, title: .verbatim("Dock Hider"), body: .verbatim("I will build it.")) && quiet?.body == .key("Done") && quiet?.identifier == "\(session).turn.2" && stopped == nil && track.marks.turns == 4 && failed?.subtitle == .key("Failed") && failed?.body == .verbatim("Provider error.") && gate?.body == .verbatim("Not a preset.") && gate?.identifier == "\(session).approval.2", "turn lifecycle notices and fallback gate reason")

    var untitled = AgentNoticeTrack(sessionID: session); var headless = AgentNoticeTrack(sessionID: session, headless: true)
    let bare = untitled.take("approvalRequested", payload: .object(["approvalID": .string("a")]), title: nil, posted: none)
    let h1 = headless.take("finished", payload: .object(["reason": .string("completed")]), title: nil, posted: none)
    let h2 = headless.take("approvalRequested", payload: .object(["approvalID": .string("a")]), title: nil, posted: none)
    let h3 = headless.take("notice", payload: .object(["body": .string("Done.")]), title: nil, posted: none)
    check(bare?.title == .key("New Chat") && bare?.body == nil && h1 == nil && h2 == nil && h3 == nil && headless.marks == AgentNoticeMarks(turns: 1, approvals: 1, notices: 1), "untitled defaults to New Chat; headless counts without posting")

    let wordy = AgentNoticeRules.bounded(String(repeating: "word ", count: 60), limit: AgentNoticeRules.maximumBodyLength) ?? ""
    check(AgentNoticeRules.plain("  Build\n\tfailed:\u{202E}  see\u{0007} log ") == "Build failed: see log" && AgentNoticeRules.plain(" \n\u{200F} ") == nil && AgentNoticeRules.plain(nil) == nil && wordy.count <= AgentNoticeRules.maximumBodyLength && wordy.hasSuffix("word…") && AgentNoticeRules.bounded("Short.", limit: 40) == "Short.", "AgentNoticeRules sanitizes and bounds text")

    var notifying = AgentNoticeTrack(sessionID: session)
    _ = notifying.take("prompt", payload: .object(["text": .string("Set up")]), title: nil, posted: none)
    let n1 = notifying.take("notice", payload: .object(["title": .string("Ready"), "body": .string("CLT ready.\nUnlock.")]), title: "Toolchain", posted: none)
    let n2 = notifying.take("notice", payload: .object(["body": .string(String(repeating: "x", count: 400))]), title: nil, posted: none)
    let nBlank = notifying.take("notice", payload: .object(["body": .string(" \n ")]), title: nil, posted: none)
    let nCap = notifying.take("notice", payload: .object(["body": .string("Too many")]), title: nil, posted: none)
    _ = notifying.take("prompt", payload: .object(["text": .string("Go")]), title: nil, posted: none)
    let nAfterPrompt = notifying.take("notice", payload: .object(["body": .string("Built.")]), title: nil, posted: none)
    for _ in 1 ..< AgentNoticeRules.maximumPerTurn {
        _ = notifying.take("notice", payload: .object(["body": .string("More.")]), title: nil, posted: none)
    }
    _ = notifying.take("finished", payload: .object(["reason": .string("completed")]), title: nil, posted: none)
    let nAfterTurn = notifying.take("notice", payload: .object(["body": .string("Installed.")]), title: nil, posted: none)
    let nSeen = notifying.take("notice", payload: .object(["body": .string("Seen.")]), title: nil, posted: AgentNoticeMarks(notices: 100))
    let legacyMarks = try? JSONDecoder().decode(AgentNoticeMarks.self, from: Data(#"{"turns":2,"approvals":1}"#.utf8))
    check(n1 == AgentNotice(identifier: "\(session).notice.1", sessionID: session, title: .verbatim("Toolchain"), subtitle: .verbatim("Ready"), body: .verbatim("CLT ready. Unlock.")) && n1?.link == "apelin://conversation/\(session)" && n2?.subtitle == nil && n2?.title == .verbatim("Set up") && n2?.body == .verbatim(String(repeating: "x", count: AgentNoticeRules.maximumBodyLength - 1) + "…") && nBlank == nil && nCap == nil && nAfterPrompt?.identifier == "\(session).notice.5" && nAfterTurn?.identifier == "\(session).notice.\(5 + AgentNoticeRules.maximumPerTurn)" && nSeen == nil && legacyMarks == AgentNoticeMarks(turns: 2, approvals: 1, notices: 0), "agent notice formatting, truncation, per-turn cap reset, marks and legacy decode")

    // Persistence, replay suppression, headless counting & gone-session pruning.
    final class Posted: @unchecked Sendable {
        private let lock = NSLock(); private var items: [AgentNotice] = []
        func append(_ n: AgentNotice) {
            lock.withLock { items.append(n) }
        }

        var all: [AgentNotice] {
            lock.withLock { items }
        }
    }
    let folder = scratch.appendingPathComponent("notices")
    let sessionsDir = folder.appendingPathComponent("sessions")
    let file = folder.appendingPathComponent("notices.json")
    func savedMarks() -> [String: AgentNoticeMarks]? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: AgentNoticeMarks].self, from: $0) }
    }
    func relayRun(session owner: String, headless: Bool, events: [(String, JSONValue?)], posted: Posted) async {
        let task = TaskID.make()
        let rec = TaskRegistry.Record(id: task, kind: .agent, state: .running, createdAt: Date(), updatedAt: Date(), lastSeq: .start, owner: .agent, ownerKey: owner, cancelRequested: false)
        let notices = AgentNotices(file: file, sessions: sessionsDir) { posted.append($0) }
        await notices.opened(session: owner, task: task, headless: headless)
        for (kind, payload) in events {
            await notices.relayed(rec, kind: kind, payload: payload)
        }
    }

    try? FileManager.default.createDirectory(at: sessionsDir.appendingPathComponent(session), withIntermediateDirectories: true)
    let posted = Posted()
    let doneEvt: (String, JSONValue?) = ("finished", .object(["reason": .string("completed")]))
    let turn: [(String, JSONValue?)] = [("prompt", .object(["text": .string("Hide")])), ("notice", .object(["body": .string("Build failed.")])), ("message", .object(["text": .string("Built.")])), doneEvt]
    await relayRun(session: session, headless: false, events: turn, posted: posted)
    await relayRun(session: session, headless: false, events: turn + [("prompt", .object(["text": .string("Again")])), ("notice", .object(["body": .string("Installed.")])), doneEvt], posted: posted)
    await relayRun(session: session, headless: true, events: [doneEvt, doneEvt, doneEvt], posted: posted)
    check(posted.all.map(\.identifier) == ["\(session).notice.1", "\(session).turn.1", "\(session).notice.2", "\(session).turn.2"] && posted.all.last?.body == .key("Done") && savedMarks()?[session] == AgentNoticeMarks(turns: 3, approvals: 0, notices: 2), "replayed turns and notices suppressed; headless advances marks without posting")

    try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(session))
    let other = "5f0c2a8e-1d3b-4e6f-8a9c-7b2d4e6f8a1c"
    try? FileManager.default.createDirectory(at: sessionsDir.appendingPathComponent(other), withIntermediateDirectories: true)
    await relayRun(session: other, headless: false, events: [doneEvt], posted: posted)
    check(savedMarks()?[session] == nil && savedMarks()?[other] == AgentNoticeMarks(turns: 1, approvals: 0) && posted.all.count == 5, "prunes marks of deleted session")
}

func agentOpenAndHostRunChecks() async {
    final class Log: @unchecked Sendable {
        private let lock = NSLock(); private var items: [String] = []
        func append(_ s: String) {
            lock.withLock { items.append(s) }
        }

        var lines: [String] {
            lock.withLock { items }
        }
    }
    func eventually(_ cond: () async -> Bool) async -> Bool {
        for _ in 0 ..< 5000 {
            if await cond() {
                return true
            }; try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return await cond()
    }
    struct OpenFailed: Error {}
    func heldOpen(throwsError: Bool = false) async -> (turns: AgentOpenTurns, session: String, log: Log, gate: Gate, holder: Task<Void?, Error>) {
        let turns = AgentOpenTurns(); let s = UUID().uuidString; let log = Log(); let gate = Gate()
        let holder = Task {
            try await turns.run(for: s) {
                log.append("first"); await gate.wait()
                if throwsError {
                    throw OpenFailed()
                }
                log.append("first-done")
            }
        }
        let began = await eventually { log.lines == ["first"] }
        check(began, "first open begins immediately")
        return (turns, s, log, gate, holder)
    }

    // 1. Serialization, other-session independence & session release.
    do {
        let t = await heldOpen()
        let second = Task { await t.turns.run(for: t.session) { t.log.append("second") } }
        let w1 = await eventually { await t.turns.waiting(t.session) == 1 }
        let other = Task { await t.turns.run(for: UUID().uuidString) { t.log.append("other") } }
        await other.value
        let mid = t.log.lines
        t.gate.open(); _ = try? await t.holder.value; await second.value
        let (again, left) = await (t.turns.run(for: t.session) { "ok" }, t.turns.waiting(t.session))
        check(w1 && mid == ["first", "other"] && t.log.lines == ["first", "other", "first-done", "second"] && again == "ok" && left == 0, "AgentOpenTurns serializes same session without blocking others")
    }

    // 2. Failed open propagates error and unblocks next waiter.
    do {
        let t = await heldOpen(throwsError: true)
        let next = Task { await t.turns.run(for: t.session) { t.log.append("next"); return "ok" } }
        _ = await eventually { await t.turns.waiting(t.session) == 1 }
        t.gate.open()
        var threw = false; if case .failure(is OpenFailed) = await t.holder.result {
            threw = true
        }
        let nextVal = await next.value
        check(threw && nextVal == "ok" && t.log.lines == ["first", "next"], "failed open propagates error and unblocks next")
    }

    // 3. FIFO ordering of 5 waiters.
    do {
        let t = await heldOpen()
        var waiters: [Task<Void?, Never>] = []
        for i in 1 ... 5 {
            waiters.append(Task { await t.turns.run(for: t.session) { t.log.append("open \(i)") } })
            _ = await eventually { await t.turns.waiting(t.session) == i }
        }
        t.gate.open(); _ = try? await t.holder.value
        for w in waiters {
            await w.value
        }
        check(t.log.lines == ["first", "first-done"] + (1 ... 5).map { "open \($0)" }, "waiters execute in FIFO order")
    }

    // 4. 20 concurrent opens register session once.
    do {
        let turns = AgentOpenTurns(); let s = UUID().uuidString
        let lock = NSLock(); var registered = false; var registrations = 0; var hits = 0; let count = 20
        let opens = (0 ..< count).map { _ in
            Task {
                await turns.run(for: s) {
                    guard !lock.withLock({
                        if registered {
                            hits += 1
                        }; return registered }) else { return }
                    _ = await eventually { await turns.waiting(s) == count - 1 }
                    lock.withLock { registered = true; registrations += 1 }
                }
            }
        }
        var answered = 0; for o in opens where await o.value != nil {
            answered += 1
        }
        let left = await turns.waiting(s)
        check(answered == count && registrations == 1 && hits == count - 1 && left == 0, "20 concurrent opens register once and 19 hit cache")
    }

    // 5. Cancelled waiter leaves queue; pre-cancelled task never queues.
    do {
        let t = await heldOpen()
        let cancelled = Task { await t.turns.run(for: t.session) { t.log.append("cancelled") } }
        _ = await eventually { await t.turns.waiting(t.session) == 1 }
        let kept = Task { await t.turns.run(for: t.session) { t.log.append("kept") } }
        _ = await eventually { await t.turns.waiting(t.session) == 2 }
        cancelled.cancel()
        let leftQueue = await eventually { await t.turns.waiting(t.session) == 1 }
        let cancelAns: Void? = await cancelled.value
        let preCancelled = Task { while !Task.isCancelled {
            await Task.yield()
        }; return await t.turns.run(for: t.session) { t.log.append("late") } }
        preCancelled.cancel()
        let lateAns: Void? = await preCancelled.value
        let stillOne = await t.turns.waiting(t.session) == 1
        t.gate.open(); _ = try? await t.holder.value; await kept.value
        check(leftQueue && cancelAns == nil && lateAns == nil && stillOne && t.log.lines == ["first", "first-done", "kept"], "cancelled and pre-cancelled waiters leave queue intact")
    }

    // MARK: AgentHostRun

    do {
        let s = UUID().uuidString.lowercased(); let other = UUID().uuidString.lowercased()
        let reopen = AgentOpenRequest(projectName: "Tweak", sessionID: s, approvalMode: .confirm)
        let run = AgentHostRun()
        let (first, beforeMsg) = await (run.forwarded(reopen, sessionID: s, byApp: true), run.forwarded(reopen, sessionID: s, byApp: true))
        await run.messageReached(s)
        let (afterMsg, otherOpen, freshHost) = await (
            run.forwarded(reopen, sessionID: s, byApp: true),
            run.forwarded(AgentOpenRequest(projectName: "Tweak", sessionID: other, approvalMode: .confirm), sessionID: other, byApp: true),
            AgentHostRun().forwarded(reopen, sessionID: s, byApp: true),
        )
        check(first.hostRestarted == true && first.sessionID == s && first.projectName == "Tweak" && beforeMsg.hostRestarted == true && afterMsg.hostRestarted == nil && otherOpen.hostRestarted == true && freshHost.hostRestarted == true, "AgentHostRun sets hostRestarted until first message per session per host run")

        let gen = UUID().uuidString.lowercased()
        let forged = AgentOpenRequest(projectName: "Tweak", approvalMode: .confirm, hostRestarted: true)
        var reached = reopen; reached.hostRestarted = true
        let wire = try? JSONCoding.decode(AgentOpenRequest.self, from: Data(#"{"approvalMode":"confirm","sessionID":"\#(s)","hostRestarted":true}"#.utf8))
        let stripped = await [
            run.forwarded(AgentOpenRequest(projectName: "Tweak", approvalMode: .confirm), sessionID: gen, byApp: true),
            run.forwarded(AgentOpenRequest(projectName: "Tweak", approvalMode: .confirm, prompt: "Build"), sessionID: gen, byApp: false),
            run.forwarded(forged, sessionID: gen, byApp: true),
            run.forwarded(forged, sessionID: gen, byApp: false),
            run.forwarded(reached, sessionID: s, byApp: true),
            run.forwarded(wire ?? reopen, sessionID: s, byApp: true),
        ]
        check(wire?.hostRestarted == true && stripped.allSatisfy { $0.hostRestarted == nil }, "brand-new, agent and caller-forged hostRestarted are stripped")
    }
}
