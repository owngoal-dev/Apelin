import ApelinCore
import Foundation

// MARK: - Journal

func runJournalTests() async throws {
    try await withScratch("apelin-journal") { scratch in
        let fm = FileManager.default
        let dogFiles = [
            ("Dog_2026-10-20_10-00-00_AAAAAAAA.log", "a"), ("Dog_2026-10-22_09-30-00_BBBBBBBB.log", "bbb"),
            ("Dog_2026-10-21_23-59-59_CCCCCCCC.log", "cc"), ("Dog_undated.log", "dddd"),
            ("notes.txt", "not a journal"), ("Dog_2026-10-23_00-00-00_DDDDDDDD.txt", "not a journal either"),
        ]
        try dogFiles.forEach { try scratch.write($0.0, $0.1) }
        try fm.createSymbolicLink(at: scratch.url("Dog_2026-10-24_00-00-00_EEEEEEEE.log"), withDestinationURL: scratch.url("Dog_2026-10-20_10-00-00_AAAAAAAA.log"))
        try fm.createDirectory(at: scratch.url("Dog_2026-10-25_00-00-00_FFFFFFFF.log"), withIntermediateDirectories: false)

        let files = JournalFiles.list(in: scratch.root)
        let newest = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: files[0].started ?? .distantPast)
        require(files.map(\.name) == ["Dog_2026-10-22_09-30-00_BBBBBBBB.log", "Dog_2026-10-21_23-59-59_CCCCCCCC.log", "Dog_2026-10-20_10-00-00_AAAAAAAA.log", "Dog_undated.log"] && files.map(\.size) == [3, 2, 1, 4])
        require((newest.year, newest.month, newest.day, newest.hour, newest.minute, newest.second) == (2026, 10, 22, 9, 30, 0))
        require(files[3].started == nil && JournalFiles.started(fromName: "Dog_2026-13-40_99-99-99_AAAAAAAA.log") == nil && JournalFiles.list(in: scratch.url("missing")).isEmpty)

        let agent = scratch.url("Agent"), older = "0B1A2C3D-0000-4000-8000-000000000001", newer = "0B1A2C3D-0000-4000-8000-000000000002"
        try [("\(older).log", "old"), ("\(newer).old.log", "rotated"), ("\(newer).log", "new"), ("notes.log", "not a session")].forEach { try scratch.write("Agent/\($0.0)", $0.1) }
        try fm.createSymbolicLink(at: scratch.url("Agent/0B1A2C3D-0000-4000-8000-000000000003.log"), withDestinationURL: scratch.url("Agent/\(older).log"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: scratch.url("Agent/\(older).log").path)

        let conversations = JournalFiles.conversations(in: agent)
        require(conversations.map(\.sessionID) == [newer, older] && conversations[0].previous?.lastPathComponent == newer + ".old.log" && conversations[1].previous == nil)
        require(conversations[0].shareName == "apelin-agent-\(newer).log" && files[0].shareName == "apelin-2026-10-22_09-30-00_BBBBBBBB.log")

        try scratch.write("Agent/\(older).old.log", "rotated since")
        require(conversations[1].previous?.lastPathComponent == older + ".old.log")
        JournalFiles.removeConversation(older, in: agent)
        JournalFiles.removeConversation("notes", in: agent)
        require(!fm.fileExists(atPath: scratch.url("Agent/\(older).log").path) && !fm.fileExists(atPath: scratch.url("Agent/\(older).old.log").path)
            && fm.fileExists(atPath: scratch.url("Agent/notes.log").path) && JournalFiles.conversations(in: agent).map(\.sessionID) == [newer])

        let session = DiagnosticJournal(folder: agent, name: "0B1A2C3D-0000-4000-8000-000000000004")
        session.write("Session", "Opened session=4", level: .info)
        session.write("Tool", "Started call=call_1 tool=shell_run session=4 at=10:00:00.000 arguments={}", level: .info)
        session.write("Tool", "Ended call=call_1 status=failed result=line one\n[Fake]\n* |critical| 2026-01-01_00-00-00| fake", level: .warning)
        session.write("Compaction", "Failed trigger=requested status=400", level: .error)
        let entries = JournalLines.parse(session.contents())
        require(entries.count == 4 && entries.map(\.category) == ["Session", "Tool", "Tool", "Compaction"] && entries.map(\.level) == [.info, .info, .warning, .error])
        require(entries[2].message == #"Ended call=call_1 status=failed result=line one\n[Fake]\n* |critical| 2026-01-01_00-00-00| fake"#)
        require(entries.allSatisfy { JournalFiles.started(fromName: "Dog_\($0.timestamp)_AAAAAAAA.log") != nil } && entries[3].fullText.hasPrefix("[Compaction] * |error| "))

        let written = DiagnosticJournal(folder: agent, name: "0B1A2C3D-0000-4000-8000-000000000005", rotationBytes: 4096)
        (0 ..< 200).forEach { written.write("Tool", "line \($0)") }
        let rotated = JournalLines.parse(written.contents())
        let numbers = rotated.compactMap { Int($0.message.dropFirst("line ".count)) }
        require(rotated.allSatisfy { $0.category == "Tool" && $0.level == .info } && rotated.last?.message == "line 199" && !numbers.isEmpty && numbers == Array(numbers[0] ... 199))
    }
    print("ok: Journal")
}

// MARK: - SkillFolder

func runSkillFolderTests() async throws {
    try await withScratch("apelin-skill-folder") { scratch in
        let fm = FileManager.default, folder = SkillFolder(root: scratch.url("skills"))
        try [
            ("secret.txt", "outside"), ("in/release-notes/SKILL.md", "---\nname: release-notes\ndescription: Notes.\n---\nSymptom first."),
            ("in/release-notes/templates/short.md", "# Short"), ("in/release-notes/.git/config", "[core]"),
            ("in/lint.md", "---\nname: lint\ndescription: Lint.\n---\nRun it."), ("in/empty/readme.txt", "no skill"),
            ("in/notes.txt", "plain"), ("in/bare/SKILL.md", "---\nname: bare\ndescription: Bare.\n---\nx"),
            ("in/hollow/SKILL.md", "---\n---\nNothing."), ("in/hollow/notes.md", "# Notes"), ("in/hollow.md", "---\r\n---\r\n"),
            ("in/fenced.md", "----\n---\nfour dashes"), ("in/huge/SKILL.md", "---\nname: huge\ndescription: Huge.\n---\nx"),
        ].forEach { try scratch.write($0.0, $0.1) }
        try fm.createSymbolicLink(at: scratch.url("in/release-notes/leak.txt"), withDestinationURL: scratch.url("secret.txt"))
        try Data(count: SkillFolder.maximumBytes + 1).write(to: scratch.url("in/huge/blob.bin"))

        let notes = try folder.add(scratch.url("in/release-notes"), replacing: false)
        let copied = folder.root.appendingPathComponent(notes)
        require(notes == "release-notes" && scratch.visible(copied) == ["SKILL.md", "templates"] && !fm.fileExists(atPath: copied.appendingPathComponent(".git").path))
        require(scratch.read(copied.appendingPathComponent("templates/short.md")) == "# Short" && scratch.visible(folder.root) == ["release-notes"])

        try scratch.write("in/release-notes/SKILL.md", "---\nname: release-notes\ndescription: Notes.\n---\nSymptom second.")
        await expect(SkillFolder.Failure.exists("release-notes")) { try folder.add(scratch.url("in/release-notes"), replacing: false) }
        require(scratch.read(copied.appendingPathComponent("SKILL.md"))?.contains("first") == true)
        try folder.add(scratch.url("in/release-notes"), replacing: true)
        require(scratch.read(copied.appendingPathComponent("SKILL.md"))?.contains("second") == true && scratch.visible(folder.root) == ["release-notes"])

        try require(folder.add(scratch.url("in/lint.md"), replacing: false) == "lint" && scratch.read(folder.root.appendingPathComponent("lint/SKILL.md"))?.contains("Run it.") == true)

        for (path, failure): (String, SkillFolder.Failure) in [
            ("in/empty", .notASkill), ("in/notes.txt", .notASkill), ("in/bare/SKILL.md", .notASkill),
            ("in/hollow", .emptyFrontmatter), ("in/hollow.md", .emptyFrontmatter), ("in/huge", .tooLarge),
        ] {
            await expect(failure) { try folder.add(scratch.url(path), replacing: false) }
        }
        require(scratch.visible(folder.root) == ["lint", "release-notes"]
            && !SkillManifest.stopsKwwkLoader("----\n---\nx") && !SkillManifest.stopsKwwkLoader("---\n\n---\nx") && SkillManifest.stopsKwwkLoader("\u{FEFF}---\r---"))
        try require(folder.add(scratch.url("in/fenced.md"), replacing: false) == "fenced")
        try folder.remove("fenced")

        try fm.createSymbolicLink(at: folder.root.appendingPathComponent("outside"), withDestinationURL: scratch.root)
        for bad in ["outside/secret.txt", "../secret.txt", "missing"] {
            await expect(SkillFolder.Failure.invalidLocation) { try folder.remove(bad) }
        }
        try folder.remove("outside"); require(fm.fileExists(atPath: scratch.url("secret.txt").path))
        try folder.remove("lint"); require(scratch.visible(folder.root) == ["release-notes"])

        var checked: [String] = []
        let written = try folder.write("---\nname: triage\ndescription: Crashes.\n---\n\nRead the report.\n", named: "triage", replacing: false) {
            checked.append($0.lastPathComponent)
            require(scratch.read($0.appendingPathComponent("SKILL.md"))?.hasSuffix("Read the report.\n") == true)
        }
        require(written == "triage" && checked == ["triage"] && scratch.read(folder.root.appendingPathComponent("triage/SKILL.md"))?.contains("name: triage") == true)
        await expect(SkillFolder.Failure.exists("triage")) { try folder.write("x", named: "triage", replacing: false) }
        struct Refused: Error, Equatable {}
        await expect(Refused()) { try folder.write("bad", named: "triage", replacing: true) { _ in throw Refused() } }
        require(scratch.read(folder.root.appendingPathComponent("triage/SKILL.md"))?.contains("Read the report.") == true)
        try folder.write("---\nname: triage\ndescription: Crashes.\n---\n\nSymbolicate first.\n", named: "triage", replacing: true)
        require(scratch.read(folder.root.appendingPathComponent("triage/SKILL.md"))?.contains("Symbolicate first.") == true)
        for bad in ["../escape", ".hidden"] {
            await expect(SkillFolder.Failure.invalidLocation) { try folder.write("x", named: bad, replacing: false) }
        }
        require(scratch.visible(folder.root) == ["release-notes", "triage"] && ((try? fm.contentsOfDirectory(atPath: folder.root.path)) ?? []).filter { $0.hasPrefix(".") }.isEmpty)
    }
    print("ok: SkillFolder")
}

// MARK: - ApelinLink, RepositoryImportPlan & ChatWidgetSnapshot

func runApelinLinkTests() throws {
    let link: (String) -> ApelinLink? = { URL(string: $0).flatMap(ApelinLink.init(url:)) }
    let session = "3F2504E0-4F89-11D3-9A0C-0305E82C3301", repo = "https://github.com/owner/repo", escRepo = "https%3A%2F%2Fgithub.com%2Fowner%2Frepo"

    require([
        ("apelin://conversation/\(session)", .conversation(session)), ("APELIN://Conversation/\(session)/", .conversation(session)),
        ("apelin:conversation/\(session)", .conversation(session)), ("apelin://conversation/\(session)?from=widget#top", .conversation(session)),
        ("apelin://project/I3%20Chain%20Tweak", .project("I3 Chain Tweak")), ("apelin://project/\(session)", .project(session)),
        ("apelin://chat?prompt=Hello%20there", .chat(prompt: "Hello there")), ("apelin://Chat/?prompt=a%26b%3Dc%2B%0Anext", .chat(prompt: "a&b=c+\nnext")),
        ("apelin://chat?prompt=%E7%9B%B8%E6%9C%BA&other=1", .chat(prompt: "相机")), ("apelin://chat", .chat(prompt: "")),
        ("apelin://", .app), ("apelin:", .app),
        ("apelin://import?url=\(escRepo)", .importRepository(url: repo, branch: nil)), ("apelin://import?url=\(repo)", .importRepository(url: repo, branch: nil)),
        ("apelin://Import/?url=\(escRepo)&branch=release%2F1.0", .importRepository(url: repo, branch: "release/1.0")),
        ("apelin:import?url=\(escRepo)&branch=", .importRepository(url: repo, branch: nil)),
        ("apelin://import?prompt=Run%20it&url=\(escRepo)&token=x&command=rm", .importRepository(url: repo, branch: nil)),
    ].allSatisfy { (input: String, expected: ApelinLink) in link(input) == expected })

    require([
        "apelin://conversation", "apelin://conversation/", "apelin://project", "apelin://conversation/a/b", "apelin://settings/x",
        "apelin://chat/\(session)", "apelin://import/x?url=\(escRepo)", "apelin://conversation/..", "apelin://project/.",
        "apelin://conversation/a%00b", "apelin://conversation/a%2Fb", "apelin://project/" + String(repeating: "x", count: 256),
        "apelin://chat?prompt=a%00b", "apelin://chat?prompt=a%1Bb", "apelin://chat/x?prompt=a",
        "apelin://chat?prompt=" + String(repeating: "x", count: ApelinLink.maximumPromptLength + 1),
    ].allSatisfy { link($0) == .unknown })
    require(["https://example.com/conversation/x", "file:///tmp/a.apeproj", "ighostvt://new"].allSatisfy { link($0) == nil })

    require([
        (.conversation(session), "apelin://conversation/\(session)"), (.project("I3 Chain Tweak"), "apelin://project/I3%20Chain%20Tweak"),
        (.app, "apelin://"), (.chat(prompt: "Fix the build"), "apelin://chat?prompt=Fix%20the%20build"),
        (.chat(prompt: ""), "apelin://chat"), (.importRepository(url: repo, branch: nil), "apelin://import?url=https://github.com/owner/repo"),
    ].allSatisfy { (value: ApelinLink, expected: String) in value.url.absoluteString == expected } && ApelinLink(url: ApelinLink.invalidImport.url) == .invalidImport)
    require(["a&b=c+d", "line one\nline two\ttab", "100% 相机 #tag ?q", ""].allSatisfy { ApelinLink(url: ApelinLink.chat(prompt: $0).url) == .chat(prompt: $0) })
    require(["I3 Chain Tweak", "相机翻译", "a?b#c;d", "100% done", session].allSatisfy {
        ApelinLink(url: ApelinLink.conversation($0).url) == .conversation($0) && ApelinLink(url: ApelinLink.project($0).url) == .project($0)
    })

    require([
        "https://gitlab.example.com:8443/group/sub/project.git", "https://GitHub.com/Owner/Repo/",
        "https://github.com/owner/%E7%9B%B8%E6%9C%BA", "https://host.example/@scope/name", "https://codeberg.org./owner/repo",
    ].allSatisfy { address in let v = ApelinLink.importRepository(url: address, branch: "main"); return ApelinLink.isRepositoryAddress(address) && ApelinLink(url: v.url) == v })

    require([
        "http://github.com/o/r", "HTTPS://github.com/o/r", "ssh://git@github.com/o/r", "git@github.com:o/r.git", "file:///var/mobile/r",
        "https://user@github.com/o/r", "https://:token@github.com/o/r", "https://github.com/o/r?t=x", "https://github.com/o/r#r",
        "https://github.com", "https://github.com/", "https:///o/r", "https:/github.com/o/r", "https://github.com/o/../r", "https://github.com/./r",
        "https://github.com/o/r%0Aevil", "https://github.com/o/r%00", "https://github.com/o/%E2%80%AEr", "https://github.com/o/r e",
        "https://github.com/o/r\n", "https://github.com/o/相机", "https://github.com/o/r%", "https://github.com/o/r%G1",
        "https://github.com/o\\r", "https://github.com/" + String(repeating: "a", count: ApelinLink.maximumAddressLength), "",
        "https://[::1]/r", "https://[fe80::1%25en0]/r", "https://127.0.0.1/r", "https://0x7f.1/r", "https://2130706433/r",
        "https://localhost/r", "https://gitea/r", "https://nas.local/r", "https://git.home.arpa/r", "https://git.internal/r",
        "https://github.com%40evil.com/x", "https://git%68ub.com/o/r",
        "https://github.com:99999/o/r", "https://github.com:0/o/r", "https://github.com:/o/r", "https://-github.com/o/r",
    ].allSatisfy { !ApelinLink.isRepositoryAddress($0) })

    require(["main", "release/1.0", "feature/new-ui", "v2", "用户/分支", "a.b", "x@y", "@x"].allSatisfy(ApelinLink.isBranchName))
    require([
        "", "a..b", "-x", "x.lock", "a/b.lock/c", "@{u}", "@", "HEAD", "/a", "a/", "a//b", "a.", ".hidden", "a/.b", "a b",
        "a~1", "a^", "a:b", "a?", "a*", "a[b", "a\\b", "a\u{7F}", "a\u{0}b", "a\u{202E}b", "a\u{200B}b", "a\u{00A0}b", "a\nb",
        String(repeating: "b", count: ApelinLink.maximumBranchLength + 1), "\u{3164}", "\u{2800}", "\u{115F}", "\u{FFA0}", "a\u{FFFE}", "a\u{2060}b", "a\u{E000}",
    ].allSatisfy { !ApelinLink.isBranchName($0) })

    require([
        "apelin://import", "apelin://import?branch=main", "apelin://import?url=", "apelin://import?URL=\(escRepo)",
        "apelin://import?url=http%3A%2F%2Fgithub.com%2Fo%2Fr", "apelin://import?url=javascript%3Aalert(1)",
        "apelin://import?url=https%3A%2F%2Fu%3At%40github.com%2Fo%2Fr", "apelin://import?url=https%3A%2F%2Fgithub.com%2Fo%2Fr%3Ft%3Dx",
        "apelin://import?url=\(escRepo)&branch=a..b", "apelin://import?url=\(escRepo)&url=https%3A%2F%2Fevil.example%2Fr",
        "apelin://import?url=\(escRepo)&branch=main&branch=evil", "apelin://import?url=\(escRepo)%0A",
        "apelin://import?url=\(escRepo)&branch=%FF", "apelin://import?url=https%3A%2F%2Fgithub.com%2Fo%2Fr%FF",
    ].allSatisfy { link($0) == .invalidImport })

    typealias Plan = RepositoryImportPlan
    require([
        ("https://github.com/o/repo.git", [], "repo"), ("https://github.com/o/repo/", [], "repo"), ("https://github.com/o/.dotfiles", [], "dotfiles"),
        ("https://example.com/owner/.git", [], "owner"), ("https://github.com/o/%E7%9B%B8%E6%9C%BA", [], "相机"), (repo, ["Repo", "repo 2"], "repo 3"),
    ].allSatisfy { Plan.suggestedName(for: $0.0, taken: $0.1) == $0.2 }
        && Plan.suggestedName(for: "https://host/" + String(repeating: "x", count: 300), taken: []).utf8.count == Plan.maximumSuggestionLength)
    require([repo, "https://GitHub.com/Owner/Repo.git", "https://github.com/owner/repo/", "https://github.com:443/owner/repo", "https://token@github.com/owner/repo.git", "http://github.com/owner/repo"]
        .allSatisfy { Plan.comparable($0) == "github.com/owner/repo" })
    require(["https://github.com/owner/repo2", "https://gitlab.com/owner/repo", "https://github.com:8443/owner/repo"].allSatisfy { Plan.comparable($0) != Plan.comparable(repo) } && Plan.comparable("not a url") == nil)

    let cfg = "[core]\n\trepositoryformatversion = 0\n[remote \"upstream\"]\n\turl = https://github.com/other/repo\n[remote \"origin\"]\n\turl = https://github.com/owner/repo.git\n[branch \"main\"]\n\tremote = origin\n"
    require([
        (cfg, "https://github.com/owner/repo.git"), ("[Remote \"origin\"]\n  URL = \"https://x/y\"\n", "https://x/y"),
        ("[remote \"Origin\"]\nurl = https://x/y\n", nil), ("[remote \"origin\"]\nfetch = x\n[core]\nurl = https://x/y\n", nil),
    ].allSatisfy { Plan.origin(inGitConfig: $0.0) == $0.1 })

    let req = Plan.Request(address: repo, branch: nil)
    require([
        (nil, .start), (Plan.Request(address: "https://GitHub.com/owner/repo.git", branch: nil), .showCurrent),
        (.init(address: repo, branch: "dev"), .busy), (.init(address: "https://github.com/owner/other", branch: nil), .busy),
    ].allSatisfy { (cur: Plan.Request?, expected: Plan.Arrival) in Plan.arrival(of: req, current: cur) == expected })

    typealias Chat = ChatWidgetSnapshot.Chat
    let now = Date()
    let chat: (String, Chat.Status, TimeInterval) -> (chat: Chat, updated: Date) = { id, status, age in
        (Chat(id: id, title: id, project: nil, status: status, approvalTool: status == .waiting ? "apelin_package_install" : nil), now.addingTimeInterval(-age))
    }
    let snap = ChatWidgetSnapshot(chats: [chat("old-done", .done, 500), chat("working-old", .working, 300), chat("failed", .failed, 10), chat("waiting", .waiting, 400), chat("working-new", .working, 20), chat("new-done", .done, 1)])
    require(snap.chats.map(\.id) == ["waiting", "working-new", "working-old", "new-done", "failed", "old-done"] && snap.totalCount == 6 && snap.workingCount == 2 && snap.waitingCount == 1 && snap.mostUrgent?.id == "waiting")
    require(snap.inProgress.chats.map(\.id) == ["waiting", "working-new", "working-old"] && snap.inProgress.totalCount == 3)
    require(ChatWidgetSnapshot(chats: [chat("a", .done, 1)]).inProgress.totalCount == 0 && ChatWidgetSnapshot(chats: [chat("w", .working, 9), chat("v", .working, 1)]).inProgress.mostUrgent?.id == "v")

    let many = ChatWidgetSnapshot(chats: (0 ..< 20).map { chat("c\($0)", .done, TimeInterval($0)) })
    let busy = ChatWidgetSnapshot(chats: (0 ..< 9).map { chat("w\($0)", .working, TimeInterval($0)) }).inProgress
    let encoded = try JSONEncoder().encode(busy)
    require(many.chats.count == ChatWidgetSnapshot.listLimit && many.totalCount == 20 && busy.chats.count == ChatWidgetSnapshot.activityLimit && busy.totalCount == 9)
    try require(encoded.count < 4096 && JSONDecoder().decode(ChatWidgetSnapshot.self, from: encoded) == busy)
    print("ok: ApelinLink")
}
