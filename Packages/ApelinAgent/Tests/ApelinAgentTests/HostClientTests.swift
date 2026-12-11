@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("HostClient protocol adaptation and edge cases")
struct HostClientTests {
    private func withHost(_ body: (TemporaryHome, FakeHost, HostClient) async throws -> Void) async throws {
        let home = try TemporaryHome(); defer { home.remove() }
        let fake = FakeHost.standard()
        try await body(home, fake, home.host(fake))
    }

    @Test
    func `build, install conflicts, installations, and distribution check`() async throws {
        try await withHost { home, fake, host in
            try fake.onTask(.buildStart, attach: .buildAttach, kind: .build, taskID: "build-task", events: [
                ("log", .object(["line": .string("clang Tweak.m")])),
                ("diagnostic", ApelinCore.JSONValue(encoding: ProjectDiagnostic(code: "project.invalid", severity: .error, message: "unknown member", file: "apelin-project.json", field: "/configurations/Debug/linkerFlags"))),
                ("artifact", ApelinCore.JSONValue(encoding: BuildArtifact(artifactID: "art-1", digest: "sha256:ab", packageID: "wiki.qaq.hello", version: "0.0.1", buildID: "APELIN-42", path: "/tmp/custom.deb"))),
                stateEvent(.succeeded),
            ])
            let built = try await host.build(configuration: .release, bootstrap: "roothide")
            #expect(built.succeeded && built.buildID == "APELIN-42" && built.logExcerpt.contains("clang Tweak.m"))
            #expect(built.artifacts == [ToolBuildArtifact(id: "art-1", kind: .package, name: "custom.deb", digest: "sha256:ab")] && built.diagnostics.map(\.field) == ["/configurations/Debug/linkerFlags", nil])
            #expect(built.diagnostics.last?.severity == .note && built.diagnostics.last?.message.contains("apelin-project.schema.json") == true)

            fake.fail(.buildStart, ApelinError(.denied, "approval required"))
            fake.on(.projectCheck, reply: ProjectCheckResponse(passed: false, diagnostics: [ProjectDiagnostic(code: "project.invalid", severity: .error, message: "bad", field: "/package/id")]))
            do { _ = try await host.build(configuration: .debug); Issue.record("expected refusal") }
            catch let error as ApelinError { #expect(error.message.contains("/package/id: bad") && error.message.contains("apelin-project.schema.json")) }

            fake.on(.projectCheck, reply: ProjectCheckResponse(passed: true, diagnostics: [], buildSystem: .external))
            let dist = try await host.checkDistribution()
            #expect(dist.ready && dist.note?.contains("build script") == true)

            let other = try home.addProject(name: "Clock", id: "p-clock")
            let conflict = InstallConflict(relation: .conflicts, packageID: "com.other", version: "1.0", installationID: "inst-old")
            try fake.onTask(.installPackage, kind: .install, taskID: "tx-c", events: [("conflict", ApelinCore.JSONValue(encoding: conflict)), stateEvent(.failed, "package conflicts")])
            let installed = try await host.install(artifactID: "art-1", artifactDigest: "sha256:00")
            #expect(!installed.succeeded && installed.conflicts == [conflict])

            fake.on(.installationList, reply: InstallationListResponse(installations: [InstallationSummary(installationID: "i1", packageID: "com.clock", version: "1.0", projectID: other.id, installedAt: Date(), removable: true)]))
            #expect(try await host.installations().installations.first?.project == "Clock")
        }
    }

    @Test
    func `confirmLoaded explains targetProcess states and cancels on task stop`() async throws {
        let cases: [(LoadTargetProcess, Bool, String)] = [
            (LoadTargetProcess(runningAtStart: [], startedDuring: [], watchedSeconds: 15), false, "never ran"),
            (LoadTargetProcess(runningAtStart: [12], startedDuring: [], watchedSeconds: 15), true, "already running"),
            (LoadTargetProcess(runningAtStart: [12], startedDuring: [], watchedSeconds: 15), false, "restart it"),
            (LoadTargetProcess(runningAtStart: [], startedDuring: [99], watchedSeconds: 15), true, "started while the call listened (pid 99) and logged the marker"),
            (LoadTargetProcess(runningAtStart: [], startedDuring: [99, 100], watchedSeconds: 15), false, "pids 99, 100"),
        ]
        for (proc, loaded, expected) in cases {
            let sentence = try #require(HostClient.targetProcess("SpringBoard", loaded: loaded, process: proc))
            #expect(sentence.contains(expected), "\(sentence)")
        }

        try await withHost { _, fake, host in
            fake.on(.confirmLoaded, reply: TaskHandle(taskID: TaskID("c-cancel"), kind: .confirmLoaded))
            fake.on(.confirmLoadedAttach, reply: batch("c-cancel", []))
            fake.on(.confirmLoadedCancel, reply: Acknowledged())
            let task = Task { try await host.confirmLoaded(buildID: "b1", target: "SpringBoard", waitSeconds: 60) }
            try await Task.sleep(for: .milliseconds(50)); task.cancel(); _ = await task.result; try await Task.sleep(for: .milliseconds(50))
            #expect(fake.requests(ConfirmLoadedCancelRequest.self).map(\.taskID) == [TaskID("c-cancel")])
        }
    }

    @Test
    func `logs paginate, crashOpen bounds descriptor, screen detects JPEG, UI prose covers wake/unlock/readBack, and runCode handles root/presets`() async throws {
        try await withHost { _, fake, host in
            let logCall = LockedBox(0)
            fake.on(.logStream) { _ in
                if logCall.withValue({ $0 += 1; return $0 }) == 1 {
                    return (batch("ls-1", [("log", .object(["process": .string("SB"), "message": .string("m1")]))]), [])
                }
                return (TaskEventBatch(taskID: TaskID("ls-1"), events: [
                    TaskEvent(seq: EventSeq(2), kind: "log", payload: .object(["process": .string("SB"), "message": .string("m2")])),
                    TaskEvent(seq: EventSeq(3), kind: "log", payload: .object(["process": .string("SB"), "message": .string("m3")])),
                    TaskEvent(seq: EventSeq(4), kind: TaskEvent.stateKind, payload: .object(["state": .string("succeeded")])),
                ], state: .succeeded, lastSeq: EventSeq(4), finished: true), [])
            }
            let logs = try await host.readLogs(process: "SB", subsystem: nil, listenSeconds: 5, limit: 2)
            #expect(logs.entries.map(\.message) == ["m1", "m2"] && logs.truncated)

            fake.on(.crashOpen) { _ in (CrashOpenResponse(descriptor: DescriptorSlot(index: 0), size: 100), [descriptor(holding: Data("0123456789".utf8))]) }
            let crash = try await host.readCrash(reportID: "r1", maxBytes: 4)
            #expect(crash.text == "0123" && crash.truncated)

            fake.on(.captureScreen) { _ in (ApelinProtocol.CaptureScreenResponse(image: DescriptorSlot(index: 0), width: 10, height: 20), [descriptor(holding: Data([0xFF, 0xD8, 0xFF]))]) }
            let shot = try await host.captureScreen(targetID: nil)
            #expect(shot.mimeType == "image/jpeg" && shot.width == 10)

            let tree = HostClient.tree(.object(["pid": .number(42), "elements": .array([
                .object(["identifier": .string("ok"), "role": .string("button"), "label": .string("OK")]),
                .object(["role": .string("button"), "label": .string("Cancel")]),
                .object(["role": .string("view")]),
            ])]))
            #expect(tree.children.map(\.id) == ["ok", "text:Cancel", "index:2"])
            #expect(try HostClient.action(.tapElement(id: "text:Cancel")) == .tapElement(text: "Cancel", identifier: nil))
            #expect(throws: ApelinError.self) { _ = try HostClient.action(.tapElement(id: "index:2")) }

            for (text, expected) in [
                (HostClient.afterWake(ApelinProtocol.UIActionResponse(locked: true)), "Press unlock"),
                (HostClient.afterWake(ApelinProtocol.UIActionResponse(screenOff: true)), "still off"),
                (HostClient.afterUnlock(ApelinProtocol.UIActionResponse(locked: true)), "swipe up"),
                (HostClient.afterUnlock(ApelinProtocol.UIActionResponse(unlockedBy: .passcode)), "passcode saved"),
                (HostClient.afterUnlock(ApelinProtocol.UIActionResponse(unlockedBy: .lockScreen)), "No passcode was needed"),
                (HostClient.readBackMessage(ApelinProtocol.UIActionResponse(typedTextMatches: false)), "No field changed"),
                (HostClient.readBackMessage(ApelinProtocol.UIActionResponse(typedTextMatches: false, fieldValues: ["x"])), "fieldValues"),
            ] {
                #expect(text.contains(expected), "\(text)")
            }

            _ = try await host.runCode(.argv(["id"]), workingDirectory: ".", timeoutSeconds: 10, asRoot: false, approval: .user(requestID: "r", fingerprint: "f"))
            _ = try await host.runCode(.argv(["id"]), workingDirectory: ".", timeoutSeconds: 10, asRoot: true, approval: .user(requestID: "r", fingerprint: "f"))
            #expect(fake.requests(AgentRunCodeRequest.self).map(\.asRoot) == [nil, true])
            fake.fail(.agentRunCode, ApelinError(.denied, "nope", reason: .notAPreset))
            await #expect(throws: HostRefusedPresetError.self) { _ = try await host.runCode(.argv(["ls"]), workingDirectory: ".", timeoutSeconds: 10, approval: .preset("ls")) }
        }
    }

    @Test
    func `GitFailure hints, diff truncation, projectFileNote, and pinned SDK`() async throws {
        let gitCases: [(String, ApelinError.Code, String, String?, String?, Bool, String)] = [
            ("git status", .notFound, "no repo", ApelinError.Reason.notARepository.rawValue, nil, false, "git_init"),
            ("git push", .notFound, "no remote", ApelinError.Reason.noSuchRemote.rawValue, nil, false, "apelin_git_create_repository"),
            ("git fetch", .notFound, "no remote", ApelinError.Reason.noSuchRemote.rawValue, nil, false, "git_remote_set"),
            ("git squash", .conflict, "moved", ApelinError.Reason.headChanged.rawValue, nil, false, "call git_squash again"),
            ("git push", .denied, "401 unauthorized", nil, "github.com", false, "Sign In with GitHub"),
            ("git push", .denied, "403 forbidden", nil, "codeberg.org", false, "apelin_git_save_credential"),
            ("git commit", .badRequest, "missing author", nil, nil, false, "Settings ▸ Git"),
            ("git push", .conflict, "rejected", nil, nil, false, "Fetch and pull first"),
            ("git push", .conflict, "moved", ApelinError.Reason.remoteChanged.rawValue, nil, true, "nothing was pushed"),
            ("git push", .conflict, "moved", ApelinError.Reason.localChanged.rawValue, nil, true, "This branch moved"),
            ("git push", .conflict, "protected", nil, nil, true, "protected branch"),
        ]
        for (op, code, msg, reason, host, forced, expected) in gitCases {
            #expect(GitFailure.describe(op, code: code, message: msg, reason: reason, host: host, forced: forced).message.contains(expected))
        }
        #expect(HostClient.projectFileNote(.repositoryWithProjectID)?.contains("git_status shows it changed") == true && HostClient.projectFileNote(.project) == nil)
        let (cut, truncated) = HostClient.bounded(String(repeating: "line\n", count: 500), bytes: 100)
        #expect(truncated && cut.contains("diff cut"))

        try await withHost { home, fake, host in
            try home.write("apelin-project.json", #"{"environment":{"sdk":{"id":"iPhoneOS18.5"}}}"#)
            fake.on(.sdkList, reply: SDKListResponse(sdks: [
                SDKRecord(id: "iPhoneOS16.5", canonicalName: "iPhoneOS16.5", version: "16.5", path: "/sdks/16", digest: "d1"),
                SDKRecord(id: "iPhoneOS18.5", canonicalName: "iPhoneOS18.5", version: "18.5", path: "/sdks/18", digest: "d2"),
            ]))
            #expect(try await host.registeredSDK(sdkID: nil).sdkID == "iPhoneOS18.5")
        }
    }

    @Test
    func `ConversationReader, SDK branch parsing, catalog fallback, HostDigestLedger, publish/release, placeholders, and tool extensions`() async throws {
        var reader = ConversationReader(afterSeq: 1, byteLimit: 20)
        reader.take(batch("t1", [("prompt", .object(["text": .string("hi")])), ("approvalRequested", .object(["approvalID": .string("a1"), "tool": .string("run_code"), "reason": .string("cmd")])), ("message", .object(["text": .string("1234567890")])), ("message", .object(["text": .string("abcdefghijklmnopqrst")]))]))
        let mid = reader.response(sessionID: "s1", title: "T", timedOut: false)
        #expect(mid.state == .waitingForApproval && mid.pendingApprovals.first?.tool == "shell_run" && mid.truncated && mid.messages.count == 1 && mid.lastSeq == 3)
        reader.take(TaskEventBatch(taskID: TaskID("t1"), events: [TaskEvent(seq: EventSeq(5), kind: TaskEvent.stateKind, payload: .object(["state": .string("succeeded")]))], state: .succeeded, lastSeq: EventSeq(5), finished: true))
        let end = reader.response(sessionID: "s1", title: "T", timedOut: false)
        #expect(end.state == .ended && end.pendingApprovals.isEmpty)
        #expect(HostClient.version(ofBranch: "sdk/iPhoneOS18.5", prefix: "sdk/") == "18.5" && HostClient.version(ofBranch: "main", prefix: "sdk/") == nil)

        try await withHost { home, fake, host in
            try home.write("apelin-project.json", #"{"projectID":"\#(home.project.id)","package":{"id":"com.a.b"}}"#)
            try home.writeBuildArtifact(buildID: "ext-1", packagingDigest: "sha256:pkg1")
            fake.fail(.toolchainCatalog, ApelinError(.unavailable, "offline"))
            #expect(try await host.toolchains().catalogProblem == "offline")

            fake.on(.projectCheck, reply: ProjectCheckResponse(passed: true, diagnostics: [], descriptionDigests: DescriptionDigests(build: "sha256:b1", packaging: "sha256:p1")))
            fake.on(.approvalDigestState, reply: ApprovalDigestStateResponse(baseline: .approved, templateDigest: nil, lastApprovedDigest: "sha256:b1"))
            let ledger = HostDigestLedger(service: ApelinService(transport: fake), projectURL: home.projectURL, dataFolder: home.dataRoot.url)
            #expect(try await ledger.state(of: .build, for: home.project) == DescriptionState(digest: "sha256:b1", baseline: .approved))
            #expect(try await ledger.packagingState(ofArtifact: "ext-1", for: home.project) == DescriptionState(digest: "sha256:pkg1", baseline: .approved))

            let pkgRepo = try home.addProject(name: "Packages", id: "p-repo")
            try home.linkDistribution(fullName: "me/packages", projectID: pkgRepo.id)
            try home.writeBuildArtifact(buildID: "rel-1", bootstrap: "roothide", digest: "sha256:d1")
            let pub = try await host.packagePublication(buildIDs: ["rel-1", "missing"])
            #expect(pub.repository?.fullName == "me/packages" && pub.signedIn == true && pub.builds[0]?.digest == "sha256:d1" && pub.builds[0]?.present == true && pub.builds[1] == nil)

            fake.fail(.distributionPublish, ApelinError(.denied, "no token", reason: .authenticationRequired))
            await #expect(throws: ToolFailure(message: PackagePublish.signInNeeded)) { _ = try await host.publishPackages(PackagePublishApproval(repository: "me/packages", sourceURL: nil, packages: [])) }
            fake.fail(.distributionRelease, ApelinError(.denied, "no token", reason: .authenticationRequired))
            await #expect(throws: ToolFailure(message: PackageRelease.signInNeeded)) { _ = try await host.releasePackages(PackageReleaseApproval(projectID: home.project.id, repository: "me/app", tag: "v1.0", commit: "abc", notes: nil, packages: [])) }

            let createdDir = home.dataRoot.projects.appendingPathComponent("NewApp", isDirectory: true)
            try FileManager.default.createDirectory(at: createdDir, withIntermediateDirectories: true)
            try #"{"projectID":"p-new","kind":"app","package":{"id":"local.apelin.newapp"},"products":[{"id":"NewApp","type":"app","bundleIdentifier":"local.apelin.newapp"}]}"#.write(to: createdDir.appendingPathComponent("apelin-project.json"), atomically: true, encoding: .utf8)
            #expect(try await host.createProject(templateID: "t/app", name: "NewApp").identifierHint?.contains("local.apelin.newapp") == true)

            fake.on(.toolHostCall) { _ in (ToolHostCallResponse(text: "ok", attachments: [ToolHostAttachment(descriptor: DescriptorSlot(index: 0), name: "out.txt", mimeType: "text/plain", byteCount: 2, sha256: "sha256:00")]), [descriptor(holding: Data("hi".utf8))]) }
            let call = try await host.callToolExtension(sessionID: "s1", tool: "dump", arguments: [:], timeoutSeconds: 5)
            #expect(call.text == "ok" && call.files.count == 1 && call.files[0].name == "out.txt")
            call.files.forEach { $0.descriptor.close() }
        }
    }
}
