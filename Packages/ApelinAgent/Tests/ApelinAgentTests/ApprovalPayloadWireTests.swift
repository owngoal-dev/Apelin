@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import Testing

@Suite("Approval payload wire shapes")
struct ApprovalPayloadWireTests {
    private static func detail(_ value: ApprovalDetail, tool: String = "shell_run") -> ApelinCore.JSONValue? {
        let req = ApprovalRequest(id: "a", toolCallID: "c", tool: tool, arguments: "{}", workingDirectory: "Sources", projectID: "p", fingerprint: "f", reason: "r", detail: value, allowsSessionScope: false)
        return EventRelay.approvalPayload(req)["detail"]
    }

    @Test
    func `rootCommand and command carry RunCodeInvocation matching RunCodeSpec`() throws {
        let shapes: [(RunCodeInvocation, String, RunCodeSpec)] = [
            (.argv(["irisin-cli", "install", "--yes", "x"]), #"{"argv":{"_0":["irisin-cli","install","--yes","x"]}}"#, .argv(["irisin-cli", "install", "--yes", "x"])),
            (.shell("irisin-cli install --yes x | tee log"), #"{"shell":{"_0":"irisin-cli install --yes x | tee log"}}"#, .script(interpreter: "sh", source: "irisin-cli install --yes x | tee log")),
            (.script(interpreter: "python3", source: "print(1)"), #"{"script":{"interpreter":"python3","source":"print(1)"}}"#, .script(interpreter: "python3", source: "print(1)")),
        ]
        for (invocation, json, spec) in shapes {
            let expected = try JSONCoding.decode(ApelinCore.JSONValue.self, from: Data(json.utf8))
            let root = Self.detail(.rootCommand(invocation))
            #expect(root?[RunCodeApproval.rootCommandDetail] == expected && root?["command"] == nil)
            #expect(Self.detail(.command(invocation))?["command"] == expected && HostClient.spec(invocation) == spec)
        }
    }

    @Test
    func `screenControl wire shapes match host request shapes and omit unidentifiable elements`() throws {
        let shapes: [(ScreenControlApproval, String)] = [
            (.readTree(targetID: nil), #"{"screenControl":{"operation":"readUITree","request":{}}}"#),
            (.readTree(targetID: "com.apple.Preferences"), #"{"screenControl":{"operation":"readUITree","request":{"targetID":"com.apple.Preferences"}}}"#),
            (.interact(targetID: nil, action: .tap(x: 10, y: 20.5)), #"{"screenControl":{"operation":"uiAction","request":{"action":{"tap":{"x":10,"y":20.5}}}}}"#),
            (.interact(targetID: "com.apple.mobilesafari", action: .tapElement(id: "text:Done")), #"{"screenControl":{"operation":"uiAction","request":{"action":{"tapElement":{"text":"Done"}},"targetID":"com.apple.mobilesafari"}}}"#),
            (.command(.argv(["icli", "url", "open", "https://example.com"]), asRoot: false), #"{"command":{"argv":{"_0":["icli","url","open","https://example.com"]}},"screenControl":{"operation":"agentRunCode"}}"#),
            (.command(.shell("icli screen info | head"), asRoot: true), #"{"rootCommand":{"shell":{"_0":"icli screen info | head"}},"screenControl":{"operation":"agentRunCode"}}"#),
        ]
        for (use, json) in shapes {
            let expected = try JSONCoding.decode(ApelinCore.JSONValue.self, from: Data(json.utf8))
            #expect(Self.detail(.screenControl(use), tool: "apelin_screen_interact") == expected)
        }
        let unidentifiable = Self.detail(.screenControl(.interact(targetID: nil, action: .tapElement(id: "index:3"))), tool: "apelin_screen_interact")
        #expect(unidentifiable?[ScreenConsent.detailKey]?["operation"] == .string("uiAction") && unidentifiable?[ScreenConsent.detailKey]?["request"] == nil)
    }

    @Test
    func `all structured approval details emit exact wire keys`() throws {
        let pkg = PackagePublishApproval.Package(buildID: "b1", packageID: "com.a.t", version: "1.0", architecture: "iphoneos-arm64e", bootstrap: "roothide", file: "/f.deb", digest: "sha256:aa")
        let cases: [(ApprovalDetail, String, (ApelinCore.JSONValue) -> Bool)] = [
            (.descriptionChanged(kind: .build, digest: "d1", diff: "+x"), "descriptionChanged", { $0["kind"] == .string("build") && $0["digest"] == .string("d1") && $0["diff"] == .string("+x") }),
            (.packageRemoval(installationID: "inst-1"), "packageRemoval", { $0["installationID"] == .string("inst-1") }),
            (.gitPush(remote: "origin", branch: "main"), "gitPush", { $0["remote"] == .string("origin") && $0["branch"] == .string("main") }),
            (.gitPush(remote: "origin", branch: nil), "gitPush", { $0["remote"] == .string("origin") && $0["branch"] == nil }),
            (.forcePush(ForcePushApproval(projectID: "p", remote: "origin", url: "https://github.com/a/b.git", branch: "main", expectedCommit: "aaa", localCommit: "bbb", localSubject: "New", overwritten: [GitCommitSummary(commit: "aaa", subject: "Old")], overwrittenCount: 1)), "forcePush", { $0["expectedCommit"] == .string("aaa") && $0["localCommit"] == .string("bbb") && $0["overwrittenCount"] == .number(1) }),
            (.squash(SquashApproval(projectID: "p", branch: "main", base: "aaa", expectedHead: "ddd", message: "Combined", commits: [GitCommitSummary(commit: "ddd", subject: "Fix")], count: 1, upstream: "origin/main", published: 1)), "squash", { $0["base"] == .string("aaa") && $0["expectedHead"] == .string("ddd") && $0["message"] == .string("Combined") }),
            (.gitSettings(summary: "the commit author"), "gitSettings", { $0["summary"] == .string("the commit author") }),
            (.toolchainSetup(ToolchainSetupApproval(productID: "082-16", version: "16.4", components: ["c"], sizeBytes: 100)), "toolchainSetup", { $0["productID"] == .string("082-16") && $0["components"] == .array([.string("c")]) }),
            (.sdkImport(SDKImportApproval(source: "OwnGoal", url: "https://github.com/a/sdks.git", branch: "sdk/iPhoneOS18.5", version: "18.5")), "sdkImport", { $0["url"] == .string("https://github.com/a/sdks.git") && $0["branch"] == .string("sdk/iPhoneOS18.5") }),
            (.otherProject(OtherProjectApproval(action: "send", projectID: "p2", projectName: "Other", sessionID: "s2", text: "hi")), "otherProject", { $0["action"] == .string("send") && $0["projectID"] == .string("p2") && $0["text"] == .string("hi") }),
            (.externalBuild(ExternalBuildApproval(projectID: "p", script: "build.sh", configuration: "release", bootstrap: "roothide")), "externalBuild", { $0["script"] == .string("build.sh") && $0["configuration"] == .string("release") && $0["bootstrap"] == .string("roothide") }),
            (.skillChange(SkillChangeApproval(action: "save", name: "my-skill", location: "my-skill/SKILL.md", replacing: false, text: "body")), "skillChange", { $0["action"] == .string("save") && $0["name"] == .string("my-skill") }),
            (.projectRename(ProjectRenameApproval(projectID: "p2", folder: "Clock", currentName: "Clock", displayName: "Timer")), "projectRename", { $0["projectID"] == .string("p2") && $0["displayName"] == .string("Timer") }),
            (.feedback(IssueCreateApproval(repository: "owngoal-dev/Apelin", title: "Bug", body: "Steps")), "feedback", { $0["repository"] == .string("owngoal-dev/Apelin") && $0["title"] == .string("Bug") }),
            (.feedbackEdit(FeedbackEditApproval(repository: "owngoal-dev/Apelin", number: 12, url: "https://github.com/owngoal-dev/Apelin/issues/12", title: nil, body: "New", currentTitle: "Old", currentBody: "Before")), "feedbackEdit", { $0["number"] == .number(12) && $0["title"] == nil && $0["body"] == .string("New") && $0["currentTitle"] == .string("Old") }),
            (.repositoryCreate(RepositoryCreateApproval(owner: "org", name: "clock", visibility: .private, description: "Desc")), "repositoryCreate", { $0["owner"] == .string("org") && $0["name"] == .string("clock") && $0["visibility"] == .string("private") }),
            (.repositoryFork(RepositoryForkApproval(repository: "a/b", organization: "org", name: "b-fork", defaultBranchOnly: true)), "repositoryFork", { $0["repository"] == .string("a/b") && $0["organization"] == .string("org") && $0["name"] == .string("b-fork") && $0["defaultBranchOnly"] == .bool(true) }),
            (.issueCreate(IssueCreateApproval(repository: "a/b", title: "Title", body: "Body")), "issueCreate", { $0["repository"] == .string("a/b") && $0["title"] == .string("Title") }),
            (.issueComment(IssueCommentApproval(repository: "a/b", issueNumber: 93, body: "Comment")), "issueComment", { $0["repository"] == .string("a/b") && $0["issueNumber"] == .number(93) && $0["body"] == .string("Comment") }),
            (.workflowDispatch(WorkflowDispatchApproval(repository: "a/b", workflow: "ci.yml", ref: "main", inputs: ["target": "ios"])), "workflowDispatch", { $0["repository"] == .string("a/b") && $0["workflow"] == .string("ci.yml") && $0["ref"] == .string("main") && $0["inputs"]?["target"] == .string("ios") }),
            (.projectDelete(ProjectDeleteApproval(projectID: "p2", folder: "Old", displayName: "Old App")), "projectDelete", { $0["projectID"] == .string("p2") && $0["folder"] == .string("Old") }),
            (.packagePublish(PackagePublishApproval(repository: "a/packages", sourceURL: "https://a.github.io/packages/", packages: [pkg])), "packagePublish", {
                if case let .array(items) = $0["packages"] {
                    return $0["repository"] == .string("a/packages") && items.first?["digest"] == .string("sha256:aa")
                }; return false }),
            (.packageRelease(PackageReleaseApproval(projectID: "p", repository: "a/clock", tag: "v1.0", commit: "abc", notes: "Notes", packages: [pkg])), "packageRelease", { $0["tag"] == .string("v1.0") && $0["commit"] == .string("abc") && $0["notes"] == .string("Notes") }),
            (.resetToRemote(ResetToRemoteApproval(projectID: "p", remote: "origin", url: "https://github.com/a/b.git", branch: "main", remoteCommit: "bbb", remoteSubject: "Tip", head: "aaa", currentBranch: "main", unrelatedHistories: false, lostCommitCount: 1, lostCommits: [GitCommitSummary(commit: "aaa", subject: "Local")], changedFileCount: 0, changedFiles: [], overwrittenFileCount: 0, overwrittenFiles: [], projectFile: "repository")), "resetToRemote", { $0["remoteCommit"] == .string("bbb") && $0["head"] == .string("aaa") && $0["projectFile"] == .string("repository") }),
        ]
        #expect(Self.detail(.none) == nil)
        for (detail, key, check) in cases {
            let obj = try #require(Self.detail(detail)?[key], "missing detail.\(key)")
            #expect(check(obj), "unexpected wire shape for detail.\(key): \(obj)")
        }
    }
}
