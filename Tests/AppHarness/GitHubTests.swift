import ApelinCore
import Foundation

// MARK: - GitHubDeviceFlow

func runGitHubDeviceFlowTests() async throws {
    let codeAnswer = #"{"device_code":"3584d83530557fdd1f46af8289938c8ef79f9dc5","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#
    let github = FakeGitHub([
        (200, codeAnswer),
        (200, #"{"error":"authorization_pending","error_description":"The authorization request is still pending."}"#),
        (200, #"{"error":"slow_down","interval":10}"#),
        (200, #"{"access_token":"gho_example_not_a_token","token_type":"bearer","scope":"repo,workflow"}"#),
        (200, #"{"login":"octocat","id":1}"#),
    ])
    let code = try await github.flow.requestCode()
    require(code.userCode == "WDJB-MJHT" && code.interval == 5 && code.expiresIn == 900 && code.verificationURL.absoluteString == "https://github.com/login/device")
    require(github.requests[0].url == GitHubDeviceFlow.codeURL && github.requests[0].httpMethod == "POST" && github.requests[0].value(forHTTPHeaderField: "Accept") == "application/json")
    require(github.form(0) == ["client_id": "178c6fc778ccc68e1d6a", "scope": "repo workflow"])

    let token = try await github.flow.token(for: code)
    require(token == "gho_example_not_a_token" && github.waits == [6, 6, 14]
        && github.form(1) == ["client_id": "178c6fc778ccc68e1d6a", "device_code": "3584d83530557fdd1f46af8289938c8ef79f9dc5", "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
    try await require(github.flow.login(token: token) == "octocat")
    require(github.requests[4].url == GitHubDeviceFlow.userURL && github.requests[4].httpMethod == "GET" && github.requests[4].value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")

    let slower = FakeGitHub([(200, #"{"error":"slow_down"}"#), (200, #"{"access_token":"t"}"#)])
    _ = try await slower.flow.token(for: code); require(slower.waits == [6, 14])

    let brief = GitHubDeviceFlow.Code(userCode: "A", verificationURL: code.verificationURL, deviceCode: "d", expiresIn: 13, interval: 5)
    let pending = FakeGitHub(Array(repeating: (200, #"{"error":"authorization_pending"}"#), count: 3))
    await expect(GitHubDeviceFlow.Failure.expired) { _ = try await pending.flow.token(for: brief) }
    require(pending.waits == [6, 6])

    for (body, failure): (String, GitHubDeviceFlow.Failure) in [
        (#"{"error":"access_denied"}"#, .denied), (#"{"error":"expired_token"}"#, .expired), (#"{"error":"incorrect_device_code"}"#, .refused("incorrect_device_code")),
    ] {
        await expect(failure) { _ = try await FakeGitHub([(200, body)]).flow.token(for: code) }
    }

    for (status, body, failure): (Int, String, GitHubDeviceFlow.Failure) in [
        (200, #"{"error":"device_flow_disabled","error_description":"The client is not enabled for device flow."}"#, .refused("The client is not enabled for device flow.")),
        (200, #"{"user_code":"A"}"#, .unreadable), (200, codeAnswer.replacingOccurrences(of: "https://", with: "http://"), .unreadable), (502, "<html>Bad gateway</html>", .refused("HTTP 502")),
    ] {
        await expect(failure) { _ = try await FakeGitHub([(status, body)]).flow.requestCode() }
    }
    await expect(GitHubDeviceFlow.Failure.refused("Bad credentials")) { _ = try await FakeGitHub([(401, #"{"message":"Bad credentials"}"#)]).flow.login(token: "t") }
    require(GitHubDeviceFlow.formBody(["b": "a b&c=d", "a": "é"]) == "a=%C3%A9&b=a%20b%26c%3Dd")
    print("ok: GitHubDeviceFlow")
}

// MARK: - GitHubSkills

private actor WrittenPaths {
    var items: [String] = []
    func append(_ path: String) {
        items.append(path)
    }
}

func runGitHubSkillsTests() async throws {
    let link = GitHubSkillLink.parse
    let skill: (String, String, String) -> String = { "---\nname: \($0)\ndescription: \($1)\n\($2)---\n\n# \($0)\n\nThe instructions.\n" }
    let dirEntry: (String) -> [String: Any] = { ["path": $0, "mode": "040000", "type": "tree", "sha": String(repeating: "d", count: 40)] }
    let blobEntry: (String, Data, String) -> [String: Any] = { ["path": $0, "mode": $2, "type": "blob", "sha": GitHubSkillScanner.blobID(of: $1), "size": $1.count] }
    let treeEntry: (String, GitHubTreeEntry.Kind, Int) -> GitHubTreeEntry = { GitHubTreeEntry(path: $0, kind: $1, sha: "0", size: $2) }

    // Links
    let expectedRepo = GitHubSkillLink(owner: "mattpocock", repository: "skills", target: .repository, words: [], namespace: nil)
    require([
        "https://github.com/mattpocock/skills", "  https://github.com/mattpocock/skills/\n", "https://github.com/mattpocock/skills.git",
        "https://www.github.com/mattpocock/skills", "HTTPS://GitHub.com/mattpocock/skills", "https://github.com/mattpocock/skills?tab=readme-ov-file#readme",
    ].allSatisfy { link($0) == expectedRepo })

    require([
        ("https://github.com/mattpocock/skills/tree/matt/commands-and-skills/skills", .folder, ["matt", "commands-and-skills", "skills"], nil),
        ("https://github.com/o/r/tree/main", .folder, ["main"], nil), ("https://github.com/o/r/tree/f%C3%A9ature/docs", .folder, ["féature", "docs"], nil),
        ("https://github.com/o/r/blob/main/skills/tdd/SKILL.md?plain=1#L4", .skillFile, ["main", "skills", "tdd", "SKILL.md"], nil),
        ("https://raw.githubusercontent.com/o/r/refs/heads/feature/x/tdd/SKILL.md", .skillFile, ["feature", "x", "tdd", "SKILL.md"], .heads),
        ("https://raw.githubusercontent.com/o/r/v1.2/SKILL.md", .skillFile, ["v1.2", "SKILL.md"], nil),
    ].allSatisfy { (url: String, target: GitHubSkillLink.Target, words: [String], ns: GitHubSkillLink.Namespace?) in
        let p = link(url); return p?.target == target && p?.words == words && p?.namespace == ns
    })
    require([
        "http://github.com/o/r", "https://gist.github.com/o/r", "https://github.com/o", "https://github.com", "https://github.com/o/r/issues",
        "https://github.com/o/r/tree", "https://github.com/o/r/blob/main/README.md", "https://github.com/o/r/blob/SKILL.md",
        "https://user@github.com/o/r", "https://github.com:8443/o/r", "https://github.com/-o/r", "https://github.com/o/..",
        "https://github.com/o//r", "https://github.com/o/r/tree/a%2Fb", "https://raw.githubusercontent.com/o/r/main/README.md",
        "https://raw.githubusercontent.com/o/r/SKILL.md", "https://github.com/o/r/tree/main/a b", "github.com/o/r",
        "ftp://github.com/o/r", "", "https://github.com/o/r/tree/main/%2E%2E/x", "https://example.com/o/r",
    ].allSatisfy { link($0) == nil })

    // Repository scan, candidate problems, selection & import
    let commit = String(repeating: "a", count: 40), rootTree = String(repeating: "b", count: 40), skillsTree = String(repeating: "c", count: 40)
    var files: [String: String] = [:]
    let fileEntry: (String, String, String) -> [String: Any] = { files[$0] = $1; return blobEntry($0, Data($1.utf8), $2) }
    let skillDir: (String, String) -> [[String: Any]] = { [dirEntry($0), fileEntry("\($0)/SKILL.md", $1, "100644")] }

    let tree: [[String: Any]] = [
        dirEntry("skills"), fileEntry("skills/README.md", "# Skills", "100644"),
        fileEntry("skills/tdd/mocking.md", "# Mocking", "100644"), dirEntry("skills/tdd/agents"), fileEntry("skills/tdd/agents/openai.yaml", "name: tdd", "100644"),
        dirEntry("skills/tdd/scripts"), fileEntry("skills/tdd/scripts/run.sh", "#!/bin/sh\necho never\n", "100755"),
        fileEntry("skills/tdd/.DS_Store", "junk", "100644"), dirEntry("skills/tdd/.github"), fileEntry("skills/tdd/.github/workflow.yml", "on: push", "100644"),
        ["path": "skills/tdd/latest.md", "mode": "120000", "type": "blob", "sha": String(repeating: "e", count: 40), "size": 9],
        ["path": "skills/tdd/vendor", "mode": "160000", "type": "commit", "sha": String(repeating: "f", count: 40)],
        dirEntry("skills/.claude"), dirEntry("skills/.claude/skills"), dirEntry("skills/linked"),
        ["path": "skills/linked/SKILL.md", "mode": "120000", "type": "blob", "sha": String(repeating: "e", count: 40), "size": 12],
    ] + skillDir("skills/tdd", skill("tdd", "Test-driven development.", ""))
        + skillDir("skills/ask", skill("ask-matt", "A router.", "disable-model-invocation: true\n"))
        + skillDir("skills/Bad_Name", "---\ndescription: Named for its folder.\n---\nBody")
        + skillDir("skills/folded", "---\nname: folded\ndescription: >\n  Written over\n  several lines.\n---\nBody")
        + skillDir("skills/icli", skill("apelin-icli", "Shadows a built-in.", ""))
        + skillDir("skills/empty", "---\n---\nNo frontmatter at all.")
        + skillDir("skills/long", skill("long", String(repeating: "x", count: 1025), ""))
        + skillDir("skills/tdd-copy", skill("tdd", "The same name, elsewhere.", ""))
        + skillDir("skills/.claude/skills/hidden-one", skill("hidden-one", "Found under a hidden folder.", ""))
    let skillsListing: [[String: Any]] = tree.filter { ($0["path"] as! String).hasPrefix("skills/") }.map {
        var e = $0; e["path"] = String((e["path"] as! String).dropFirst("skills/".count)); return e
    }

    let github = FakeGitHub()
    let api = "https://api.github.com/repos/mattpocock/skills", rawBase = "https://raw.githubusercontent.com/mattpocock/skills/\(commit)/"
    github.answer("\(api)/git/matching-refs/heads/main", [["ref": "refs/heads/main"], ["ref": "refs/heads/main-old"]])
    github.answer("\(api)/commits/heads/main?per_page=1", ["sha": commit, "commit": ["tree": ["sha": rootTree]]])
    github.answer("\(api)/contents?ref=\(commit)", [["name": "skills", "type": "dir", "sha": skillsTree], ["name": "README.md", "type": "file", "sha": commit]])
    github.answer("\(api)/git/trees/\(skillsTree)?recursive=1", ["sha": skillsTree, "truncated": false, "tree": skillsListing])
    files.forEach { github.answer(rawBase + $0.key, $0.value) }

    let scan = try await github.scanner.scan(link("https://github.com/mattpocock/skills/tree/main/skills")!, builtInNames: ["apelin-icli", "apelin-git-workflow"])
    let byFolder = Dictionary(uniqueKeysWithValues: scan.candidates.map { ($0.folder, $0) })
    let tdd = byFolder["tdd"]!
    require(scan.place == GitHubSkillPlace(owner: "mattpocock", repository: "skills", ref: "main", commit: commit, path: "skills", single: false) && scan.omitted == 0
        && github.api == ["\(api)/git/matching-refs/heads/main", "\(api)/commits/heads/main?per_page=1", "\(api)/contents?ref=\(commit)", "\(api)/git/trees/\(skillsTree)?recursive=1"]
        && scan.candidates.map(\.folder) == [".claude/skills/hidden-one", "Bad_Name", "ask", "empty", "folded", "icli", "linked", "long", "tdd-copy", "tdd"])
    require(tdd.problem == nil && tdd.name == "tdd" && tdd.description == "Test-driven development." && tdd.instructions.hasPrefix("---\nname: tdd")
        && tdd.files.map(\.path) == ["SKILL.md", "agents/openai.yaml", "mocking.md", "scripts/run.sh"] && tdd.folders == ["agents", "scripts"] && tdd.leftBehind == [".DS_Store", ".github", "latest.md", "vendor"])
    require([
        ("ask", .userInvokedOnly, "ask-matt"), ("Bad_Name", .invalidName, "Bad_Name"), ("folded", .noDescription, nil), ("empty", .noDescription, nil),
        ("long", .longDescription, nil), ("icli", .builtIn, nil), ("linked", .notText, nil), ("tdd-copy", nil, "tdd"), (".claude/skills/hidden-one", nil, nil),
    ].allSatisfy { (folder: String, problem: GitHubSkillCandidate.Problem?, name: String?) in
        byFolder[folder]?.problem == problem && (name == nil || byFolder[folder]?.name == name)
    } && !github.asked.contains(rawBase + "skills/linked/SKILL.md"))

    var sel = GitHubSkillImportPlan.initialSelection(of: scan.candidates)
    require(sel.isEmpty)
    sel = GitHubSkillImportPlan.toggling("tdd-copy", in: GitHubSkillImportPlan.toggling("tdd", in: sel, candidates: scan.candidates), candidates: scan.candidates)
    require(sel == ["tdd-copy"] && GitHubSkillImportPlan.toggling("ask", in: sel, candidates: scan.candidates) == sel
        && GitHubSkillImportPlan.toggling("tdd-copy", in: sel, candidates: scan.candidates).isEmpty && GitHubSkillImportPlan.all(of: scan.candidates) == [".claude/skills/hidden-one", "tdd-copy"])

    try await withScratch("apelin-github-skills") { scratch in
        let staged = scratch.url("staging/tdd"), written = WrittenPaths()
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await github.scanner.download(tdd, from: scan.place, into: staged) { await written.append($0) }
        let skillsFolder = SkillFolder(root: scratch.url("skills"))
        let loc = try skillsFolder.add(staged, replacing: false), landed = skillsFolder.root.appendingPathComponent(loc)
        let mode = try FileManager.default.attributesOfItem(atPath: landed.appendingPathComponent("scripts/run.sh").path)[.posixPermissions] as! NSNumber
        await require(written.items.sorted() == tdd.files.map(\.path) && loc == "tdd" && mode.intValue & 0o111 == 0
            && scratch.read(landed.appendingPathComponent("scripts/run.sh")) == "#!/bin/sh\necho never\n"
            && scratch.read(landed.appendingPathComponent("agents/openai.yaml")) == "name: tdd" && !FileManager.default.fileExists(atPath: landed.appendingPathComponent(".DS_Store").path))

        github.answer(rawBase + "skills/tdd/mocking.md", "# Mocking, changed")
        await expect(GitHubSkillFailure.changed("skills/tdd/mocking.md")) { try await github.scanner.download(tdd, from: scan.place, into: scratch.url("again")) }
    }

    let existing = [GitHubSkillImportPlan.Existing(name: "tdd", location: "tdd.md"), .init(name: "grill", location: "grill"), .init(name: "other", location: "other-folder")]
    require(GitHubSkillImportPlan.replacements(of: ["tdd", "grill", "fresh", "taken"], existing: existing) { $0 == "taken" } == [
        "tdd": .init(elsewhere: ["tdd.md"], atPlace: false), "grill": .init(elsewhere: [], atPlace: true), "taken": .init(elsewhere: [], atPlace: true),
    ])

    // Ref resolution (slashed branch, tag at root, commit IDs) & HTTP refusals
    let other = "https://api.github.com/repos/o/r", otherRaw = "https://raw.githubusercontent.com/o/r/\(commit)/", docsTree = String(repeating: "1", count: 40)
    let skillText = skill("release-notes", "Notes.", ""), skillData = Data(skillText.utf8), topless = Data("---\ndescription: At the top.\n---\n".utf8)
    let commitJSON: [String: Any] = ["sha": commit, "commit": ["tree": ["sha": rootTree]]]

    let slashed = FakeGitHub()
    slashed.answer("\(other)/git/matching-refs/heads/feature", [["ref": "refs/heads/feature-x"], ["ref": "refs/heads/feature/docs"], ["ref": "refs/heads/feature"]])
    slashed.answer("\(other)/commits/heads/feature/docs?per_page=1", commitJSON)
    slashed.answer("\(other)/contents/skills?ref=\(commit)", [["name": "release-notes", "type": "dir", "sha": docsTree]])
    slashed.answer("\(other)/git/trees/\(docsTree)?recursive=1", ["truncated": false, "tree": [blobEntry("SKILL.md", skillData, "100644"), dirEntry("deeper"), blobEntry("deeper/SKILL.md", Data(skill("nested", "Below.", "").utf8), "100644")]])
    slashed.answer(otherRaw + "skills/release-notes/SKILL.md", skillText)
    let single = try await slashed.scanner.scan(link("https://github.com/o/r/blob/feature/docs/skills/release-notes/SKILL.md")!, builtInNames: [])
    require(single.place.ref == "feature/docs" && single.place.path == "skills/release-notes" && single.place.single && single.candidates.map(\.name) == ["release-notes"]
        && single.candidates[0].files.map(\.path) == ["SKILL.md", "deeper/SKILL.md"] && GitHubSkillImportPlan.initialSelection(of: single.candidates) == [""]
        && !slashed.asked.contains(otherRaw + "skills/release-notes/deeper/SKILL.md"))

    let tagged = FakeGitHub()
    tagged.answer("\(other)/git/matching-refs/heads/v1.0", [] as [Any]); tagged.answer("\(other)/git/matching-refs/tags/v1.0", [["ref": "refs/tags/v1.0"]])
    tagged.answer("\(other)/commits/tags/v1.0?per_page=1", commitJSON)
    tagged.answer("\(other)/git/trees/\(rootTree)?recursive=1", ["truncated": false, "tree": [blobEntry("SKILL.md", topless, "100644")]])
    tagged.answer(otherRaw + "SKILL.md", String(decoding: topless, as: UTF8.self))
    let top = try await tagged.scanner.scan(link("https://raw.githubusercontent.com/o/r/v1.0/SKILL.md")!, builtInNames: [])
    require(top.place.ref == "v1.0" && top.place.path.isEmpty && top.candidates.first?.name == "r" && top.candidates.first?.problem == nil)

    let place: (String) -> GitHubSkillPlace = { GitHubSkillPlace(owner: "o", repository: "r", ref: $0, commit: "abeeaf95660ba9e8b7c753eb38f441ca707a8823", path: "", single: false) }
    require(place("abeeaf95660ba9e8b7c753eb38f441ca707a8823").refIsCommit && place("ABEEAF9").refIsCommit
        && !place("main").refIsCommit && !place("abeeaf").refIsCommit && !place("deadbeef").refIsCommit && top.place.single && top.place.folderName == "r" && single.place.folderName == "release-notes")

    let spent = "API rate limit exceeded for 203.0.113.7. (But here's the good news: Authenticated requests get a higher rate limit.)"
    let failureCases: [(String, GitHubSkillFailure, Int?, [(String, Int, Any, [String: String])])] = [
        ("https://github.com/o/r/tree/\(commit)", .tooManyFiles, 2, [("\(other)/commits/\(commit)?per_page=1", 200, commitJSON, [:]), ("\(other)/git/trees/\(rootTree)?recursive=1", 200, ["truncated": true, "tree": [] as [Any]], [:])]),
        ("https://github.com/o/r/tree/nowhere/skills", .refNotFound("nowhere", words: nil), nil, [("\(other)/git/matching-refs/heads/nowhere", 200, [["ref": "refs/heads/nowhere-else"]], [:]), ("\(other)/git/matching-refs/tags/nowhere", 200, [] as [Any], [:])]),
        ("https://github.com/o/r/tree/main/a/b", .pathNotFound("a/b"), nil, [("\(other)/git/matching-refs/heads/main", 200, [["ref": "refs/heads/main"]], [:]), ("\(other)/commits/heads/main?per_page=1", 200, commitJSON, [:]), ("\(other)/contents/a?ref=\(commit)", 404, ["message": "Not Found"], [:])]),
        ("https://github.com/o/r", .repositoryNotFound("o/r", words: "Not Found"), nil, [(other, 404, ["message": "Not Found", "documentation_url": "https://docs.github.com/rest", "status": "404"], [:])]),
        ("https://github.com/o/r", .rateLimited(resetsAt: Date(timeIntervalSince1970: 1_795_332_460), retryAfter: nil, words: spent), nil, [(other, 403, ["message": spent], ["x-ratelimit-limit": "60", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "1795332460"])]),
        ("https://github.com/o/r", .rateLimited(resetsAt: nil, retryAfter: 60, words: "You have exceeded a secondary rate limit."), nil, [(other, 429, ["message": "You have exceeded a secondary rate limit."], ["retry-after": "60"])]),
        ("https://github.com/o/r/blob/\(commit)/SKILL.md", .rateLimited(resetsAt: nil, retryAfter: nil, words: "429: Too Many Requests"), nil, [("\(other)/commits/\(commit)?per_page=1", 200, commitJSON, [:]), ("\(other)/git/trees/\(rootTree)?recursive=1", 200, ["truncated": false, "tree": [blobEntry("SKILL.md", skillData, "100644")]], [:]), (otherRaw + "SKILL.md", 429, "429: Too Many Requests", [:])]),
        ("https://github.com/o/r", .refused(status: 451, words: "Repository access blocked"), nil, [(other, 451, ["message": "Repository access blocked"], [:])]),
    ]
    for (url, expected, apiCount, routes) in failureCases {
        let stub = FakeGitHub()
        routes.forEach { stub.answer($0.0, $0.2, status: $0.1, headers: $0.3) }
        await expect(expected) { _ = try await stub.scanner.scan(link(url)!, builtInNames: []) }
        require(apiCount == nil || stub.api.count == apiCount)
    }

    // Limits & nesting
    let crowded: (Int, Int) -> [GitHubTreeEntry] = { count, size in [treeEntry("SKILL.md", .file, 10), treeEntry("ref", .folder, 0)] + (0 ..< count).map { treeEntry("ref/\($0).md", .file, size) } }
    require([(1998, 1, nil), (1999, 1, .tooLarge), (2, 16 << 20, .tooLarge)].allSatisfy { (count: Int, size: Int, expected: GitHubSkillCandidate.Problem?) in
        GitHubSkillLayout.layouts(of: crowded(count, size), topName: "crowd", single: false).layouts[0].candidate(text: skill("crowd", "Files.", ""), builtInNames: []).problem == expected
    })
    require(GitHubSkillLayout.layouts(of: [treeEntry("SKILL.md", .file, (1 << 20) + 1)], topName: "bulky", single: false).layouts[0].candidate(text: nil, builtInNames: []).problem == .tooLarge
        && GitHubSkillLayout.layouts(of: [treeEntry("SKILL.md", .file, 4)], topName: "x", single: false).layouts[0].candidate(text: nil, builtInNames: []).problem == .notText)

    let nesting = GitHubSkillLayout.layouts(of: [treeEntry("sub/x.md", .file, 1), treeEntry("SKILL.md", .file, 1), treeEntry("sub", .folder, 0), treeEntry("sub/SKILL.md", .file, 1), treeEntry("sub-b/y.md", .file, 1)], topName: "outer", single: false).layouts
    let capped = GitHubSkillLayout.layouts(of: (0 ..< 205).map { treeEntry("s\($0)/SKILL.md", .file, 1) }, topName: "r", single: false)
    require(nesting.map(\.folderName) == ["outer", "sub"] && nesting[0].files.map(\.path) == ["SKILL.md", "sub-b/y.md", "sub/SKILL.md", "sub/x.md"]
        && nesting[1].files.map(\.path) == ["SKILL.md", "x.md"] && nesting[1].folders.isEmpty && capped.layouts.count == 200 && capped.omitted == 5)
    print("ok: GitHubSkills")
}
