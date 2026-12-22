import ApelinCore
import ApelinProtocol
import Foundation

func checkTurnFollowing() {
    let sent = ComposerDraft(text: "Build it"), busy = [prompt(1, "Earlier"), event(2, "messageStarted")]
    let local = transcript([], sending: [sent]), waiting = transcript(busy, sending: [sent])
    let hostQueued = transcript(busy + [event(3, "queued", ["id": .string(sent.id.uuidString), "text": .string("Build it")])], sending: [sent])
    let fromRows = transcript([prompt(1, "Review", from: "s1"), prompt(2, "Own"), prompt(3, "Unknown", from: "s2")]).messages
    check(TurnFollowing.turnMessage(in: local.messages) == sent.id && TurnFollowing.turnMessage(in: waiting.messages) != sent.id && TurnFollowing.turnMessage(in: hostQueued.messages) == waiting.messages.first?.id && TurnFollowing.turnMessage(in: fromRows) == fromRows.last { $0.role == .user }?.id && TurnFollowing.turnMessage(in: []) == nil)

    let userID = UUID()
    let turnRows = transcript([prompt(1, "Write a long story", id: userID), event(2, "messageStarted"), textEvent(3, "thinking", "Planning the story out"), textEvent(4, "text", "Once upon a time")]).messages
    check(TokenEstimate.tokens(in: "abcdefgh") == 2 && TokenEstimate.tokens(in: "你好世界") == 4 && TokenEstimate.tokens(in: "ok 好") == 1.75 && TurnFollowing.replyTokens(in: turnRows, after: userID) == 4)

    func pace(_ tokens: Double, seconds: Double) -> TurnFollowing.Pace {
        var pace = TurnFollowing.Pace(), time = 10.0, total = 0.0
        while time <= 10 + seconds {
            total += tokens; pace.observe(tokens: total, at: time); time += 0.25
        }
        return pace
    }
    let slow = pace(5, seconds: 8), fast = pace(30, seconds: 8)
    var backlog = TurnFollowing.Pace(), atThreshold = TurnFollowing.Pace()
    backlog.observe(tokens: 4000, at: 0); backlog.observe(tokens: 4040, at: 2)
    atThreshold.observe(tokens: 1, at: 0); atThreshold.observe(tokens: 101, at: 2)
    check(abs((slow.tokensPerSecond ?? 0) - 20) < 0.01 && !slow.isFast && abs((fast.tokensPerSecond ?? 0) - 120) < 0.01 && fast.isFast && !pace(30, seconds: 0.5).isFast && TurnFollowing.Pace().tokensPerSecond == nil && !backlog.isFast && !atThreshold.isFast)
    atThreshold.observe(tokens: 103, at: 2)
    check(atThreshold.isFast)

    for (p, offset, latest, expected) in [
        (slow, 300 as CGFloat, 2000 as CGFloat, TurnFollowing.Move.latest), (slow, 1900, 2600, .latest),
        (fast, 0, 300, .latest), (fast, 300, 2000, .stop(400)), (fast, 300, 400, .stop(400)), (fast, 1900, 2600, .stop(1900)),
    ] {
        check(TurnFollowing.move(pace: p, offset: offset, latest: latest, messageTop: 500, topInset: 100) == expected)
    }
    print("ok: turn following pace and scroll stops")
}

func checkSidebarOrder() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let today = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
    func at(_ hours: Double) -> Date {
        today.addingTimeInterval(hours * 3600)
    }
    func sections(_ chats: [ChatSummary]) -> SidebarOrder.Sections {
        SidebarOrder.sections(of: chats, calendar: calendar)
    }

    var build = ChatRecord(summary: ChatSummary(title: "Build", lastInteraction: at(9), projectName: "Clock"), sessionID: UUID().uuidString.lowercased(), task: agentTask("build-task"))
    var docs = ChatRecord(summary: ChatSummary(title: "Docs", lastInteraction: at(10), projectName: "Clock")), notes = ChatRecord(summary: ChatSummary(title: "Notes", lastInteraction: at(-20), projectName: "Clock"))
    let plan = ChatSummary(title: "Plan", lastInteraction: at(-30), projectName: "Clock", isPinned: true)
    func listed() -> SidebarOrder.Sections {
        sections([build.summary, docs.summary, plan, notes.summary])
    }

    let start = listed()
    check(start.pinned == [plan.id] && SidebarOrder.newest([build.summary, docs.summary, plan, notes.summary])?.id == docs.summary.id)
    check(start.days == [.init(start: today, chats: [docs.summary.id, build.summary.id]), .init(start: at(-24), chats: [notes.summary.id]), .init(start: at(-48), chats: [])])

    let output = [
        event(1, "messageStarted", at: at(11)), textEvent(2, "text", "Building", at: at(11)), toolCall(3, "t1", "shell_run", at: at(11)),
        approvalReq(4, "a1", at: at(12)), stateEvent(5, .waitingForApproval, at: at(12)), approvalRes(6, "a1", "approve", at: at(12)),
        toolResult(7, "t1", "ok", at: at(12)), textEvent(8, "message", "Built and installed.", at: at(12)), textEvent(9, "title", "Build the tweak", at: at(12)),
        event(10, "compactionStarted", at: at(12)), event(11, "compactionFinished", ["outcome": .string("compacted")], at: at(12)),
        prompt(12, "Review it", from: "other-session", at: at(13)), event(13, "finished", ["reason": .string("completed")], at: at(13)),
    ]
    check(build.take(output) == output)
    build.summary.suggestTitle("Build the tweak")
    build.summary.isWorking = false
    check(build.summary.lastInteraction == at(9) && listed() == start)
    build.reopen(as: agentTask("build-task-2"))
    check(build.take(output.map { TaskEvent(seq: $0.seq, kind: $0.kind, time: at(14), payload: $0.payload) }).isEmpty && build.summary.lastInteraction == at(9) && listed() == start)

    let message = ComposerDraft(text: "Now the lock screen")
    build.draft = message
    build.submit(message, at: at(15))
    check(build.sending?.map(\.id) == [message.id] && build.draft.text.isEmpty && listed().days.first?.chats == [build.summary.id, docs.summary.id])
    build.summary.isWorking = true
    docs.submit(ComposerDraft(text: "Fix the link"), at: at(16))
    check(listed().days.first?.chats == [docs.summary.id, build.summary.id])
    build.submit(ComposerDraft(text: "And the dock"), at: at(17))
    check(listed().days.first?.chats == [build.summary.id, docs.summary.id] && build.sending?.count == 2)
    notes.submit(ComposerDraft(text: "Next steps"), at: at(30))
    check(listed().days == [.init(start: at(24), chats: [notes.summary.id]), .init(start: today, chats: [build.summary.id, docs.summary.id]), .init(start: at(-48), chats: [])])

    let opened = jsonValue(#"{"sessionID":"\#(UUID().uuidString.lowercased())","task":{"taskID":"child-task","kind":"agent"},"title":"Docs pass","prompt":"Write the README"}"#)
    var adopted = ChatAdoption.record(opened: opened, parent: build, records: [build], now: at(18))!
    let childOutput = [prompt(1, "Write the README", at: at(18)), event(2, "messageStarted", at: at(19)), textEvent(3, "message", "Done.", at: at(20)), event(4, "finished", ["reason": .string("completed")], at: at(20))]
    check(adopted.summary.lastInteraction == at(18) && adopted.take(childOutput) == childOutput && adopted.summary.lastInteraction == at(18) && sections([build.summary, docs.summary, adopted.summary]).days.first?.chats == [adopted.summary.id, build.summary.id, docs.summary.id])
    adopted.submit(ComposerDraft(text: "Add a changelog"), at: at(21))
    let missed = AgentSessionSummary(sessionID: UUID().uuidString.lowercased(), task: agentTask("missed-task"), state: .running, updatedAt: at(22), parentSessionID: build.sessionID)
    check(adopted.summary.lastInteraction == at(21) && ChatAdoption.record(session: missed, records: [build], now: at(23))?.summary.lastInteraction == at(23) && ChatAdoption.record(linked: missed, projectName: "Clock", records: [build], now: at(23))?.summary.lastInteraction == at(23))

    let first = ChatSummary(id: UUID(), title: "A", lastInteraction: at(5)), second = ChatSummary(id: UUID(), title: "B", lastInteraction: at(5))
    let older = try JSONDecoder().decode(ChatSummary.self, from: Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","updated":10,"isPinned":false,"isWorking":false}"#.utf8))
    let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(older)) as? [String: Any]
    check(SidebarOrder.newestFirst([first, second]).map(\.id) == SidebarOrder.newestFirst([second, first]).map(\.id) && older.lastInteraction == Date(timeIntervalSinceReferenceDate: 10) && written?["updated"] as? Double == 10 && written?["lastInteraction"] == nil)
    print("ok: sidebar ordering by reader interaction")
}

func checkProjectMenuOrder() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ hours: Double) -> Date {
        start.addingTimeInterval(hours * 3600)
    }
    func chat(_ project: String?, _ hours: Double) -> ChatSummary {
        ChatSummary(title: "", lastInteraction: at(hours), projectName: project)
    }
    let projects = ["Alarm", "Clock", "Dock", "Fan", "Gear", "Hook", "Ink"], created = ["Ink": at(1), "Alarm": at(-20), "Hook": at(-30)]
    let chats = [chat("Alarm", 7), chat("Clock", 6), chat("Dock", 5), chat("Fan", 4), chat("Gear", 3), chat("Hook", 2), chat("Alarm", -10), chat(nil, 9), chat("Gone", 8)]
    let many = ProjectMenuOrder.split(projects, created: created, chats: chats, open: nil), made = ProjectMenuOrder.split(projects, created: ["Ink": at(10)], chats: chats, open: nil)
    check(ProjectMenuOrder.split(["Alarm", "Clock", "Dock"], created: [:], chats: [chat("Alarm", 1), chat("Dock", 3), chat("Alarm", 2)], open: nil) == .init(top: ["Dock", "Alarm", "Clock"], more: []))
    check(many == .init(top: ["Alarm", "Clock", "Dock", "Fan", "Gear"], more: ["Hook", "Ink"]) && ProjectMenuOrder.split(projects, created: created, chats: chats, open: "Ink") == .init(top: ["Alarm", "Clock", "Dock", "Fan", "Gear", "Ink"], more: ["Hook"]) && ProjectMenuOrder.split(projects, created: created, chats: chats, open: "Clock") == many)
    check(made.top.first == "Ink" && made.more == ["Gear", "Hook"] && ProjectMenuOrder.split(["Zip", "Bell", "Mug"], created: [:], chats: [], open: nil).top == ["Bell", "Mug", "Zip"])
    print("ok: project menu ordering")
}

func checkChatDeletion() {
    let untitled = ChatSummary.untitled(lastInteraction: Date(), projectName: "Clock"), named = makeRecord("Hook the clock", project: "Clock", sessionID: UUID().uuidString.lowercased())
    var pinned = untitled
    pinned.isPinned = true
    let opened = AgentSessionSummary(sessionID: UUID().uuidString.lowercased(), task: agentTask("opened-task"), state: .running, updatedAt: Date(), parentSessionID: named.sessionID)
    let adopted = ChatAdoption.record(session: opened, records: [named])!.summary
    check(untitled.isUntitled && adopted.isUntitled)
    for chat in [untitled, pinned, named.summary, adopted] {
        var working = chat
        working.isWorking = true
        check(ChatRowAction.trailingSwipe(for: chat) == [.delete] && ChatRowAction.menu(for: chat).last == .delete && ChatRowAction.trailingSwipe(for: working) == [.delete, .stop] && ChatRowAction.menu(for: working).first == .stop && ChatRowAction.menu(for: working).last == .delete)
    }
    var working = named.summary
    working.isWorking = true
    check(ChatRowAction.menu(for: untitled) == [.pin, .delete] && ChatRowAction.menu(for: pinned) == [.unpin, .delete] && ChatRowAction.leadingSwipe(for: pinned) == [.unpin] && ChatRowAction.leadingSwipe(for: untitled) == [.pin])
    check(ChatDeletion.confirmation(for: named.summary, from: .sidebarRow) == nil && ChatDeletion.confirmation(for: untitled, from: .sidebarRow) == nil && ChatDeletion.confirmation(for: named.summary, from: .moreMenu) == .delete && ChatDeletion.confirmation(for: untitled, from: .moreMenu) == .delete && ChatDeletion.confirmation(for: working, from: .sidebarRow) == .stopAndDelete && ChatDeletion.confirmation(for: working, from: .moreMenu) == .stopAndDelete)
    print("ok: chat row actions and deletion confirmation")
}

func checkChatUnread() throws {
    let p = prompt(1, "Build it", id: UUID())
    let turn = [p, event(2, "messageStarted"), textEvent(3, "text", "Building"), textEvent(4, "message", "Built and installed."), event(5, "finished", ["reason": .string("completed")])]
    for (ev, expected) in [(textEvent(1, "message", "Done"), true), (textEvent(1, "message", " \n"), false), (event(1, "error", ["message": .string("The provider stopped")]), true), (event(1, "approvalRequested", ["approvalID": .string("a1")]), true), (event(1, "finished", ["reason": .string("failed")]), true), (event(1, "finished"), true), (event(1, "finished", ["reason": .string("aborted")]), false)] {
        check(ChatUnread.isReply(ev) == expected)
    }
    for kind in ["prompt", "steer", "queued", "title", "received", "text", "thinking", "toolCall", "toolResult", "messageStarted", TaskEvent.stateKind] {
        check(!ChatUnread.isReply(textEvent(1, kind, "words")))
    }

    func record() -> ChatRecord {
        makeRecord("Build", project: "Clock", task: agentTask())
    }
    var away = record(), viewed = record(), asking = record(), written = record(), reopened = record(), running = record(), saved = record()
    let fresh = away.take(turn)
    check(away.summary.noteReplies(in: fresh, isViewed: false) && away.summary.isUnread && away.summary.showsUnread && !away.summary.noteReplies(in: fresh, isViewed: false))
    check(!viewed.summary.noteReplies(in: viewed.take(turn), isViewed: true) && !viewed.summary.isUnread && !asking.summary.noteReplies(in: asking.take([p, textEvent(2, "title", "Build")]), isViewed: false))
    check(away.summary.markRead() && !away.summary.isUnread && !away.summary.markRead())
    written.summary.noteReplies(in: written.take(turn), isViewed: false)
    written.submit(ComposerDraft(text: "And again"))
    _ = reopened.take(turn)
    reopened.reopen(as: agentTask())
    let replayed = reopened.take(turn), next = reopened.take([prompt(6, "Once more", id: UUID()), textEvent(7, "message", "Done again.")])
    check(!written.summary.isUnread && replayed.isEmpty && !reopened.summary.noteReplies(in: replayed, isViewed: false) && next.count == 2 && reopened.summary.noteReplies(in: next, isViewed: false))

    running.summary.isWorking = true
    running.summary.noteReplies(in: running.take(Array(turn.prefix(4))), isViewed: false)
    check(running.summary.isUnread && !running.summary.showsUnread)
    running.summary.isWorking = false
    check(running.summary.showsUnread)

    func chat(_ project: String?, unread: Bool, working: Bool = false) -> ChatSummary {
        var s = ChatSummary(title: "", lastInteraction: Date(), projectName: project)
        s.isUnread = unread
        s.isWorking = working
        return s
    }
    let counts = ChatUnread.Counts([chat("Pineora", unread: true), chat("Pineora", unread: true), chat("Pineora", unread: true), chat("Pineora", unread: false), chat("Pineora", unread: true, working: true), chat("Clock", unread: true), chat("Dock", unread: false), chat(nil, unread: true), chat(nil, unread: false)])
    check(counts.projects == ["Pineora": 3, "Clock": 1] && counts.general == 1 && counts.total(of: ["Clock", "Dock", "Gone"]) == 1 && ChatUnread.menuTitle("Pineora", unread: 3) == "Pineora - 3" && ChatUnread.menuTitle("Pineora", unread: 0) == "Pineora")
    saved.summary.isUnread = true
    try check(roundTrip(saved).summary.isUnread && !roundTrip(chat("Clock", unread: false)).isUnread && !JSONDecoder().decode(ChatSummary.self, from: Data(#"{"id":"\#(UUID())","title":"Alarm","updated":0,"projectName":"Clock","isPinned":false,"isWorking":false}"#.utf8)).isUnread)
    print("ok: unread tracking, counts and persistence")
}

func checkAppPolicies() throws {
    // CompletedBuilds
    let build = AgentToolName.projectBuild.rawValue, okJSON = "{\"artifacts\":[],\"buildID\":\"b1\",\"diagnostics\":[],\"logExcerpt\":\"ok\",\"succeeded\" : true}"
    let buildEvents = [
        toolCall(1, "b1", build), toolResult(2, "b2", okJSON, tool: build, isError: false),
        toolResult(3, "b3", okJSON.replacingOccurrences(of: "true", with: "false"), tool: build, isError: false),
        toolResult(4, "b4", "refused: the build description could not be checked", tool: build, isError: true),
        toolResult(5, "b5", okJSON, tool: build, isError: true), toolResult(6, "b6", okJSON, tool: AgentToolName.shellRun.rawValue, isError: false),
        toolResult(7, "b7", okJSON, tool: "build", isError: false), toolResult(8, "b8", "{\"succeeded\" : tr", tool: build, isError: false),
        toolResult(9, "b9", okJSON, tool: build, isError: false),
    ]
    check(buildEvents.map(CompletedBuilds.isCompletedBuild) == [false, true, false, false, false, false, false, false, true] && CompletedBuilds.count(in: buildEvents) == 2 && CompletedBuilds.count(in: []) == 0)

    // StarPromptState
    let day = StarPromptState.checkInterval, start = Date(timeIntervalSince1970: 1_800_000_000)
    var star = StarPromptState()
    star.count(9)
    check(!star.mayCheck(at: start))
    star.count(1)
    check(star.mayCheck(at: start))
    star.recordCheck(at: start)
    star.count(5)
    check(!star.mayCheck(at: start.addingTimeInterval(day - 60)) && star.mayCheck(at: start.addingTimeInterval(day)) && star.mayCheck(at: start.addingTimeInterval(-60)))
    var later = star, starred = star
    for ask in 1 ... StarPromptState.maximumAsks {
        let now = start.addingTimeInterval(Double(ask) * day)
        check(later.mayCheck(at: now))
        later.recordCheck(at: now)
        later.recordAsk()
        check(later.builds == 0 && later.timesAsked == ask)
        later.count(9)
        check(!later.mayCheck(at: now.addingTimeInterval(2 * day)))
        later.count(1)
    }
    check(!later.isOpen && !later.mayCheck(at: start.addingTimeInterval(30 * day)))
    later.count(10)
    starred.finish()
    starred.count(100)
    try check(later.builds == 0 && !starred.isOpen && !starred.mayCheck(at: start.addingTimeInterval(9 * day)) && roundTrip(later) == later)

    // SignInElsewhere (#49)
    let signInCases: [(String, [String: JSONValue?], SignInProgress.Step.Elsewhere?)] = [
        ("deviceCode", ["code": .string("WDJB-MJHT"), "verificationURL": .string("https://github.com/login/device"), "pageHoldsCode": .bool(false)], .code),
        ("deviceCode", ["code": .string("WDJB-MJHT"), "verificationURL": .string("https://www.kimi.com/code/authorize?user_code=WDJB-MJHT"), "pageHoldsCode": .bool(true)], .page),
        ("authorize", ["url": .string("https://claude.ai/oauth/authorize?client_id=c&redirect_uri=http%3A%2F%2Flocalhost%3A53692%2Fcallback&state=s"), "acceptsCallbackURL": .bool(true)], .redirect),
        ("authorize", ["url": .string("https://cursor.com/loginDeepControl?challenge=c&uuid=u&mode=login"), "acceptsCallbackURL": .bool(false)], .page),
        ("authorize", ["url": .string("https://app.kiro.dev/signin?state=s&redirect_uri=http%3A%2F%2Flocalhost%3A49153&redirect_from=KiroIDE"), "acceptsCallbackURL": .bool(false)], nil),
        ("authorize", ["url": .string("https://example.com/authorize?redirect_uri=http://127.0.0.1:3128/oauth/callback"), "acceptsCallbackURL": .bool(false)], nil),
        ("authorize", ["url": .string("https://example.com/authorize?return=http%3A%2F%2F%5B%3A%3A1%5D%3A8080%2F"), "acceptsCallbackURL": .bool(false)], nil),
    ]
    for (kind, payload, expected) in signInCases {
        var progress = SignInProgress()
        progress.apply(event(1, kind, payload))
        check(progress.step.elsewhere == expected)
    }
    check(!SignInProgress.Step.returnsToThisDevice(URL(string: "https://example.com/?next=https%3A%2F%2Fexample.com%2Fdone")!) && !SignInProgress.Step.returnsToThisDevice(URL(string: "https://localhost.example.com/authorize?state=localhost")!) && SignInProgress.Step.starting.elsewhere == nil && SignInProgress.Step.keys([]).elsewhere == nil && SignInProgress.Step.ended(.failed, message: nil).elsewhere == nil)

    // WebAddress & LinkedPackage
    for (typed, expected) in [
        ("example.com", "https://example.com"), ("  www.apple.com/iphone/\n", "https://www.apple.com/iphone/"),
        ("example.com/page?q=1#top", "https://example.com/page?q=1#top"), ("//example.com/x", "https://example.com/x"),
        ("localhost:8080/x", "https://localhost:8080/x"), ("203.0.113.10/status", "https://203.0.113.10/status"),
        ("http://example.com/a", "http://example.com/a"), ("https://example.com", "https://example.com"),
        ("http://intranet/wiki", "http://intranet/wiki"), ("example.com/a%20b", "https://example.com/a%20b"),
    ] {
        check(WebAddress.url(from: typed)?.absoluteString == expected)
    }
    check(WebAddress.url(from: "HTTPS://Example.com/A")?.scheme?.lowercased() == "https" && WebAddress.url(from: "example.com/维基?q=百科")?.absoluteString.hasPrefix("https://example.com/%E7%BB%B4%E5%9F%BA?q=") == true)
    for refused in ["", "   ", "https://", "apelin", "two words", "example.com/a b", "ftp://example.com/file", "file:///etc/passwd", "javascript:alert(1)", "mailto:someone@example.com", "user:secret@example.com", "https://user:secret@example.com/", "tel:+123456", "apelin://chat?prompt=hi"] {
        check(WebAddress.url(from: refused) == nil)
    }

    let licenses = Data(#"[{"id":"app/Apelin","name":"Apelin","license":"MIT","url":"","text":"","version":"0.4.7"},{"id":"kwwk/LICENSE","name":"kwwk","license":"MIT","url":"","text":"","version":"0.1.121"},{"id":"kwwk/Sources/x/LICENSE","name":"kwwk / Sources/x","license":"MIT","url":"","text":""},{"id":"dog/LICENSE","name":"Dog","license":"MIT","url":"","text":"","version":"997b8c58047c9bda25f95dce55390d5439bb02bd"},{"id":"then/LICENSE","name":"Then","license":"MIT","url":"","text":""}]"#.utf8)
    for (name, expected) in [("kwwk", "0.1.121"), ("Apelin", "0.4.7"), ("Dog", nil), ("Then", nil), ("Missing", nil)] {
        check(LinkedPackage.version(of: name, in: licenses) == expected)
    }
    check(LinkedPackage.version(of: "kwwk", in: Data("not json".utf8)) == nil)

    // RetiredProviderCleanup
    let suite = "wiki.qaq.apelin.test.retired-provider-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    for (k, v) in [
        "enabledModels.antigravity": ["gemini-4-neon-high"], "customModels.antigravity": ["custom-agy"], "hiddenModels.antigravity": ["hidden-agy"],
        "modelLimits.antigravity": ["gemini-4-neon-high": ["contextWindow": 200_000]], "modelLimits.antigravity.unreadable": "corrupt",
        "enabledModels.openAI": ["gpt-5"], "customModels.openAI": ["custom-openai"], "hiddenModels.openAI": ["hidden-openai"],
        "modelLimits.openAI": ["gpt-5": ["contextWindow": 400_000]], "modelLimits.openAI.unreadable": "keep-aside",
        "composer.modelSelection": Data(#"{"provider":"antigravity","model":"gemini-4-neon-high","supportedEfforts":["low","high"],"effort":"high","tier":"priority"}"#.utf8),
    ] as [String: Any] {
        defaults.set(v, forKey: k)
    }
    EnabledModels.forgetRetiredProviders(in: defaults)
    for k in ["enabledModels.antigravity", "customModels.antigravity", "hiddenModels.antigravity", "modelLimits.antigravity", "modelLimits.antigravity.unreadable", "composer.modelSelection"] {
        check(defaults.object(forKey: k) == nil)
    }
    check(defaults.string(forKey: "composer.reasoningEffort") == AgentReasoningEffort.high.rawValue && defaults.string(forKey: "composer.serviceTier") == AgentServiceTier.priority.rawValue && defaults.stringArray(forKey: "enabledModels.openAI") == ["gpt-5"] && defaults.stringArray(forKey: "customModels.openAI") == ["custom-openai"] && defaults.stringArray(forKey: "hiddenModels.openAI") == ["hidden-openai"] && defaults.dictionary(forKey: "modelLimits.openAI") != nil && defaults.string(forKey: "modelLimits.openAI.unreadable") == "keep-aside")
    for preserved in [Data(#"{"provider":"openAI","model":"gpt-5","supportedEfforts":["high"]}"#.utf8), Data("not-json".utf8)] {
        defaults.set(preserved, forKey: "composer.modelSelection")
        EnabledModels.forgetRetiredProviders(in: defaults)
        check(defaults.data(forKey: "composer.modelSelection") == preserved)
    }
    defaults.removeObject(forKey: "composer.modelSelection")
    EnabledModels.forgetRetiredProviders(in: defaults)
    check(defaults.object(forKey: "composer.modelSelection") == nil)

    // ModelLimitsStore reasoning & ComposerModelSelection effort resolution
    let limitsSuite = "wiki.qaq.apelin.test.model-limits-\(UUID())", limitsDefaults = UserDefaults(suiteName: limitsSuite)!
    defer { limitsDefaults.removePersistentDomain(forName: limitsSuite) }
    var notifications = 0
    let observer = NotificationCenter.default.addObserver(forName: ModelLimitsStore.didChangeNotification, object: nil, queue: nil) { _ in
        notifications += 1
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    ModelLimitsStore.save(AgentModelLimits(contextWindow: 128_000, maxOutputTokens: 16384, reasoning: true), for: .openAICompatible, model: "my-reasoner", in: limitsDefaults)
    check(ModelLimitsStore.limits(for: .openAICompatible, model: "my-reasoner", in: limitsDefaults) == AgentModelLimits(contextWindow: 128_000, maxOutputTokens: 16384, reasoning: true))
    check(notifications == 1)

    ModelLimitsStore.save(AgentModelLimits(reasoning: false), for: .openAI, model: "gpt-5.4", in: limitsDefaults)
    check(ModelLimitsStore.limits(for: .openAI, model: "gpt-5.4", in: limitsDefaults) == AgentModelLimits(reasoning: false))
    check(notifications == 2)

    let compatAccount = AgentAccount(provider: .openAICompatible, method: .apiKey, signedIn: true, models: ["my-reasoner", "plain-model"], usesAPIKey: true)
    let openAIAccount = AgentAccount(
        provider: .openAI, method: .apiKey, signedIn: true, models: ["gpt-5.4", "o-custom"], usesAPIKey: true,
        reasoningEfforts: ["gpt-5.4": [.off, .low, .medium, .high, .xhigh]],
    )
    check(ComposerModelSelection.selection(of: "my-reasoner", in: compatAccount, in: limitsDefaults).supportedEfforts == [.off, .low, .medium, .high])
    check(ComposerModelSelection.selection(of: "plain-model", in: compatAccount, in: limitsDefaults).supportedEfforts == [])
    check(ComposerModelSelection.selection(of: "gpt-5.4", in: openAIAccount, in: limitsDefaults).supportedEfforts == [])
    check(ComposerModelSelection.supportedEfforts(for: "gpt-5.4", in: openAIAccount, limits: nil) == [.off, .low, .medium, .high, .xhigh])
    check(ComposerModelSelection.supportedEfforts(for: "o-custom", in: openAIAccount, limits: AgentModelLimits(reasoning: true)) == [.off, .low, .medium, .high])

    // Models whose levels miss low, high and max still get a picker (#121).
    let levelsAccount = AgentAccount(
        provider: .openRouter, method: .apiKey, signedIn: true, models: ["wide", "fixed", "unsaid"], usesAPIKey: true,
        reasoningEfforts: ["wide": [.off, .medium, .xhigh], "fixed": [.off], "unsaid": [.off, .minimal, .low, .medium, .high]],
    )
    check(ComposerModelSelection.catalogEfforts(for: "wide", in: levelsAccount, in: limitsDefaults) == [.off, .medium, .xhigh])
    check(ComposerModelSelection.catalogEfforts(for: "fixed", in: levelsAccount, in: limitsDefaults) == [])
    check(ComposerModelSelection.catalogEfforts(for: "unsaid", in: levelsAccount, in: limitsDefaults) == [.off, .low, .medium, .high])

    let preferredEffort = ComposerModelPreferences.effort
    ComposerModelPreferences.effort = nil
    check(ComposerModelSelection.selection(of: "wide", in: levelsAccount, in: limitsDefaults).effort == .medium)
    ComposerModelPreferences.effort = preferredEffort

    // Levels read live from a sign-in win over the bundled ones, also for a model already chosen.
    let gateAccount = AgentAccount(provider: .workBuddyAI, method: .browser, signedIn: true, models: ["deep-model", "glm-5.3"], reasoningEfforts: ["glm-5.3": [.low, .high, .max]])
    let chosen = ComposerModelSelection.selection(of: "deep-model", in: gateAccount, in: limitsDefaults)
    check(chosen.supportedEfforts == [] && LiveModelLevels.needsReading(for: .workBuddyAI, in: limitsDefaults) && !LiveModelLevels.needsReading(for: .openAI, in: limitsDefaults))
    LiveModelLevels.save(["deep-model": [.off, .high], "glm-5.3": []], for: .workBuddyAI, in: limitsDefaults)
    check(notifications == 3 && !LiveModelLevels.needsReading(for: .workBuddyAI, in: limitsDefaults))
    LiveModelLevels.save(["deep-model": [.off, .high], "glm-5.3": []], for: .workBuddyAI, in: limitsDefaults)
    check(notifications == 3)
    let refreshed = ComposerModelSelection.selection(of: "deep-model", in: gateAccount, in: limitsDefaults)
    check(refreshed != chosen && refreshed.supportedEfforts == [.off, .high])
    check(ComposerModelSelection.selection(of: "glm-5.3", in: gateAccount, in: limitsDefaults).supportedEfforts == [])
    LiveModelLevels.remove(forName: AgentProvider.workBuddyAI.rawValue, in: limitsDefaults)
    check(ComposerModelSelection.selection(of: "deep-model", in: gateAccount, in: limitsDefaults) == chosen)

    ModelLimitsStore.save(AgentModelLimits(images: false), for: .deepSeek, model: "deepseek-flash", in: limitsDefaults)
    check(ModelLimitsStore.limits(for: .deepSeek, model: "deepseek-flash", in: limitsDefaults) == AgentModelLimits(images: false))
    ModelLimitsStore.remove(forName: AgentProvider.deepSeek.rawValue, in: limitsDefaults)
    notifications = 2

    ModelLimitsStore.save(AgentModelLimits(), for: .openAICompatible, model: "my-reasoner", in: limitsDefaults)
    check(ModelLimitsStore.limits(for: .openAICompatible, model: "my-reasoner", in: limitsDefaults) == nil)
    check(notifications == 3)
    ModelLimitsStore.remove(forName: AgentProvider.openAI.rawValue, in: limitsDefaults)
    check(ModelLimitsStore.limits(for: .openAI, model: "gpt-5.4", in: limitsDefaults) == nil)
    check(notifications == 4)
    print("ok: completed builds, star prompt, sign-in elsewhere, web address, linked package and retired-provider cleanup")
}
