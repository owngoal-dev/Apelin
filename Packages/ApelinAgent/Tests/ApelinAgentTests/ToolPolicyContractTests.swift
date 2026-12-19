@testable import ApelinAgentWorker
import enum ApelinProtocol.AgentToolName
import Foundation
import KWWKAI
import Testing

/// Table-driven contract covering every `AgentToolName`: risk classification,
/// General Chat offering (`isProjectOnly`), schema completeness (including `reason`),
/// and `allowsSessionScope` invariants.
@Suite("Tool policy and catalog contract")
struct ToolPolicyContractTests {
    @Test
    func `every tool declares non-empty summary, object schema with reason, and valid risk`() throws {
        let projectOnlyExpected: Set<AgentToolName> = [
            .gitStatus, .gitDiff, .gitStage, .gitUnstage, .gitCommit, .gitInit,
            .gitFetch, .gitPull, .gitPush, .gitClone, .gitSquash, .projectSetEnvironment,
            .gitRemoteList, .gitRemoteSet, .gitRemoteRemove, .gitResetToRemote, .packageRelease,
        ]
        let sensitiveReadsExpected: Set<AgentToolName> = [.screenCapture, .screenReadTree, .webFetch]
        let neverSessionScope: Set<AgentToolName> = [
            .packageRemove, .gitPush, .toolchainSetup, .sdkImport, .skillSave, .skillRemove,
            .feedbackSend, .gitCreateRepository, .gitForkRepository, .projectDelete, .packagePublish,
            .packageRelease, .feedbackEdit, .gitCreateIssue, .gitCommentIssue, .gitRunWorkflow,
            .gitSquash, .gitResetToRemote,
        ]

        for tool in AgentToolName.allCases {
            #expect(!tool.summary.isEmpty, "\(tool.rawValue) has empty summary")
            let schema = ToolReason.adding(to: tool.parameters)
            #expect(schema["type"] == .string("object"), "\(tool.rawValue) parameters must be object")
            #expect(schema["properties"]?["reason"] != nil, "\(tool.rawValue) must include reason")
            #expect(tool.isProjectOnly == projectOnlyExpected.contains(tool), "\(tool.rawValue) isProjectOnly mismatch")
            #expect(tool.isSensitiveRead == sensitiveReadsExpected.contains(tool), "\(tool.rawValue) isSensitiveRead mismatch")
            #expect(ToolRunner.allowsSessionScope(.local(tool), detail: .none) == !neverSessionScope.contains(tool), "\(tool.rawValue) session scope mismatch")
        }

        // General Chat omits project-only tools; project chats offer every tool.
        let projectHarness = try ToolHarness()
        defer { projectHarness.remove() }
        let tempID = UUID().uuidString
        let generalProject = try ProjectIdentity(id: "temporary:" + tempID, name: ProjectName(tempID))
        let generalHarness = try ToolHarness(project: generalProject, temporaryID: tempID)
        defer { generalHarness.remove() }

        let projectOffered = Set(projectHarness.runner.agentTools().map(\.name))
        let generalOffered = Set(generalHarness.runner.agentTools().map(\.name))
        #expect(projectOffered == Set(AgentToolName.allCases.map(\.rawValue)))
        #expect(generalOffered == Set(AgentToolName.allCases.filter { !$0.isProjectOnly }.map(\.rawValue)))
    }

    @Test
    func `non-session-scope ApprovalDetails never allow session scope`() {
        let pkg = PackagePublishApproval.Package(buildID: "b", packageID: "p", version: "1", architecture: "arm64", bootstrap: "roothide", file: "/f", digest: "d")
        let nonSessionDetails: [ApprovalDetail] = [
            .descriptionChanged(kind: .build, digest: "d", diff: ""),
            .rootCommand(.argv(["id"])),
            .packageRemoval(installationID: "i"),
            .gitPush(remote: "origin", branch: "main"),
            .forcePush(ForcePushApproval(projectID: "p", remote: "origin", url: nil, branch: "main", expectedCommit: "a", localCommit: "b", localSubject: "s", overwritten: [], overwrittenCount: 0)),
            .squash(SquashApproval(projectID: "p", branch: "main", base: "a", expectedHead: "b", message: "m", commits: [], count: 1, upstream: nil, published: 0)),
            .gitSettings(summary: "author"),
            .toolchainSetup(ToolchainSetupApproval(productID: "id", version: "16", components: ["c"], sizeBytes: nil)),
            .sdkImport(SDKImportApproval(source: "s", url: "u", branch: "b", version: "18")),
            .otherProject(OtherProjectApproval(action: "list", projectID: "p2", projectName: "P2")),
            .externalBuild(ExternalBuildApproval(projectID: "p", script: "s", configuration: "debug", bootstrap: nil)),
            .skillChange(SkillChangeApproval(action: "save", name: "n", location: "n/SKILL.md", replacing: false, text: "t")),
            .projectRename(ProjectRenameApproval(projectID: "p2", folder: "F", currentName: "F", displayName: "N")),
            .feedback(IssueCreateApproval(repository: "r", title: "t", body: "b")),
            .feedbackEdit(FeedbackEditApproval(repository: "r", number: 1, url: "u", title: "t", body: nil, currentTitle: "o", currentBody: "b")),
            .repositoryCreate(RepositoryCreateApproval(owner: nil, name: "n", visibility: .public, description: nil)),
            .repositoryFork(RepositoryForkApproval(repository: "a/b", organization: nil, name: nil, defaultBranchOnly: nil)),
            .issueCreate(IssueCreateApproval(repository: "r", title: "t", body: "b")),
            .issueComment(IssueCommentApproval(repository: "r", issueNumber: 1, body: "b")),
            .workflowDispatch(WorkflowDispatchApproval(repository: "r", workflow: "ci.yml", ref: "main", inputs: nil)),
            .projectDelete(ProjectDeleteApproval(projectID: "p2", folder: "F", displayName: "F")),
            .packagePublish(PackagePublishApproval(repository: "r", sourceURL: nil, packages: [pkg])),
            .packageRelease(PackageReleaseApproval(projectID: "p", repository: "r", tag: "v1", commit: "a", notes: nil, packages: [pkg])),
            .screenControl(.readTree(targetID: nil)),
            .resetToRemote(ResetToRemoteApproval(projectID: "p", remote: "origin", url: "u", branch: "main", remoteCommit: "b", remoteSubject: nil, head: "a", currentBranch: "main", unrelatedHistories: false, lostCommitCount: 0, lostCommits: [], changedFileCount: 0, changedFiles: [], overwrittenFileCount: 0, overwrittenFiles: [], projectFile: "repository")),
        ]
        for detail in nonSessionDetails {
            #expect(!ToolRunner.allowsSessionScope(.local(.shellRun), detail: detail), "detail should disallow session scope: \(detail)")
        }
        #expect(ToolRunner.allowsSessionScope(.local(.shellRun), detail: .command(.argv(["make"]))))
    }
}
