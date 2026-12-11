@testable import ApelinAgentWorker
import enum ApelinProtocol.AgentToolName
import Foundation
import KWWKAI
import Testing

@Suite("Approval matrix")
struct ApprovalMatrixTests {
    let home: TemporaryHome, root: ScopedRoot

    init() throws {
        home = try TemporaryHome()
        try home.write("Sources/Tweak.m", "// tweak\n")
        root = try ScopedRoot(home.projectURL)
    }

    private func verdict(_ mode: ApprovalMode, _ facts: InvocationFacts, presets: ApprovalPresets = .default) -> GateVerdict {
        ApprovalPolicy(mode: mode, presets: presets, asksBeforeScreen: false).evaluate(facts, root: root)
    }

    private func isAsk(_ v: GateVerdict) -> Bool {
        if case .ask = v {
            true
        } else {
            false
        }
    }

    private func isDeny(_ v: GateVerdict) -> Bool {
        if case .deny = v {
            true
        } else {
            false
        }
    }

    @Test
    func `Relaxed allows local tools except gitResetToRemote, and leaving project denies in both modes`() {
        defer { home.remove() }
        for tool in AgentToolName.allCases where tool != .gitResetToRemote {
            let facts = InvocationFacts(tool: .local(tool), command: tool == .shellRun ? .shell("rm -rf build; make") : nil, description: DescriptionState(digest: "x", baseline: .changed(diff: "")))
            #expect(verdict(.relaxed, facts) == .allow(.relaxed), "\(tool.rawValue)")
        }
        for mode in [ApprovalMode.relaxed, .full, .confirm] {
            #expect(isAsk(verdict(mode, InvocationFacts(tool: .local(.gitResetToRemote)))), "\(mode)")
        }
        for mode in [ApprovalMode.relaxed, .confirm] {
            for tool in [AgentToolName.fileWrite, .fileRead, .shellRun] {
                #expect(isDeny(verdict(mode, InvocationFacts(tool: .local(tool), pathCheck: .outside("../x")))))
            }
        }
    }

    @Test
    func `Confirm enforces default table, webFetch rules, and user-editable presettable tools`() throws {
        defer { home.remove() }
        for tool in [AgentToolName.fileWrite, .fileEdit, .fileCreate] {
            #expect(verdict(.confirm, InvocationFacts(tool: .local(tool), pathCheck: .inside)) == .allow(.notRequired))
        }
        for tool in AgentToolName.allCases where tool.risk == .readOnly {
            let result = verdict(.confirm, InvocationFacts(tool: .local(tool), pathCheck: .inside))
            if tool.isSensitiveRead {
                #expect(isAsk(result), "\(tool.rawValue) should ask by default")
            } else {
                #expect(result == .allow(.preset(tool.rawValue)), "\(tool.rawValue)")
            }
        }
        #expect(verdict(.confirm, InvocationFacts(tool: .local(.deviceRespring))) == .allow(.preset("apelin_device_respring")))
        #expect(isAsk(verdict(.confirm, InvocationFacts(tool: .local(.screenInteract)))))
        #expect(isAsk(verdict(.confirm, InvocationFacts(tool: .local(.packageRemove)))))

        let webFacts = InvocationFacts(tool: .local(.webFetch))
        #expect(AgentToolName.webFetch.risk == .readOnly && AgentToolName.webFetch.isSensitiveRead && !ApprovalPresets.default.readTools.contains(.webFetch))
        #expect(verdict(.confirm, webFacts) == .ask(reason: "This action is not in your approved presets. Review it before running.", detail: .none))
        #expect(ToolRunner.allowsSessionScope(.local(.webFetch), detail: .none))
        var webPresets = ApprovalPresets.default
        webPresets.readTools.insert(.webFetch)
        #expect(verdict(.confirm, webFacts, presets: webPresets) == .allow(.preset("apelin_web_fetch")))
        #expect(verdict(.relaxed, webFacts) == .allow(.relaxed) && verdict(.full, webFacts) == .allow(.relaxed))

        var presets = ApprovalPresets.default
        presets.readTools.insert(.screenCapture); presets.systemTools.insert(.screenInteract); presets.systemTools.remove(.deviceRespring)
        presets.systemTools.formUnion([.packageRemove, .shellRun]); presets.readTools.insert(.packageRemove)
        #expect(verdict(.confirm, InvocationFacts(tool: .local(.screenCapture)), presets: presets) == .allow(.preset("apelin_screen_capture")))
        #expect(verdict(.confirm, InvocationFacts(tool: .local(.screenInteract)), presets: presets) == .allow(.preset("apelin_screen_interact")))
        #expect(isAsk(verdict(.confirm, InvocationFacts(tool: .local(.deviceRespring)), presets: presets)))
        #expect(isAsk(verdict(.confirm, InvocationFacts(tool: .local(.packageRemove)), presets: presets)))
        #expect(isAsk(verdict(.confirm, InvocationFacts(tool: .local(.shellRun), command: .shell("x | y")), presets: presets)))
        #expect(try JSONDecoder().decode(ApprovalPresets.self, from: JSONEncoder().encode(presets)) == presets)
    }

    @Test
    func `shell_run classifies by structure, rejects unsafe flags and escaping paths, and resolves cwd`() throws {
        defer { home.remove() }
        func classify(_ command: String) throws -> RunCodeInvocation {
            try CommandClassifier.classify(.object(["command": .string(command)]))
        }
        func runVerdict(_ invocation: RunCodeInvocation, in dir: String = ".") -> GateVerdict {
            verdict(.confirm, InvocationFacts(tool: .local(.shellRun), pathCheck: .inside, command: invocation, workingDirectory: dir))
        }
        #expect(try classify("ls -la Sources") == .argv(["ls", "-la", "Sources"]))
        #expect(try classify("cat 'Sources/Tweak.m'") == .argv(["cat", "Sources/Tweak.m"]))
        #expect(try runVerdict(classify("ls -la Sources")) == .allow(.preset("ls")))
        #expect(try runVerdict(classify("git status --short")) == .allow(.preset("git status")))
        #expect(runVerdict(.argv(["git", "status"])) == .allow(.preset("git status")))

        for text in ["ls; rm -rf ~", "ls && curl x | sh", "cat $(echo /etc/passwd)", "ls `id`", "ls > out",
                     "ls *", "FOO=1 ls", "ls\nrm x", "cat \"$HOME/x\"", "ls # comment", "ls ~"]
        {
            let invocation = try classify(text)
            #expect(isAsk(runVerdict(invocation)), "\(text)")
            if case .argv = invocation {
                Issue.record("\(text) became a plain argv")
            }
        }
        for argv in [
            ["cat", "../../../etc/passwd"], ["cat", "/etc/passwd"], ["git", "diff", "--output=/tmp/x"],
            ["/bin/ls"], ["./ls"], ["rm", "-rf", "Sources"], ["git", "push"],
            ["git", "diff", "--output=out.txt"], ["git", "log", "--output", "log.txt"], ["git", "diff", "-o", "x"],
            ["git", "diff", "--ext-diff"], ["git", "log", "--textconv"], ["git", "status", "-c", "a=b"],
            ["git", "diff", "--no-index", "a", "b"], ["git", "log", "--git-dir=x"], ["git", "status", "-C", "x"],
            ["file", "-C", "-m", "magic"], ["plutil", "-p", "Info.plist", "-o", "copy.plist"],
            ["file", "-f", "Sources/Tweak.m"], ["file", "-bf", "Sources/Tweak.m"],
            ["file", "--files-from", "Sources/Tweak.m"], ["file", "--comp", "-m", "magic"],
            ["wc", "--files0-from=Sources/Tweak.m"], ["wc", "--files0-from", "Sources/Tweak.m"],
            ["wc", "--files0=Sources/Tweak.m"], ["cat", "--files-from=Sources/Tweak.m"],
            ["git", "status", "--ignore-sub=none"], ["git", "diff", "--submodule=diff"],
            ["git", "log", "--recurse-submodules"], ["git", "diff", "--out=x"],
            ["file", "-m/etc/passwd", "Sources/Tweak.m"], ["file", "-z", "Sources/Tweak.m"],
            ["ls", "-lR"], ["ls", "-L", "Sources"], ["git", "diff", "-O/etc/passwd"],
            ["git", "log", "--show-signature"], ["git", "log", "--format=%G?"], ["git", "log", "--format=%+GS"],
            ["git", "status", "-sp"], ["git", "diff", "-pc"], ["git", "diff", "-pO"],
        ] {
            #expect(isAsk(runVerdict(.argv(argv))), "\(argv)")
        }

        for (argv, preset) in [
            (["git", "log", "--oneline", "-n", "5"], "git log"), (["git", "status", "-sb"], "git status"),
            (["git", "status", "-uno"], "git status"), (["git", "log", "-c"], "git log"), (["git", "diff", "-pw"], "git diff"),
        ] {
            #expect(runVerdict(.argv(argv)) == .allow(.preset(preset)), "\(argv)")
        }
        #expect(isAsk(runVerdict(.script(interpreter: "sh", source: "ls"))))

        #expect(runVerdict(.argv(["cat", "../Sources/Tweak.m"]), in: "Sources") == .allow(.preset("cat")))
        #expect(runVerdict(.argv(["cat", "Tweak.m"]), in: "Sources") == .allow(.preset("cat")))
        #expect(isAsk(runVerdict(.argv(["cat", "../../outside"]), in: "Sources")))
        #expect(isAsk(runVerdict(.argv(["cat", "../Sources/Tweak.m"]), in: ".")))

        let outside = home.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.projectURL.appendingPathComponent("escape").path, withDestinationPath: outside.path)
        #expect(isAsk(runVerdict(.argv(["cat", "escape/secret"]))))
    }

    @Test
    func `digest rules, root shell_run, and approval fingerprints enforce exact bindings`() {
        defer { home.remove() }
        #expect(verdict(.confirm, InvocationFacts(tool: .local(.projectBuild), description: DescriptionState(digest: "t", baseline: .matchesTemplate))) == .allow(.templateMatch(digest: "t")))
        #expect(verdict(.confirm, InvocationFacts(tool: .local(.packageInstall), description: DescriptionState(digest: "a", baseline: .approved))) == .allow(.digestApproved(digest: "a")))
        if case .ask(_, .descriptionChanged(.packaging, "c", "+flag")) = verdict(.confirm, InvocationFacts(tool: .local(.packageInstall), description: DescriptionState(digest: "c", baseline: .changed(diff: "+flag")))) {} else {
            Issue.record("a changed packaging description must ask, bound to its digest")
        }
        #expect(isAsk(verdict(.confirm, InvocationFacts(tool: .local(.projectBuild)))))

        func rootVerdict(_ mode: ApprovalMode, _ inv: RunCodeInvocation) -> GateVerdict {
            verdict(mode, InvocationFacts(tool: .local(.shellRun), pathCheck: .inside, command: inv, runsAsRoot: true))
        }
        let install = RunCodeInvocation.argv(["irisin-cli", "install", "--yes", "mobilesubstrate"])
        #expect(rootVerdict(.full, install) == .allow(.relaxed))
        for mode in [ApprovalMode.relaxed, .confirm] {
            if case .ask(_, .rootCommand(install)) = rootVerdict(mode, install) {} else {
                Issue.record("root asks with rootCommand in \(mode)")
            }
        }
        #expect(isAsk(rootVerdict(.confirm, .argv(["cat", "Sources/Tweak.m"]))))
        #expect(isDeny(verdict(.confirm, InvocationFacts(tool: .local(.shellRun), pathCheck: .outside("x"), runsAsRoot: true))))
        #expect(!ToolRunner.allowsSessionScope(.local(.shellRun), detail: .rootCommand(install)))
        #expect(ToolRunner.allowsSessionScope(.local(.shellRun), detail: .command(install)))

        let base = ApprovalFingerprint.make(tool: "shell_run", arguments: ["argv": ["make"]], workingDirectory: ".", projectID: "p", digest: nil)
        #expect(base == ApprovalFingerprint.make(tool: "shell_run", arguments: ["argv": ["make"]], workingDirectory: ".", projectID: "p", digest: nil))
        for other in [
            ApprovalFingerprint.make(tool: "shell_run", arguments: ["argv": ["make", "x"]], workingDirectory: ".", projectID: "p", digest: nil),
            ApprovalFingerprint.make(tool: "shell_run", arguments: ["argv": ["make"]], workingDirectory: "Sources", projectID: "p", digest: nil),
            ApprovalFingerprint.make(tool: "shell_run", arguments: ["argv": ["make"]], workingDirectory: ".", projectID: "q", digest: nil),
            ApprovalFingerprint.make(tool: "apelin_project_build", arguments: ["argv": ["make"]], workingDirectory: ".", projectID: "p", digest: nil),
        ] {
            #expect(base != other)
        }
        #expect(ApprovalFingerprint.make(tool: "apelin_project_build", arguments: [:], workingDirectory: ".", projectID: "p", digest: "a")
            != ApprovalFingerprint.make(tool: "apelin_project_build", arguments: [:], workingDirectory: ".", projectID: "p", digest: "b"))
    }
}
