@testable import ApelinAgentWorker
import ApelinProtocol
import Darwin
import Foundation
import KWWKAgent
import KWWKAI
import Testing

typealias EnvironmentContextTests = EnvironmentAndContextTests

@Suite("Environment prompt, project context, and git status")
struct EnvironmentAndContextTests {
    static let toolchainID = "clt-27.0-c-swift-2-0123abcd"
    static let sdkID = "iphoneos27.0-1a2b3c4d"
    static let olderSDKID = "iphoneos17.0-5e6f7a8b"

    @discardableResult
    static func register(in home: TemporaryHome, deploymentTarget: String = "15.0") throws -> (bin: String, sdk: String) {
        let toolchain = home.home.appendingPathComponent("jb/usr/lib/apelin/toolchains/\(toolchainID)")
        let (sdk, older) = (home.dataRoot.url.appendingPathComponent("SDKs/\(sdkID)"), home.dataRoot.url.appendingPathComponent("SDKs/\(olderSDKID)"))
        let (registry, toolchains) = (home.dataRoot.url.appendingPathComponent("SDKs/.registry"), home.dataRoot.url.appendingPathComponent("Environment/Toolchains"))
        for dir in [toolchain.appendingPathComponent("usr/bin"), sdk, older, registry, toolchains] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try #"{"defaultID":"\#(toolchainID)","toolchains":[{"id":"\#(toolchainID)","version":"27.0","retargetScheme":3,"components":[{"kind":"c","selfCheckPassed":true},{"kind":"swift","selfCheckPassed":true}],"path":"\#(toolchain.path)","contentDigest":"abc","installationID":"secret-installation-id","selfTests":[{"language":"C","architecture":"arm64","passed":true,"detail":"","seconds":1.25},{"language":"Swift","architecture":"arm64e","passed":true,"detail":"","seconds":31.5}],"newestSDK":"27","selfTestSDK":"27.0","swiftRequirements":{"version":"6.4","minimumHost":"26.0","cpuFeatures":["FEAT_SHA3","FEAT_DotProd"]},"compatibility":{"revision":1,"sourceProductIDs":[],"hostArchitecture":"arm64","minimumHost":"16.0","cpuFeatures":["FEAT_LRCPC"],"recommendedSDK":"27.0","verifiedSDKs":[],"verifiedSwiftSDKs":[],"swiftVerifiedHosts":[],"staticInstructionFeatures":[],"notes":[]}}]}"#
            .write(to: toolchains.appendingPathComponent("registry.json"), atomically: true, encoding: .utf8)
        for (id, version, path) in [(sdkID, "27.0", sdk.path), (olderSDKID, "17.0", older.path)] {
            try #"{"id":"\#(id)","canonicalName":"\#(id.prefix(12))","version":"\#(version)","path":"\#(path)","targets":["arm64e-ios"],"warnings":[],"digest":"1a2b"}"#
                .write(to: registry.appendingPathComponent("\(id).json"), atomically: true, encoding: .utf8)
        }
        try home.write("apelin-project.json", #"{"schemaVersion":1,"projectID":"\#(home.project.id)","kind":"tweak","language":"objc","deploymentTarget":"\#(deploymentTarget)","template":{"extensionID":"wiki.qaq.apelin.dev.tweak","templateID":"tweak","version":"1.0.0","digest":"x"},"environment":{"toolchain":{"id":"\#(toolchainID)","digest":"sha256:abc"},"sdk":{"id":"\#(sdkID)","digest":"sha256:1a2b"}},"architectures":{"rootless":["arm64","arm64e"],"roothide":["arm64e"]},"products":[{"id":"Tweak","type":"dylib","name":"Tweak","sources":["Sources/*.x"]}],"build":{"steps":[{"compile":{"product":"Tweak"}},{"link":{"product":"Tweak"}}]},"package":{"id":"local.apelin.hello","version":"0.0.1"}}"#)
        return (canonical(toolchain.path + "/usr/bin"), canonical(sdk.path))
    }

    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func promptConfig(_ home: TemporaryHome, project: ProjectIdentity? = nil, temporaryID: String? = nil, installRoot: String? = nil) -> AgentSessionConfiguration {
        AgentSessionConfiguration(project: project ?? home.project, temporaryID: temporaryID, provider: .githubCopilot(model: "m"), approval: ApprovalPolicy(mode: .confirm), dataRoot: home.dataRoot, installRoot: installRoot)
    }

    private static func recordCalls(_ faux: FauxProviderRegistration, replies: Int) -> LockedBox<[(prompt: String, users: [String])]> {
        let log = LockedBox<[(prompt: String, users: [String])]>([])
        faux.setResponses((0 ..< replies).map { index in
            .factory { context, _, _, _ in
                let users = context.messages.compactMap { message -> String? in
                    guard case let .user(user) = message else { return nil }
                    return user.content.compactMap {
                        if case let .text(c) = $0 {
                            c.text
                        } else {
                            nil
                        }
                    }.joined()
                }
                log.withValue { $0.append((context.systemPrompt ?? "", users)) }
                return fauxAssistantMessage("Reply \(index).")
            }
        })
        return log
    }

    @Test
    func `environment prompt covers rootless, roothide, read-only roots, PATH commands, General Chat, and legacy toolchains`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let root = try ScopedRoot(home.projectURL)
        let (jb, sdks) = (home.home.path + "/jb", home.dataRoot.url.appendingPathComponent("SDKs").path)

        try home.write("apelin-project.json", #"{"environment":{"toolchain":{"id":"gone"},"sdk":{"id":"gone-too"}}}"#)
        let device = DeviceFacts(osVersion: "17.3.1", machine: "iPhone16,1", arm64e: true, cpuFeatures: ["FEAT_LRCPC": true, "FEAT_SHA3": false, "FEAT_DotProd": true])
        let hosted = AgentSession.systemPrompt(Self.promptConfig(home, installRoot: jb), root: root, skills: [], device: device)
        for line in [
            "- Device: iPhone16,1 (arm64e), iOS 17.3.1; CPU features: FEAT_DotProd, FEAT_LRCPC; missing FEAT_SHA3.",
            "- Bootstrap: rootless, install root \(jb).", "- Toolchains: none installed.", "- SDKs: none registered.",
            "This project binds toolchain gone, which is not installed here", "This project binds SDK gone-too, which is not registered here",
            "shell_run has no Apelin compiler until a toolchain is installed", "never through a login shell",
            "- file_read, file_list, file_grep and file_find also read, never write, an absolute path inside Apelin's development extensions (\(jb)/usr/share/apelin/development) or the registered SDKs (\(sdks)). The headers a template's support component adds, such as the Preferences framework's, are in `<extension id>/support/include` there.",
        ] {
            #expect(hosted.contains(line))
        }
        #expect(!hosted.contains("`/rootfs`") && !hosted.contains("roothide can rename the install root"))

        let unhosted = EnvironmentPrompt.section(EnvironmentPrompt.inputs(Self.promptConfig(home), root: root, device: .current))
        #expect(unhosted.contains("- file_read, file_list, file_grep and file_find also read, never write, an absolute path inside the registered SDKs (\(sdks)).") && !unhosted.contains("development extensions"))

        let jbroot = home.home.deletingLastPathComponent().path
        let roothide = AgentSession.systemPrompt(Self.promptConfig(home, installRoot: jbroot), root: root, skills: [])
        for line in [
            "- Bootstrap: roothide, install root \(jbroot).", "print `/var/mobile/…` or `/rootfs/…` for a path the toolchain's compilers know by another name",
            "roothide can rename the install root when the device is rebooted or jailbroken again",
            "Never write such a path into anything that outlives this run (project files, build scripts, Makefiles, AGENTS.md or CLAUDE.md, memory, skills, package scripts, code)",
            "roothide's `jbroot()`", "`@PREFIX@` and `@ROOTFS@`",
        ] {
            #expect(roothide.contains(line))
        }

        let bin = home.home.appendingPathComponent("jb/usr/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bin.appendingPathComponent("ldid").path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: bin.appendingPathComponent("ninja").path, contents: Data(), attributes: [.posixPermissions: 0o644])
        let found = EnvironmentPrompt.commandsFound(installRoot: jb)
        #expect(found.contains("ldid") && !found.contains("ninja"))
        var inputs = EnvironmentPrompt.inputs(Self.promptConfig(home, installRoot: jb), root: root, device: .current)
        let pathCases: [([String], String, String?)] = [
            (["git", "make"], "- Also on shell_run's PATH: git, make. Not installed: cmake, dpkg-deb, ldid, ninja, perl, python3, xcrun.", "dpkg-deb builds"),
            ([], "- Also on shell_run's PATH: none of cmake, dpkg-deb, git, ldid, make, ninja, perl, python3, xcrun.", nil),
            (["dpkg-deb", "git"], "- Also on shell_run's PATH: dpkg-deb, git. Not installed: cmake, ldid, make, ninja, perl, python3, xcrun. dpkg-deb builds a package only inside a workspace's declared build script, which apelin_project_build runs; never build one with it yourself.", nil),
        ]
        for (cmds, expected, forbidden) in pathCases {
            inputs.commandsFound = Set(cmds)
            let text = EnvironmentPrompt.section(inputs)
            #expect(text.contains(expected))
            if let forbidden {
                #expect(!text.contains(forbidden))
            }
        }

        try Self.register(in: home)
        let current = AgentSession.systemPrompt(Self.promptConfig(home), root: root, skills: [])
        for line in [
            "- Toolchains (each registered only after its installed tools passed the self-test; the user removes one in Settings ▸ Toolchains):",
            "- iPhoneOS SDKs (registered; the user removes one in Settings ▸ SDKs):",
            "never set up or import again a toolchain or SDK listed here. A project with",
        ] {
            #expect(current.contains(line))
        }
        #expect(!current.contains(InstalledToolchain.earlierRetargetFacts) && !current.contains("earlier version of Apelin"))
        try Self.register(in: home)
        #expect(AgentSession.systemPrompt(Self.promptConfig(home), root: root, skills: []) == current)

        let tempID = UUID().uuidString, tempDir = home.dataRoot.url.appendingPathComponent("Temporary/" + tempID)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let generalPrompt = try AgentSession.systemPrompt(Self.promptConfig(home, project: ProjectIdentity(id: "temporary:" + tempID, name: ProjectName(tempID)), temporaryID: tempID), root: ScopedRoot(tempDir), skills: [])
        #expect(generalPrompt.contains("Default, prepared.") && !generalPrompt.contains("This project's") && !generalPrompt.contains("This project binds") && generalPrompt.contains("IPHONEOS_DEPLOYMENT_TARGET=16.0 (Apelin's default; this chat has no project)"))

        let registry = home.dataRoot.url.appendingPathComponent("Environment/Toolchains/registry.json")
        let scheme = #""retargetScheme":\#(ToolchainRecord.currentRetargetScheme),"#
        let rawRegistry = try String(contentsOf: registry, encoding: .utf8)
        #expect(rawRegistry.contains(scheme))
        try rawRegistry.replacingOccurrences(of: scheme, with: "").write(to: registry, atomically: true, encoding: .utf8)
        let earlier = AgentSession.systemPrompt(Self.promptConfig(home), root: root, skills: [])
        for line in [
            "Default, this project's, prepared, set up by an earlier version of Apelin. Tools: ",
            "\n  - A toolchain marked set up by an earlier version of Apelin: it builds as before, but it lacks otool-classic and ranlib",
            "never set up or import again a toolchain or SDK listed here, but for a toolchain an earlier version of Apelin set up when the tools it lacks are needed.",
        ] {
            #expect(earlier.contains(line))
        }
        #expect(earlier.components(separatedBy: InstalledToolchain.earlierRetargetFacts).count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func `session injects stable environment, one-time project context across reopen, breadth-first cap, and General Chat omission`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let (bin, sdk) = try Self.register(in: home)
        for (path, body) in [
            ("Sources/Tweak.x", "%hook SpringBoard\n%end\n"), ("Resources/Info.plist", "<plist/>"),
            (".gitignore", "build/\n*.log\n!keep.log\n"), ("build/out.o", ""), ("debug.log", ""), ("keep.log", ""),
            ("Sources/.gitignore", "/generated.m\n"), ("Sources/generated.m", ""), ("Builds/stale.deb", ""),
            (".git/HEAD", "ref: refs/heads/main\n"), (".git/refs/heads/main", "0123456789abcdef0123456789abcdef01234567\n"), (".git/config", "[core]\n"),
        ] {
            try home.write(path, body)
        }
        try FileManager.default.createSymbolicLink(atPath: home.projectURL.appendingPathComponent("outside").path, withDestinationPath: "/etc")

        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let calls = Self.recordCalls(faux, replies: 3)
        let sessionID = UUID().uuidString
        var session = try await home.session(id: sessionID, provider: .registered(faux.getModel()))
        for prompt in ["hello", "next"] {
            try await session.prompt(prompt, messageID: UUID()); await session.waitForIdle()
        }
        let loggedTexts = try await session.log.records(afterSeq: 0).compactMap {
            if case let .userMessage(_, t, _) = $0.event {
                t
            } else {
                nil
            }
        }
        await session.close()

        session = try await home.session(id: sessionID, provider: .registered(faux.getModel()))
        try await session.prompt("after reopening", messageID: UUID())
        await session.waitForIdle(); await session.close()

        let recorded = calls.withValue { $0 }
        #expect(recorded.count == 3 && recorded[0].prompt == recorded[1].prompt)
        let sysPrompt = recorded[0].prompt
        for text in [
            "# Environment", "- Device: ",
            "  - \(Self.toolchainID): Command Line Tools 27.0; C, C++, Objective-C, Swift 6.4; runs on iOS 16.0+ (Swift on 26.0+); reads SDKs up to 27; self-test 2/2 passed against SDK 27.0. Default, this project's, prepared. Tools: \(bin)",
            "  - \(Self.sdkID): iOS 27.0 at ", "This project's, prepared.", "  - \(Self.olderSDKID): iOS 17.0 at ",
            "IPHONEOS_DEPLOYMENT_TARGET=15.0 (this project's deployment target)", "swiftc takes the SDK too but needs -target arm64-apple-ios15.0",
            "never set up or import again a toolchain or SDK listed here",
        ] {
            #expect(sysPrompt.contains(text))
        }
        let newerRange = try #require(sysPrompt.range(of: Self.sdkID)), olderRange = try #require(sysPrompt.range(of: Self.olderSDKID))
        #expect(newerRange.lowerBound < olderRange.lowerBound && !sysPrompt.contains("secret-installation-id") && !sysPrompt.contains("31.5") && !sdk.isEmpty)

        let first = try #require(recorded[0].users.first)
        #expect(first.hasPrefix("<project-context>\n") && first.contains("</project-context>\n\n<system-state>\n") && first.hasSuffix("</system-state>\n\nhello"))
        for line in [
            "Project Hello (id \(home.project.id))",
            "- Kind: tweak; Objective-C; deployment target 15.0; architectures roothide arm64e, rootless arm64 arm64e",
            "- Template: wiki.qaq.apelin.dev.tweak tweak 1.0.0", "- Build: Apelin's build tool, 2 steps; products Tweak (dylib)",
            "- Package: local.apelin.hello 0.0.1", "- Git: on branch main at abc123; nothing to commit.",
        ] {
            #expect(first.contains(line))
        }
        let treeLines = first.components(separatedBy: "\n")
        for line in ["Sources/", "  Tweak.x", "Resources/", "  Info.plist", "apelin-project.json", ".gitignore", "keep.log", "outside@"] {
            #expect(treeLines.contains(line))
        }
        for hidden in ["out.o", "debug.log", "generated.m", "stale.deb", "HEAD", "hosts"] {
            #expect(!first.contains(hidden))
        }
        #expect(!treeLines.contains(".git/") && !treeLines.contains("build/") && !treeLines.contains("Builds/"))
        for call in recorded {
            #expect(call.users.joined().components(separatedBy: "<project-context>").count == 2)
        }
        #expect(recorded[1].users.last?.hasSuffix("</system-state>\n\nnext") == true && recorded[2].users.last?.hasSuffix("</system-state>\n\nafter reopening") == true)
        #expect(recorded[2].users.count == 3 && recorded[2].users[1] == recorded[1].users.last && loggedTexts == ["hello", "next"])

        let bigHome = try TemporaryHome()
        defer { bigHome.remove() }
        for folder in 0 ..< 30 {
            for file in 0 ..< 100 {
                try bigHome.write("Module\(folder)/Sub/File\(file).c", "")
            }
        }
        let bigCalls = Self.recordCalls(faux, replies: 1)
        let bigSession = try await bigHome.session(provider: .registered(faux.getModel()))
        try await bigSession.prompt("hi", messageID: UUID()); await bigSession.waitForIdle(); await bigSession.close()
        let bigFirstRaw = bigCalls.withValue { $0.first?.users.first }
        let bigFirst = try #require(bigFirstRaw)
        let bigLines = bigFirst.components(separatedBy: "\n")
        let entryCount = bigLines.filter { $0.hasPrefix("Module") || $0.hasPrefix("  ") }.count, topCount = bigLines.filter { $0.hasPrefix("Module") }.count
        #expect(entryCount <= 230 && topCount == 30 && bigFirst.contains("(The listing stops at 200 entries; list or find shows the rest.)") && bigFirst.utf8.count < 16 * 1024)

        let tempID = UUID().uuidString
        try FileManager.default.createDirectory(at: bigHome.dataRoot.url.appendingPathComponent("Temporary/" + tempID), withIntermediateDirectories: true)
        let generalCalls = Self.recordCalls(faux, replies: 1)
        let general = try await bigHome.session(provider: .registered(faux.getModel()), temporaryID: tempID, project: ProjectIdentity(id: "temporary:" + tempID, name: ProjectName(tempID)))
        try await general.prompt("hi", messageID: UUID()); await general.waitForIdle(); await general.close()
        let generalFirstRaw = generalCalls.withValue { $0.first }
        let generalRecord = try #require(generalFirstRaw)
        #expect(generalRecord.users.count == 1 && generalRecord.users[0].hasPrefix("<system-state>\n") && generalRecord.users[0].hasSuffix("</system-state>\n\nhi") && !generalRecord.users[0].contains("<project-context>") && generalRecord.prompt.contains("# Environment"))
    }

    @Test
    func `ignore rules, project tree safety/depth, and git context formatting with credential redaction`() throws {
        let rules: [(String, Bool, String, String, Bool)] = [
            ("a.log", false, "*.log", "", true), ("deep/in/a.log", false, "*.log", "", true), ("a.log", false, "*.log\n!a.log", "", false),
            ("build", true, "build/", "", true), ("build", false, "build/", "", false), ("doc/frotz", false, "doc/frotz", "", true),
            ("a/doc/frotz", false, "doc/frotz", "", false), ("top", false, "/top", "", true), ("sub/top", false, "/top", "", false),
            ("x/y/z/foo", false, "**/foo", "", true), ("foo", false, "**/foo", "", true), ("abc/x/y", false, "abc/**", "", true),
            ("abc", false, "abc/**", "", false), ("a/x/y/b", false, "a/**/b", "", true), ("a/b", false, "a/**/b", "", true),
            ("file1.o", false, "file[0-9].o", "", true), ("fileA.o", false, "file[0-9].o", "", false), ("fileA.o", false, "file[!0-9].o", "", true),
            ("#notes", false, "#notes", "", false), ("#notes", false, "\\#notes", "", true),
            ("Sources/gen.m", false, "/gen.m", "Sources", true), ("Sources/sub/gen.m", false, "/gen.m", "Sources", false),
        ]
        for (path, folder, pattern, base, expected) in rules {
            #expect(IgnoreRules.ignores(path, isFolder: folder, [IgnoreRules(base: base, rules: IgnoreRules.parse(pattern))]) == expected)
        }

        let home = try TemporaryHome()
        defer { home.remove() }
        try home.write("real/file.txt", ""); try home.write("bad\nname", "")
        try FileManager.default.createSymbolicLink(atPath: home.projectURL.appendingPathComponent("loop").path, withDestinationPath: ".")
        let tree = ProjectTree(root: Self.canonical(home.projectURL.path))
        #expect(tree.lines == ["bad?name", "loop@", "real/", "  file.txt"] && !tree.truncated)
        let deep = home.home.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: deep.appendingPathComponent("a/b/c/d/e/f/g"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: deep.appendingPathComponent("a/b/c/d/e/f/g/deep.txt").path, contents: nil)
        #expect(ProjectTree(root: Self.canonical(deep.path)).lines == ["a/", "  b/", "    c/", "      d/", "        e/", "          f/ …"])

        let repo = home.home.appendingPathComponent("git-repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(ProjectContext.gitState(GitStatusResponse(branch: "main", head: nil, entries: [GitStatusEntry(path: "apelin-project.json", index: "", worktree: "?")]), root: repo.path) == "on branch main, no commits yet; 1 changed:  ? apelin-project.json.")
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        #expect(ProjectContext.gitState(repo.path) == "on branch main, no commits yet.")
        try Data("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = https://someone:secret@github.com/someone/tweak.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n".utf8).write(to: repo.appendingPathComponent(".git/config"))
        let dirty = ProjectContext.gitState(GitStatusResponse(branch: "main", head: "0123456789abcdef", entries: (0 ..< 14).map { GitStatusEntry(path: "Sources/\($0).m", index: "M", worktree: "") }), root: repo.path)
        #expect(dirty.hasPrefix("on branch main at 0123456; 14 changed: M  Sources/0.m, M  Sources/1.m") && dirty.contains("and 2 more") && dirty.hasSuffix("; origin https://github.com/someone/tweak.git.") && !dirty.contains("secret"))
        try Data("[core]\n".utf8).write(to: repo.appendingPathComponent(".git/config"))
        #expect(ProjectContext.gitState(GitStatusResponse(branch: nil, head: "fedcba9876"), root: repo.path) == "detached at fedcba9; nothing to commit.")
        let bare = home.home.appendingPathComponent("no-git")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        #expect(ProjectContext.gitState(bare.path).contains("git_init"))
    }
}
