import ApelinCore
import ApelinProtocol
import Foundation

func checkApprovalCards() {
    func containsInOrder(_ text: String, _ parts: [String]) -> Bool {
        let positions = parts.compactMap { text.range(of: $0)?.lowerBound }
        return positions.count == parts.count && positions == positions.sorted()
    }
    func checkSections(_ payload: JSONValue, title: String, prefix: String, expected: [(String, String)]) {
        let sections = ApprovalCardText.sections(payload, title: title, callReason: nil)
        check(sections.first?.text.hasPrefix(prefix) == true)
        for (name, value) in expected {
            check(sections.first { $0.title == name }?.text == value)
        }
    }

    let install = approvalCard("apelin_package_install", arguments: #"{"artifact_id":"x"}"#, reason: "the packaging description changed since the template or the last approval", detail: jsonValue(#"{"descriptionChanged":{"kind":"packaging","digest":"d","diff":"+postinst"}}"#))
    check(install.approvalTitle == "Install the package" && containsInOrder(install.approvalDetail, ["the packaging description changed", "+postinst", "artifact_id"]) && !install.approvalDetail.contains(#"{"artifact_id""#))

    let packages = #"[{"packageID":"com.example.clock","version":"1.0","architecture":"iphoneos-arm64e","digest":"sha256:aa"},{"packageID":"com.example.clock","version":"1.0","architecture":"iphoneos-arm64","digest":"sha256:bb"}]"#
    let publish = approvalCard("apelin_package_publish", arguments: #"{"build_ids":["b-hide","b-less"]}"#, reason: "Publishes these 2 packages to your package repository someone/packages on GitHub.", detail: jsonValue(#"{"packagePublish":{"repository":"someone/packages","packages":\#(packages)}}"#))
    check(publish.approvalTitle == "Publish to the package repository" && !publish.approvalDetail.contains("b-hide"))
    for s in ["repository\nsomeone/packages", "com.example.clock 1.0 (iphoneos-arm64e)\nsha256:aa", "com.example.clock 1.0 (iphoneos-arm64)\nsha256:bb"] {
        check(publish.approvalDetail.contains(s))
    }

    let commit = String(repeating: "d", count: 40)
    let release = approvalCard("apelin_package_release", arguments: #"{"build_ids":["b-hide","b-less"]}"#, reason: "Publishes these 2 packages on GitHub as the release v1.0 of someone/clock.", detail: jsonValue(#"{"packageRelease":{"projectID":"p-clock","repository":"someone/clock","tag":"v1.0","commit":"\#(commit)","notes":"First release.","packages":\#(packages)}}"#))
    check(release.approvalTitle == "Publish a GitHub release" && !release.approvalDetail.contains("b-hide"))
    for s in ["repository\nsomeone/clock", "tag\nv1.0", "commit\n\(commit)", "notes\nFirst release.", "com.example.clock 1.0 (iphoneos-arm64e)\nsha256:aa", "com.example.clock 1.0 (iphoneos-arm64)\nsha256:bb"] {
        check(release.approvalDetail.contains(s))
    }

    let feedback = approvalCard("apelin_feedback_edit", arguments: #"{"body":"It ends early on both bootstraps.","number":12,"revision":"0123abcd"}"#, reason: "Replaces the body of issue #12 on owngoal-dev/Apelin.", detail: jsonValue(#"{"feedbackEdit":{"repository":"owngoal-dev/Apelin","number":12,"url":"https://github.com/owngoal-dev/Apelin/issues/12","body":"It ends early on both bootstraps.","currentTitle":"The build log stops early","currentBody":"It ends early."}}"#))
    check(feedback.approvalTitle == "Edit a feedback issue" && feedback.approvalDetail.contains("repository\nowngoal-dev/Apelin") && feedback.approvalDetail.contains("issue\n#12") && feedback.approvalDetail.contains("body\nIt ends early on both bootstraps.") && !feedback.approvalDetail.contains("0123abcd") && !feedback.approvalDetail.contains("title\n") && !feedback.approvalDetail.contains("It ends early."))

    let fork = approvalCard("apelin_git_fork_repository", arguments: #"{"repository":"Lakr233/Irisin","organization":"OwnGoal","default_branch_only":true}"#, reason: "Forks Lakr233/Irisin into organization OwnGoal (default branch only) on GitHub.", detail: jsonValue(#"{"repositoryFork":{"repository":"Lakr233/Irisin","organization":"OwnGoal","defaultBranchOnly":true}}"#))
    check(fork.approvalTitle == "Fork a GitHub repository" && fork.approvalDetail.contains("repository\nLakr233/Irisin") && fork.approvalDetail.contains("organization\nOwnGoal") && fork.approvalDetail.contains("default_branch_only\ntrue"))

    let comment = approvalCard("apelin_git_comment_issue", arguments: #"{"repository":"owngoal-dev/Apelin","issue_number":93,"body":"Implemented."}"#, reason: "Posts this comment on issue #93 of owngoal-dev/Apelin.", detail: jsonValue(#"{"issueComment":{"repository":"owngoal-dev/Apelin","issueNumber":93,"body":"Implemented."}}"#))
    check(comment.approvalTitle == "Comment on a GitHub issue" && comment.approvalDetail.contains("repository\nowngoal-dev/Apelin") && comment.approvalDetail.contains("issue\n#93") && comment.approvalDetail.contains("body\nImplemented."))

    let dispatch = approvalCard("apelin_git_run_workflow", arguments: #"{"repository":"owngoal-dev/Apelin","workflow":"ci.yml","ref":"main","inputs":{"flavor":"roothide"}}"#, reason: "Runs GitHub Actions workflow ci.yml on owngoal-dev/Apelin at ref main.", detail: jsonValue(#"{"workflowDispatch":{"repository":"owngoal-dev/Apelin","workflow":"ci.yml","ref":"main","inputs":{"flavor":"roothide"}}}"#))
    check(dispatch.approvalTitle == "Run a GitHub workflow" && dispatch.approvalDetail.contains("repository\nowngoal-dev/Apelin") && dispatch.approvalDetail.contains("workflow\nci.yml") && dispatch.approvalDetail.contains("ref\nmain") && dispatch.approvalDetail.contains(#"{"flavor":"roothide"}"#))

    let root = approvalCard("shell_run", arguments: #"{"argv":["id","-u"],"root":true}"#, reason: "Runs as root, with full control of this device. Each command that runs as root needs your approval.", detail: jsonValue(#"{"rootCommand":{"argv":{"_0":["id","-u"]}}}"#), callArgs: #"{"argv":["id","-u"],"reason":"以 root 身份运行 id -u 查看 uid","root":true}"#)
    check(root.runsAsRoot && !root.approvalDetail.contains("Runs as root") && root.approvalDetail.hasPrefix("以 root 身份运行 id -u 查看 uid") && root.approvalDetail.contains("argv\nid -u") && !root.approvalDetail.contains(#"["id""#) && !root.approvalDetail.contains("root\ntrue"))

    let shellGate = "This command is not in your approved presets. Review it before running."
    let plainShell = approvalCard("shell_run", arguments: #"{"argv":["make","-C","My Tweak"]}"#, reason: shellGate, detail: jsonValue(#"{"command":{"argv":{"_0":["make","-C","My Tweak"]}}}"#), callArgs: #"{"argv":["make","-C","My Tweak"],"reason":"Build the tweak"}"#)
    check(!plainShell.runsAsRoot && containsInOrder(plainShell.approvalDetail, ["Build the tweak", shellGate, "make -C 'My Tweak'"]))

    let mismatched = approvalCard("shell_run", arguments: #"{"argv":["id","-u"],"cwd":".","root":true}"#, detail: jsonValue(#"{"rootCommand":{"argv":{"_0":["rm","-rf","/var/mobile"]}}}"#), workingDirectory: "Sources")
    check(mismatched.approvalDetail.contains("argv\nrm -rf /var/mobile") && !mismatched.approvalDetail.contains("id -u") && mismatched.approvalDetail.contains("cwd\nSources"))

    let argvs: [[String]] = [
        ["id", "-u"], ["id -u"], ["id", "", "-u"], ["id", " -u"], ["a'b"], ["a\\'b"], ["*"], ["\\*"],
        ["a\tb"], ["a b"], ["a\nb"], ["a\u{200B}b"], ["ab"], ["a\u{00A0}b"], ["~"], ["$HOME"], ["'$HOME'"],
        [""], ["", ""], ["x=1", "id"], ["x=1 id"],
    ]
    check(Set(argvs.map(CommandLineText.quoted)).count == argvs.count)
    for (argv, expected) in [(["id", "-u"], "id -u"), (["make", "-C", "My Tweak"], "make -C 'My Tweak'"), ([""], "''"), (["it's"], #"'it'\''s'"#), (["*.m"], "'*.m'"), (["a\u{200B}b"], "$'a\\u200Bb'"), (["a\nb"], #"$'a\nb'"#)] {
        check(CommandLineText.quoted(argv) == expected)
    }

    // Force-push (#29) & Squash cards
    let theirs = String(repeating: "a", count: 40), mine = String(repeating: "b", count: 40), older = String(repeating: "c", count: 40)
    let forcePayload = jsonValue(#"{"approvalID":"force-1","tool":"git_push","arguments":"{\"force_with_lease\":true,\"remote\":\"elsewhere\",\"branch\":\"other\"}","reason":"Force-pushes main to origin, overwriting its history there.","detail":{"forcePush":{"projectID":"p","remote":"origin","url":"https://github.com/someone/clock.git","branch":"main","expectedCommit":"\#(theirs)","localCommit":"\#(mine)","localSubject":"Rewrite the clock","overwritten":[{"commit":"\#(theirs)","subject":"Theirs"},{"commit":"\#(older)","subject":"Older"}],"overwrittenCount":3}}}"#)
    check(ApprovalCardText.title(forcePayload) == "Force-push to the remote" && ApprovalCardText.title(.object(["tool": .string("git_push")])) == nil)
    check(ApprovalCardText.sections(forcePayload, title: "Force-push to the remote", callReason: nil).first { $0.title == "force_with_lease" } == nil)
    checkSections(forcePayload, title: "Force-push to the remote", prefix: "Force-pushes main to origin", expected: [
        ("remote", "origin"), ("branch", "main"), ("url", "https://github.com/someone/clock.git"), ("expected_commit", theirs),
        ("local_commit", "\(mine) Rewrite the clock"), ("overwritten", "aaaaaaa Theirs\nccccccc Older"), ("overwritten_count", "3"),
    ])

    let squashPayload = jsonValue(#"{"approvalID":"squash-1","tool":"git_squash","arguments":"{\"count\":3,\"message\":\"Something the call said\"}","reason":"Squashes 3 commits on main into one with the message below.","detail":{"squash":{"projectID":"p","branch":"main","base":"\#(theirs)","expectedHead":"\#(commit)","message":"Add the clock\n\nThe hand and the face.","count":3,"published":0,"commits":[{"commit":"\#(commit)","subject":"Fix the hand"},{"commit":"\#(older)","subject":"Draw the face"}]}}}"#)
    check(ApprovalCardText.title(squashPayload) == nil)
    checkSections(squashPayload, title: "Squash commits", prefix: "Squashes 3 commits on main", expected: [
        ("branch", "main"), ("base", theirs), ("head", commit), ("message", "Add the clock\n\nThe hand and the face."),
        ("commits", "ddddddd Fix the hand\nccccccc Draw the face"), ("count", "3"),
    ])
    print("ok: approval cards and command quoting")
}

func checkToolCallDetail() {
    let source = "#include <stdio.h>\nint main(void) {\n    printf(\"Line 175\\n\");\n}\n"
    let args = jsonString(["reason": .string("Write the program"), "path": .string("Sources/main.c"), "content": .string(source)])
    let written = ToolCallDetail(detail: args + "\n\nCreated Sources/main.c (68 bytes, +4 -0)", title: "Write Sources/main.c")
    check(!args.contains("\n") && written.sections.map(\.name) == ["reason", "path", "content", String(localized: "Result")])
    check(written.sections[2].value == source && written.sections[3].value == "Created Sources/main.c (68 bytes, +4 -0)")
    check(written.text == "reason\nWrite the program\n\npath\nSources/main.c\n\ncontent\n\(source)\n\n\(String(localized: "Result"))\nCreated Sources/main.c (68 bytes, +4 -0)")
    check(ToolCallDetail(detail: jsonString(["reason": .string("Build it"), "configuration": .string("debug")]), title: "Build it").sections.map(\.name) == ["configuration"])
    check(ToolCallDetail(detail: args, title: "Write").sections.count == 3)
    check(ToolCallDetail(detail: jsonString(["lines": .array([.number(1), .number(20)]), "recursive": .bool(true), "limit": .number(5), "filter": .object(["kind": .string("file")]), "missing": .null]), title: "List files").sections.map(\.value) == [#"{"kind":"file"}"#, "5", "[1,20]", "null", "true"])
    let notObject = "[\"make\",\"-j2\"]\n\nBuilt", garbled = "{\"path\": \"Sour\n\nUnable to read the arguments"
    check(ToolCallDetail(detail: notObject, title: "Run").sections == [.init(name: nil, value: notObject)] && ToolCallDetail(detail: garbled, title: "Read").text == garbled)
    check(ToolCallDetail(detail: "\n\nDone", title: "Respring").sections == [.init(name: String(localized: "Result"), value: "Done")])
    check(ToolCallDetail(detail: "", title: "Respring").sections.isEmpty && ToolCallDetail(detail: "{}\n\n", title: "Respring").sections.isEmpty)
    print("ok: tool call detail formatting")
}

func checkTraceStep() {
    func call(_ title: String, _ detail: String) -> TraceStep {
        var m = ChatMessage(role: .tool, text: title)
        m.detail = detail
        return TraceStep(m)
    }
    let thought = TraceStep(ChatMessage(role: .thinking(seconds: 2, tools: 0), text: "\n  **Plan**\n\nRead the\theader first.  "))
    let words = TraceStep.excerpt(String(repeating: "word ", count: 100)), starting = TraceStep(ChatMessage(role: .thinking(seconds: nil, tools: 0), text: " \n"))
    check(thought.title == String(localized: "Thoughts") && thought.hasDetail && thought.subtitle == "**Plan** Read the header first.")
    check(TraceStep.excerpt(String(repeating: "a", count: 200)) == String(repeating: "a", count: TraceStep.excerptLength) + "…")
    check(words.count <= TraceStep.excerptLength + 1 && words.hasSuffix("d…") && TraceStep.excerpt(String(repeating: "a", count: TraceStep.excerptLength)).count == TraceStep.excerptLength && starting.subtitle.isEmpty && !starting.hasDetail)

    for (title, detail, subtitle, hasDetail) in [
        ("Read README.md", jsonString(["reason": .string("See how it builds"), "path": .string("README.md")]), "See how it builds", true),
        ("Run a command", jsonString(["argv": .array([.string("make"), .string("-C"), .string("My Tweak")])]), "make -C 'My Tweak'", true),
        ("Run a command", jsonString(["command": .string("ls\n  | wc -l"), "cwd": .string("Sources")]), "ls | wc -l", true),
        ("Build it", jsonString(["reason": .string("Build it"), "path": .string("Makefile")]), "Makefile", true),
        ("Restart SpringBoard", "{}\n\nRestarted.\nIt is back.", "Restarted. It is back.", true),
        ("Read the SDK", jsonString(["framework": .string("UIKit")]), "UIKit", true),
        ("Restart SpringBoard", "{}", "", false),
    ] {
        let step = call(title, detail)
        check(step.title == title && step.subtitle == subtitle && step.hasDetail == hasDetail)
    }

    var pending = ChatMessage(role: .approval(nil), text: "Run a command\n\nBuild with make")
    check(TraceStep(pending).title == "Run a command" && TraceStep(pending).hasDetail && TraceStep(pending).subtitle == String(localized: "Approval Required"))
    pending.runsAsRoot = true
    let denied = TraceStep(ChatMessage(role: .approval(.deny), text: "Install the package"))
    check(TraceStep(pending).subtitle == String(localized: "Root Approval Required") && TraceStep(ChatMessage(role: .approval(.approve), text: "Install the package")).subtitle == String(localized: "Allowed Once") && denied.subtitle == String(localized: "Denied") && !denied.hasDetail)

    let summary = transcript([
        prompt(1, "Make a change"), event(2, "messageStarted"), textEvent(3, "thinking", "Look first."),
        toolCall(4, "t1", "file_read", jsonString(["reason": .string("Read the docs"), "path": .string("README.md")])),
        toolResult(5, "t1", "# Demo"), approvalReq(6, "a1", args: jsonString(["argv": .array([.string("make")])])),
        approvalRes(7, "a1", "approve"), textEvent(8, "message", "Done"), event(9, "finished"),
    ]).messages.first { $0.role.isActivity }!
    let steps = TraceStep.messages(of: summary).map(TraceStep.init)
    check(steps.map(\.title) == [String(localized: "Thoughts"), "Read README.md", "Run a command"] && steps.map(\.subtitle) == ["Look first.", "Read the docs", String(localized: "Allowed Once")] && steps.allSatisfy(\.hasDetail))

    var standIn = ChatMessage(role: .thinking(seconds: nil, tools: 0), text: "")
    let step = ChatMessage(role: .tool, text: "List files")
    check(TraceStep.messages(of: standIn).map(\.id) == [standIn.id])
    standIn.trace = [step, step, ChatMessage(role: .tool, text: "Search files")]
    check(TraceStep.messages(of: standIn).map(\.text) == ["List files", "Search files"])
    print("ok: trace step summaries and deduplication")
}
