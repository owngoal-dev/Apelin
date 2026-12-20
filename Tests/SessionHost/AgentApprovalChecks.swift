import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

// Consolidated agent approval tests: ApprovalLedger/relay/eviction/session grants,
// all 13 action-rule suites, shell_run as root, and Ask Before Using the Screen.

private func argvDetail(_ words: [String], key: String = "command") -> JSONValue {
    .object([key: .object(["argv": .object(["_0": .array(words.map(JSONValue.string))])])])
}

func approvalLedgerAndRelayChecks() async throws {
    // MARK: Ledger persistence, removal grants & invalid project IDs

    do {
        let dir = scratch.appendingPathComponent("approvals"); let ledger = ApprovalLedger(directory: dir)
        let template = "sha256:" + String(repeating: "a", count: 64); let changed = "sha256:" + String(repeating: "b", count: 64)
        try await ledger.recordTemplate(template, kind: .build, project: "p-1")
        try await ledger.recordTemplate("sha256:" + String(repeating: "c", count: 64), kind: .build, project: "p-1")
        let (base, before) = try await (ledger.state(of: template, kind: .build, project: "p-1"), ledger.state(of: changed, kind: .build, project: "p-1"))
        try await ledger.recordApproval(changed, kind: .build, project: "p-1")
        let reloaded = ApprovalLedger(directory: dir)
        let (after, pkg, unknownMode) = try await (reloaded.state(of: changed, kind: .build, project: "p-1"), reloaded.state(of: changed, kind: .packaging, project: "p-1"), reloaded.mode(session: "unknown"))
        await reloaded.allowRemoval(installationID: "i", session: "s")
        let (first, second) = await (reloaded.takeRemoval(installationID: "i", session: "s"), reloaded.takeRemoval(installationID: "i", session: "s"))
        check(base.baseline == .matchesTemplate && base.templateDigest == template && before.baseline == .changed && after.baseline == .approved && after.lastApprovedDigest == changed && pkg.baseline == .changed && unknownMode == .confirm && first && !second, "ledger baselines, per-kind persistence, unknown mode and single-use removals")
        await expectErrorAsync("slash in project ID", code: .badRequest) { _ = try await reloaded.state(of: changed, kind: .build, project: "../x") }
    }

    // MARK: shell_run approvals, >1000-event lookup, session grants & cross-project reachability

    do {
        let env = await SessionHostTestEnv.make("agent-approvals", projectID: "p-agent", projectName: "Agent")
        let makeCmd = argvDetail(["make"])
        func canRun(_ e: AgentSessionTable.Entry, _ approval: RunCodeApproval, spec: RunCodeSpec = .argv(["make"]), dir: String = ".") async -> Bool {
            await (try? AgentApprovals.authorize(AgentRunCodeRequest(sessionID: e.sessionID, spec: spec, workingDirectory: dir, approval: approval), entry: e, registry: env.registry, ledger: env.ledger, installRoot: "/")) != nil
        }

        let long = await env.session("agent-long")
        for i in 0 ..< 1200 {
            await env.registry.append(long.task.taskID, kind: "text", payload: .object(["text": .string("\(i)")]))
        }
        let digest = "sha256:" + String(repeating: "d", count: 64)
        await env.askDetail(long, "late-build", tool: "apelin_project_build", key: "descriptionChanged", ["kind": .string("build"), "digest": .string(digest)])
        await env.ask(long, "late-run", tool: "shell_run", detail: makeCmd)
        try await AgentApprovals.recordInLedger(AgentApproveRequest(sessionID: long.sessionID, approvalID: "late-build", decision: .approve), entry: long, registry: env.registry, ledger: env.ledger)
        await env.approve(long, "late-run")
        let (recState, lateOK, lateAgain) = try await (env.ledger.state(of: digest, kind: .build, project: "p-agent"), canRun(long, .user(approvalID: "late-run")), canRun(long, .user(approvalID: "late-run")))
        check(recState.baseline == .approved && lateOK && !lateAgain, "approvals past 1000 events work and spend once")

        let bound = await env.session("agent-bound")
        await env.ask(bound, "for-build", tool: "apelin_project_build"); await env.approve(bound, "for-build")
        await env.approve(bound, "never-asked")
        await env.ask(bound, "make-here", tool: "shell_run", detail: makeCmd); await env.approve(bound, "make-here")
        await env.ask(bound, "no-cmd", tool: "shell_run"); await env.approve(bound, "no-cmd")
        await env.ask(bound, "old-name", tool: "run_code", detail: makeCmd); await env.approve(bound, "old-name")
        for (label, appr, spec, dir) in [
            ("wrong tool", RunCodeApproval.user(approvalID: "for-build"), RunCodeSpec.argv(["make"]), "."),
            ("never asked", .user(approvalID: "never-asked"), .argv(["make"]), "."),
            ("other cmd", .user(approvalID: "make-here"), .argv(["rm", "-rf", "Sources"]), "."),
            ("other dir", .user(approvalID: "make-here"), .argv(["make"]), "Sources"),
            ("missing cmd", .user(approvalID: "no-cmd"), .argv(["make"]), "."),
            ("legacy run_code", .user(approvalID: "old-name"), .argv(["make"]), "."),
        ] {
            let ok = await canRun(bound, appr, spec: spec, dir: dir); check(!ok, "shell_run refuses \(label)")
        }
        let shellText = "make 2>&1 | tail -n 20"
        await env.ask(bound, "piped", tool: "shell_run", detail: .object(["command": .object(["shell": .object(["_0": .string(shellText)])])]))
        await env.approve(bound, "piped")
        let (k1, k2, k3, exactOK, pipedOK) = await (env.kept(bound, "for-build"), env.kept(bound, "never-asked"), env.kept(bound, "make-here"), canRun(bound, .user(approvalID: "make-here")), canRun(bound, .user(approvalID: "piped"), spec: .script(interpreter: "sh", source: shellText)))
        check(k1 && k2 && k3 && exactOK && pipedOK, "refusals keep approvals unspent; exact & shell-text match")

        // Session-scoped grants & cross-project reachability.
        let grant = await env.session("agent-grant")
        let beforeGrant = await canRun(grant, .session)
        await env.ask(grant, "mk-s", tool: "shell_run", detail: makeCmd, sessionScope: true); await env.relay(grant, "mk-s", scope: .session)
        let (gFirst, gRep1, gRep2, gOtherCmd, gOtherDir) = await (canRun(grant, .user(approvalID: "mk-s")), canRun(grant, .session), canRun(grant, .session), canRun(grant, .session, spec: .argv(["make", "install"])), canRun(grant, .session, dir: "Sub"))
        await env.ask(grant, "ls-once", tool: "shell_run", detail: argvDetail(["ls", "-R"]), sessionScope: true); await env.relay(grant, "ls-once", scope: .once)
        _ = await canRun(grant, .user(approvalID: "ls-once"), spec: .argv(["ls", "-R"]))
        let gOnce = await canRun(grant, .session, spec: .argv(["ls", "-R"]))
        await env.ask(grant, "rm-no", tool: "shell_run", detail: argvDetail(["rm", "x"]), sessionScope: false); await env.relay(grant, "rm-no", scope: .session)
        let gUnoffered = await canRun(grant, .session, spec: .argv(["rm", "x"]))
        await env.ask(grant, "cc-ref", tool: "shell_run", detail: argvDetail(["cc", "main.c"]), sessionScope: true); await env.relay(grant, "cc-ref", scope: .session, workerTakesIt: false)
        let gRefused = await canRun(grant, .session, spec: .argv(["cc", "main.c"]))
        await env.table.forgetGrants(grant.sessionID)
        let gClosed = await canRun(grant, .session)
        check(!beforeGrant && gFirst && gRep1 && gRep2 && !gOtherCmd && !gOtherDir && !gOnce && !gUnoffered && !gRefused && !gClosed, "session grants repeat exact cmd+dir and clear on once/unoffered/refused/close")

        let reach = await env.session("agent-reach")
        await env.askDetail(reach, "reach-1", tool: "apelin_conversation_create", key: AgentConversationRules.otherProjectDetail, ["action": .string("create"), "projectID": .string("p-far"), "projectName": .string("Far"), "text": .string("Build it")])
        let r0 = await env.table.mayReach("p-far", session: reach.sessionID)
        await env.relay(reach, "reach-1", workerTakesIt: false)
        let r1 = await env.table.mayReach("p-far", session: reach.sessionID)
        await env.relay(reach, "reach-1", workerTakesIt: true)
        let r2 = await env.table.mayReach("p-far", session: reach.sessionID)
        let open = AgentOpenRequest(projectID: "p-far", projectName: "Far", prompt: "Build it")
        let far = ResolvedProject(id: "p-far", name: "Far", path: scratchPath + "/Far")
        let (s1, s2) = await (AgentApprovals.spend(entry: reach, registry: env.registry) { AgentConversationRules.coversOpen(open, target: far, asked: $0) }, AgentApprovals.spend(entry: reach, registry: env.registry) { AgentConversationRules.coversOpen(open, target: far, asked: $0) })
        await env.table.forgetGrants(reach.sessionID)
        let r3 = await env.table.mayReach("p-far", session: reach.sessionID)
        check(!r0 && !r1 && r2 && s1 && !s2 && !r3, "cross-project reachability granted on accepted relay, spent once and cleared on close")
    }

    // MARK: Relay rollback, concurrent relays & ApprovalLedger cap/eviction restoration

    do {
        let env = await SessionHostTestEnv.make("relay", projectID: "p-relay")
        let entry = await env.session("agent-relay")
        let d = "sha256:" + String(repeating: "e", count: 64)
        await env.askDetail(entry, "r-build", tool: "apelin_project_build", key: "descriptionChanged", ["kind": .string("build"), "digest": .string(d)])
        await env.askDetail(entry, "r-rem", tool: "apelin_project_build", key: "packageRemoval", ["installationID": .string("inst-relay")])

        await env.relay(entry, "r-build", workerTakesIt: false); await env.relay(entry, "r-rem", workerTakesIt: false)
        let (sRef, remRef, decRef) = try await (env.ledger.state(of: d, kind: .build, project: "p-relay"), env.ledger.takeRemoval(installationID: "inst-relay", session: entry.sessionID), env.table.entry(entry.sessionID)?.approvals["r-build"])
        await env.relay(entry, "r-build", workerTakesIt: true); await env.relay(entry, "r-rem", workerTakesIt: true); await env.relay(entry, "r-build", workerTakesIt: false)
        let (sAcc, remAcc) = try await (env.ledger.state(of: d, kind: .build, project: "p-relay"), env.ledger.takeRemoval(installationID: "inst-relay", session: entry.sessionID))
        check(sRef.baseline == .changed && !remRef && decRef == nil && sAcc.baseline == .approved && remAcc, "relay rollback, persistence and idempotent repeat refusal")

        for (tag, ch, secondAccepts, expected) in [("shared", "f", true, ApprovalBaseline.approved), ("unheld", "c", false, .changed)] {
            let dig = "sha256:" + String(repeating: ch, count: 64)
            let a = await env.session("relay-\(tag)-a"); let b = await env.session("relay-\(tag)-b")
            for e in [a, b] {
                await env.askDetail(e, tag, tool: "apelin_project_build", key: "descriptionChanged", ["kind": .string("build"), "digest": .string(dig)])
            }
            _ = try await AgentApprovals.relay(AgentApproveRequest(sessionID: a.sessionID, approvalID: tag, decision: .approve), registry: env.registry, ledger: env.ledger, forward: { _ = await env.relay(b, tag, workerTakesIt: secondAccepts); return false }, accepted: { $0 })
            let state = try await env.ledger.state(of: dig, kind: .build, project: "p-relay")
            check(state.baseline == expected, "concurrent relay (\(tag)) ends \(expected)")
        }

        func makeDigest(_ p: String, _ i: Int) -> String {
            "sha256:" + String(repeating: p, count: 56) + String(format: "%08x", i)
        }
        func filledLedger(_ name: String, prefix: String, project: String) async throws -> ApprovalLedger {
            let l = ApprovalLedger(directory: scratch.appendingPathComponent("evict-\(name)"))
            for i in 0 ..< ApprovalLedger.maximumApprovals {
                if let g = try await l.recordApproval(makeDigest(prefix, i), kind: .build, project: project) {
                    await l.confirmApproval(g)
                }
            }
            return l
        }

        let evLedger = try await filledLedger("restore", prefix: "0", project: "p-evict")
        let evEntry = await env.session("evict-s", project: ResolvedProject(id: "p-evict", name: "Evict", path: scratchPath))
        await env.askDetail(evEntry, "ev-1", tool: "apelin_project_build", key: "descriptionChanged", ["kind": .string("build"), "digest": .string(makeDigest("0", 1000))])
        var pushedOut = false
        _ = try await AgentApprovals.relay(AgentApproveRequest(sessionID: evEntry.sessionID, approvalID: "ev-1", decision: .approve), registry: env.registry, ledger: evLedger, forward: {
            pushedOut = await (try? evLedger.state(of: makeDigest("0", 0), kind: .build, project: "p-evict"))?.baseline == .changed; return false
        }, accepted: { $0 })
        let evRestored = try await ApprovalLedger(directory: scratch.appendingPathComponent("evict-restore")).state(of: makeDigest("0", 0), kind: .build, project: "p-evict")
        let evGone = try await evLedger.state(of: makeDigest("0", 1000), kind: .build, project: "p-evict")
        check(pushedOut && evRestored.baseline == .approved && evRestored.lastApprovedDigest == makeDigest("0", 63) && evGone.baseline == .changed, "withdrawing evictor restores pushed-out digest to disk")

        let pend = try await filledLedger("pending", prefix: "1", project: "p-pend")
        let gA = try await pend.recordApproval(makeDigest("1", 1000), kind: .build, project: "p-pend")
        for i in 2000 ..< 2000 + ApprovalLedger.maximumApprovals - 1 {
            if let g = try await pend.recordApproval(makeDigest("1", i), kind: .build, project: "p-pend") {
                await pend.confirmApproval(g)
            }
        }
        let gB = try await pend.recordApproval(makeDigest("1", 3000), kind: .build, project: "p-pend")
        if let gA {
            try await pend.withdrawApproval(gA)
        }; if let gB {
            try await pend.withdrawApproval(gB)
        }
        let pendAfter = try await pend.state(of: makeDigest("1", 1000), kind: .build, project: "p-pend")
        check(pendAfter.baseline == .changed, "unconfirmed pending digest pushed out is not restored")

        let reapp = try await filledLedger("reapprove", prefix: "2", project: "p-reapp")
        let again = try await reapp.recordApproval(makeDigest("2", 0), kind: .build, project: "p-reapp")
        _ = try await reapp.recordApproval(makeDigest("2", 1000), kind: .build, project: "p-reapp")
        let (re0, re1) = try await (reapp.state(of: makeDigest("2", 0), kind: .build, project: "p-reapp"), reapp.state(of: makeDigest("2", 1), kind: .build, project: "p-reapp"))
        check(again == nil && re0.baseline == .approved && re1.baseline == .changed, "re-approving moves digest to newest end")

        for reverse in [false, true] {
            let l = try await filledLedger(reverse ? "lifo" : "fifo", prefix: "3", project: "p-ord")
            let g1 = try await l.recordApproval(makeDigest("3", 1000), kind: .build, project: "p-ord")
            let g2 = try await l.recordApproval(makeDigest("3", 1001), kind: .build, project: "p-ord")
            for g in (reverse ? [g2, g1] : [g1, g2]).compactMap(\.self) {
                try await l.withdrawApproval(g)
            }
            if let g3 = try await l.recordApproval(makeDigest("3", 2000), kind: .build, project: "p-ord") {
                await l.confirmApproval(g3)
            }
            let (s0, s1) = try await (l.state(of: makeDigest("3", 0), kind: .build, project: "p-ord"), l.state(of: makeDigest("3", 1), kind: .build, project: "p-ord"))
            check(g1?.evicted == makeDigest("3", 0) && g2?.evicted == makeDigest("3", 1) && s0.baseline == .changed && s1.baseline == .approved, "restored evictions preserve age order (reverse=\(reverse))")
        }
    }
}

func agentActionRuleChecks() async throws {
    let env = await SessionHostTestEnv.make("rules")

    // MARK: 1. AgentEnvironmentRules

    do {
        let sourceURL = "https://github.com/owngoal-dev/iOS-SDKs.git"
        let setup = ToolchainSetupRequest(source: .appleCatalog(productID: "082-1"), components: [.c])
        let sdkImport = SDKImportRequest(source: .repository(url: sourceURL, branch: "sdk/iPhoneOS17.5"))
        func auth(_ req: some OperationRequest, _ e: AgentSessionTable.Entry?, desc: Int = 0) async -> ApelinError? {
            guard let wire = try? WireRequest(req) else { return ApelinError(.badRequest, "encode") }
            do { try await AgentEnvironmentRules.authorize(wire, descriptorCount: desc, entry: e, registry: env.registry); return nil }
            catch let e as ApelinError { return e } catch { return ApelinError(.internal, "\(error)") }
        }
        func askSetup(_ e: AgentSessionTable.Entry, _ id: String, product: String = "082-1", comps: [String] = ["c"]) async {
            await env.askDetail(e, id, tool: "apelin_toolchain_setup", key: "toolchainSetup", ["productID": .string(product), "version": .string("16.4"), "components": .array(comps.map(JSONValue.string)), "sizeBytes": .number(1)])
        }
        func askImport(_ e: AgentSessionTable.Entry, _ id: String, branch: String = "sdk/iPhoneOS17.5") async {
            await env.askDetail(e, id, tool: "apelin_sdk_import", key: "sdkImport", ["source": .string("OwnGoal"), "url": .string(sourceURL), "branch": .string(branch), "version": .string("17.5")])
        }

        let strictSetup = await assertApprovalRule("env-setup", env: env, alwaysAsks: false, ask: { await askSetup($0, $1) }, mismatches: [("product", { await askSetup($0, $1, product: "082-2") }), ("components", { await askSetup($0, $1, comps: ["c", "swift"]) }), ("tool", { await askImport($0, $1) })], authorize: { await auth(setup, $0) })
        let strictImport = await assertApprovalRule("env-import", env: env, alwaysAsks: false, ask: { await askImport($0, $1) }, mismatches: [("branch", { await askImport($0, $1, branch: "sdk/iPhoneOS18.5") }), ("tool", { await askSetup($0, $1) })], authorize: { await auth(sdkImport, $0) })
        await askImport(strictImport, "env-denied"); await env.approve(strictImport, "env-denied", decision: .deny)
        let afterDeny = await auth(sdkImport, strictImport)
        check(afterDeny != nil, "denied SDK import lets nothing through")

        let relaxed = await env.session("env-sources-relaxed", mode: .relaxed)
        let (unnamed, fromFile) = await (auth(ToolchainSetupRequest(source: .appleCatalog(productID: nil)), relaxed), auth(ToolchainSetupRequest(source: .package(DescriptorSlot(index: 0))), relaxed, desc: 1))
        check(unnamed != nil && fromFile != nil, "agent toolchain setup requires named catalog product")
        for bad: SDKSource in [.url("https://example.com/s.tar.xz"), .inbox(path: "sdk"), .file(DescriptorSlot(index: 0)), .repository(url: "https://user:token@github.com/owngoal-dev/iOS-SDKs.git", branch: "sdk/iPhoneOS17.5"), .repository(url: sourceURL + "?token=1", branch: "sdk/iPhoneOS17.5"), .repository(url: sourceURL + "#frag", branch: "sdk/iPhoneOS17.5"), .repository(url: "http://github.com/owngoal-dev/iOS-SDKs.git", branch: "sdk/iPhoneOS17.5")] {
            let err = await auth(SDKImportRequest(source: bad), relaxed); check(err != nil, "bad SDK source refused")
        }
        let ownTask = await env.registry.create(kind: .environment, owner: .environment); let otherTask = await env.registry.create(kind: .environment, owner: .environment)
        await env.table.recordStarted(ownTask.taskID, session: strictSetup.sessionID)
        let (owns, foreign, others) = await (env.table.started(ownTask.taskID, session: strictSetup.sessionID), env.table.started(otherTask.taskID, session: strictSetup.sessionID), env.table.started(ownTask.taskID, session: relaxed.sessionID))
        check(owns && !foreign && !others, "started environment task belongs to starting session only")
    }

    // MARK: 2-4. ExternalBuild, ProjectRename & ProjectDelete

    do {
        let debug = BuildStartRequest(projectID: "p-workspace", configuration: .debug)
        func askBuild(_ e: AgentSessionTable.Entry, _ id: String, project: String = "p-workspace", config: String = "debug", bootstrap: String? = nil) async {
            var d: [String: JSONValue] = ["projectID": .string(project), "script": .string("apelin/build.sh"), "configuration": .string(config)]
            d["bootstrap"] = bootstrap.map(JSONValue.string)
            await env.askDetail(e, id, tool: "apelin_project_build", key: AgentExternalBuildRules.detailKey, d)
        }
        let strictExt = await assertApprovalRule("ext-build", env: env, alwaysAsks: true, ask: { await askBuild($0, $1) }, mismatches: [("config", { await askBuild($0, $1, config: "release") }), ("bootstrap", { await askBuild($0, $1, bootstrap: "rootless") }), ("project", { await askBuild($0, $1, project: "p-other") })], authorize: { await AgentExternalBuildRules.authorize(debug, session: $0?.sessionID, registry: env.registry) })
        await askBuild(strictExt, "ext-named", config: "release", bootstrap: "rootless"); await env.approve(strictExt, "ext-named")
        let named = await AgentExternalBuildRules.authorize(BuildStartRequest(projectID: "p-workspace", configuration: .release, bootstrap: .rootless), session: strictExt.sessionID, registry: env.registry)
        check(named == nil, "explicit bootstrap matches matching approval")

        let home = scratchPath + "/proj-rules-home"; let projects = DataFolder(home: home).projects
        for (name, id) in [("Mine", "p-mine"), ("Theirs", "p-theirs")] {
            write(projects.path + "/\(name)/apelin-project.json", #"{"projectID":"\#(id)"}"#)
        }
        let elsewhere = scratchPath + "/proj-rules-elsewhere/Outside"; write(elsewhere + "/apelin-project.json", #"{"projectID":"p-outside"}"#); symlink(elsewhere, projects.path + "/Linked")
        let tempID = UUID().uuidString; write(DataFolder(home: home).root.path + "/Temporary/\(tempID)/apelin-project.json", #"{"projectID":"temporary:\#(tempID)"}"#)

        let mineProj = ResolvedProject(id: "p-mine", name: "Mine", path: projects.path + "/Mine")
        let theirsReq = ProjectRenameRequest(projectID: "p-theirs", displayName: "Weather")
        func askRename(_ e: AgentSessionTable.Entry, _ id: String, displayName: String = "Weather") async {
            await env.askDetail(e, id, tool: "apelin_project_rename", key: AgentProjectRenameRules.detailKey, ["projectID": .string("p-theirs"), "folder": .string("Theirs"), "currentName": .string("Theirs"), "displayName": .string(displayName)])
        }
        let strictRename = await assertApprovalRule("rename", env: env, alwaysAsks: false, project: mineProj, ask: { await askRename($0, $1) }, mismatches: [("displayName", { await askRename($0, $1, displayName: "Rain") })], authorize: { await AgentProjectRenameRules.authorize(theirsReq, session: $0?.sessionID, home: home, registry: env.registry) })
        let (ownR, ownAuto, relAuto, fullAuto, byFolder) = await (
            AgentProjectRenameRules.authorize(ProjectRenameRequest(projectID: "p-mine", displayName: "Clock"), session: strictRename.sessionID, home: home, registry: env.registry),
            AgentProjectRenameRules.authorize(ProjectRenameRequest(projectID: "p-mine", displayName: "Clock", onlyIfAutomatic: true), session: strictRename.sessionID, home: home, registry: env.registry),
            AgentProjectRenameRules.authorize(ProjectRenameRequest(projectID: "p-theirs", displayName: "Weather", onlyIfAutomatic: true), session: "rename-relaxed", home: home, registry: env.registry),
            AgentProjectRenameRules.authorize(ProjectRenameRequest(projectID: "p-theirs", displayName: "Weather", onlyIfAutomatic: true), session: "rename-full", home: home, registry: env.registry),
            AgentProjectRenameRules.authorize(ProjectRenameRequest(projectID: "Theirs", displayName: "Weather"), session: "rename-relaxed", home: home, registry: env.registry),
        )
        check(ownR == nil && ownAuto == nil && relAuto != nil && fullAuto != nil && byFolder != nil, "own project renames freely; automatic rename & folder lookup refused on others")

        let target = try AgentProjectDeleteRules.target(ProjectDeleteRequest(projectID: "p-theirs"), home: home)
        check(target.name == "Theirs" && target.path == projects.path + "/Theirs", "delete resolves real project by ID")
        for (label, req, code) in [
            ("temporary", ProjectDeleteRequest(projectID: "temporary:\(tempID)"), ApelinError.Code.badRequest),
            ("symlink by id", ProjectDeleteRequest(projectID: "p-outside"), .notFound), ("symlink by name", ProjectDeleteRequest(projectID: "p-outside", projectName: "Linked"), .notFound),
            ("id/folder conflict", ProjectDeleteRequest(projectID: "p-theirs", projectName: "Mine"), .conflict),
            ("unknown id", ProjectDeleteRequest(projectID: "p-none"), .notFound), ("empty id", ProjectDeleteRequest(projectID: ""), .badRequest),
        ] {
            expectError("delete target \(label)", code: code) { _ = try AgentProjectDeleteRules.target(req, home: home) }
        }
        check(FileManager.default.fileExists(atPath: elsewhere), "target check deletes nothing")

        func askDel(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "apelin_project_delete", folder: String = "Theirs") async {
            await env.askDetail(e, id, tool: tool, key: AgentProjectDeleteRules.detailKey, ["projectID": .string("p-theirs"), "folder": .string(folder), "displayName": .string("Weather")])
        }
        let strictDel = await assertApprovalRule("delete", env: env, alwaysAsks: false, project: mineProj, ask: { await askDel($0, $1) }, mismatches: [("folder", { await askDel($0, $1, folder: "Mine") }), ("tool", { await askDel($0, $1, tool: "apelin_project_rename") })], authorize: { await AgentProjectDeleteRules.authorize(target, session: $0?.sessionID, registry: env.registry) })
        for id in [strictDel.sessionID, "delete-relaxed", "delete-full"] {
            let own = await AgentProjectDeleteRules.authorize(mineProj, session: id, registry: env.registry)
            check(own?.code == .denied && own?.message.contains("General Chat") == true, "no session deletes own project (\(id))")
        }
        let gen = await env.session("delete-general", mode: .relaxed, project: ResolvedProject(id: "temporary:\(tempID)", name: tempID, path: "/"))
        let genDel = await AgentProjectDeleteRules.authorize(target, session: gen.sessionID, registry: env.registry)
        let openS = await env.session("del-open", mode: .relaxed, project: target); let endedS = await env.session("del-ended", mode: .relaxed, project: target)
        await env.registry.finish(endedS.task.taskID, .succeeded, message: "closed")
        let running = await env.table.running(project: target.id, registry: env.registry).map(\.sessionID)
        check(genDel == nil && running == [openS.sessionID], "General Chat deletes project; running() filters ended sessions")
    }

    // MARK: 5-8. Feedback send/edit, GitHub repo create & issue create

    do {
        let fb = FeedbackSendRequest(title: "Log stops early", body: "Ends before link.")
        func askFB(_ e: AgentSessionTable.Entry, _ id: String, repo: String = FeedbackRules.repository, body: String = "Ends before link.") async {
            await env.askDetail(e, id, tool: "apelin_feedback_send", key: AgentFeedbackRules.detailKey, ["repository": .string(repo), "title": .string(fb.title), "body": .string(body)])
        }
        await assertApprovalRule("feedback-send", env: env, alwaysAsks: false, ask: { await askFB($0, $1) }, mismatches: [("body", { await askFB($0, $1, body: "Other") }), ("repo", { await askFB($0, $1, repo: "someone/else") })], authorize: { await AgentFeedbackRules.authorize(fb, session: $0?.sessionID, registry: env.registry) })

        let edit = FeedbackEditRequest(number: 12, title: nil, body: "Updated body.", expectedTitle: "Log stops early", expectedBody: "Old body.")
        func askEdit(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "apelin_feedback_edit", num: Double = 12, title: String? = nil, body: String = "Updated body.", curBody: String = "Old body.") async {
            var d: [String: JSONValue] = ["repository": .string(FeedbackRules.repository), "number": .number(num), "url": .string("https://github.com/owngoal-dev/Apelin/issues/12"), "body": .string(body), "currentTitle": .string("Log stops early"), "currentBody": .string(curBody)]
            if let title {
                d["title"] = .string(title)
            }
            await env.askDetail(e, id, tool: tool, key: AgentFeedbackRules.editDetailKey, d)
        }
        let strictEdit = await assertApprovalRule("feedback-edit", env: env, alwaysAsks: false, ask: { await askEdit($0, $1) }, mismatches: [("number", { await askEdit($0, $1, num: 13) }), ("body", { await askEdit($0, $1, body: "Other") }), ("title", { await askEdit($0, $1, title: "Changed") }), ("currentBody", { await askEdit($0, $1, curBody: "Stale") }), ("tool", { await askEdit($0, $1, tool: "apelin_feedback_send") })], authorize: { await AgentFeedbackRules.authorize(edit, session: $0?.sessionID, registry: env.registry) })
        let crossSend = await AgentFeedbackRules.authorize(FeedbackSendRequest(title: "Log stops early", body: "Updated body."), session: strictEdit.sessionID, registry: env.registry)
        check(crossSend != nil, "edit approval never authorizes feedbackSend")

        let create = GitRepositoryCreateRequest(name: "clock-tweak", visibility: .private, description: "A clock")
        func askRepo(_ e: AgentSessionTable.Entry, _ id: String, owner: String? = nil, vis: String = "private") async {
            var d: [String: JSONValue] = ["name": .string(create.name), "visibility": .string(vis), "description": .string("A clock")]
            if let owner {
                d["owner"] = .string(owner)
            }
            await env.askDetail(e, id, tool: "apelin_git_create_repository", key: AgentRepositoryCreateRules.detailKey, d)
        }
        await assertApprovalRule("repo-create", env: env, alwaysAsks: false, ask: { await askRepo($0, $1) }, mismatches: [("visibility", { await askRepo($0, $1, vis: "public") }), ("owner", { await askRepo($0, $1, owner: "OwnGoal") })], authorize: { await AgentRepositoryCreateRules.authorize(create, session: $0?.sessionID, registry: env.registry) })

        let issue = GitIssueCreateRequest(repository: "Lakr233/Irisin", title: "Stops at 90%", body: "Stops at 90%.")
        func askIssue(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "apelin_git_create_issue", repo: String = "Lakr233/Irisin", body: String = "Stops at 90%.") async {
            await env.askDetail(e, id, tool: tool, key: AgentIssueCreateRules.detailKey, ["repository": .string(repo), "title": .string(issue.title), "body": .string(body)])
        }
        let strictIssue = await assertApprovalRule("issue-create", env: env, alwaysAsks: false, ask: { await askIssue($0, $1) }, mismatches: [("repo", { await askIssue($0, $1, repo: "owngoal-dev/Apelin") }), ("body", { await askIssue($0, $1, body: "Other") }), ("tool", { await askIssue($0, $1, tool: "apelin_feedback_send") })], authorize: { await AgentIssueCreateRules.authorize(issue, session: $0?.sessionID, registry: env.registry) })
        let crossFB = await AgentFeedbackRules.authorize(FeedbackSendRequest(title: issue.title, body: issue.body), session: strictIssue.sessionID, registry: env.registry)
        check(crossFB != nil, "issue approval never authorizes feedbackSend")

        let fork = GitRepositoryForkRequest(repository: "Lakr233/Irisin", organization: "OwnGoal", name: "Irisin-Fork", defaultBranchOnly: true)
        func askFork(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "apelin_git_fork_repository", repo: String = "Lakr233/Irisin", org: String? = "OwnGoal", name: String? = "Irisin-Fork", defaultOnly: Bool = true) async {
            var d: [String: JSONValue] = ["repository": .string(repo), "defaultBranchOnly": .bool(defaultOnly)]
            if let org {
                d["organization"] = .string(org)
            }
            if let name {
                d["name"] = .string(name)
            }
            await env.askDetail(e, id, tool: tool, key: AgentForkRepositoryRules.detailKey, d)
        }
        await assertApprovalRule("repo-fork", env: env, alwaysAsks: false, ask: { await askFork($0, $1) }, mismatches: [("repo", { await askFork($0, $1, repo: "other/repo") }), ("org", { await askFork($0, $1, org: nil) }), ("name", { await askFork($0, $1, name: "Other") }), ("defaultBranchOnly", { await askFork($0, $1, defaultOnly: false) }), ("tool", { await askFork($0, $1, tool: "apelin_git_create_repository") })], authorize: { await AgentForkRepositoryRules.authorize(fork, session: $0?.sessionID, registry: env.registry) })

        let comment = GitIssueCommentRequest(repository: "owngoal-dev/Apelin", issueNumber: 93, body: "Implemented.")
        func askComment(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "apelin_git_comment_issue", repo: String = "owngoal-dev/Apelin", num: Double = 93, body: String = "Implemented.") async {
            await env.askDetail(e, id, tool: tool, key: AgentIssueCommentRules.detailKey, ["repository": .string(repo), "issueNumber": .number(num), "body": .string(body)])
        }
        await assertApprovalRule("issue-comment", env: env, alwaysAsks: false, ask: { await askComment($0, $1) }, mismatches: [("repo", { await askComment($0, $1, repo: "Lakr233/Irisin") }), ("number", { await askComment($0, $1, num: 94) }), ("body", { await askComment($0, $1, body: "Other") }), ("tool", { await askComment($0, $1, tool: "apelin_git_create_issue") })], authorize: { await AgentIssueCommentRules.authorize(comment, session: $0?.sessionID, registry: env.registry) })

        let dispatch = GitWorkflowRunRequest(repository: "owngoal-dev/Apelin", workflow: "ci.yml", ref: "main", inputs: ["flavor": "roothide"])
        func askDispatch(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "apelin_git_run_workflow", repo: String = "owngoal-dev/Apelin", wf: String = "ci.yml", ref: String = "main", inputs: [String: String]? = ["flavor": "roothide"]) async {
            var d: [String: JSONValue] = ["repository": .string(repo), "workflow": .string(wf), "ref": .string(ref)]
            if let inputs {
                d["inputs"] = .object(inputs.mapValues(JSONValue.string))
            }
            await env.askDetail(e, id, tool: tool, key: AgentWorkflowDispatchRules.detailKey, d)
        }
        await assertApprovalRule("workflow-dispatch", env: env, alwaysAsks: false, ask: { await askDispatch($0, $1) }, mismatches: [("repo", { await askDispatch($0, $1, repo: "other/repo") }), ("workflow", { await askDispatch($0, $1, wf: "release.yml") }), ("ref", { await askDispatch($0, $1, ref: "dev") }), ("inputs", { await askDispatch($0, $1, inputs: ["flavor": "rootless"]) }), ("missing inputs", { await askDispatch($0, $1, inputs: nil) }), ("tool", { await askDispatch($0, $1, tool: "apelin_git_fork_repository") })], authorize: { await AgentWorkflowDispatchRules.authorize(dispatch, session: $0?.sessionID, registry: env.registry) })
    }

    // MARK: 9-11. Force push, Squash & Reset to remote

    do {
        let shaA = String(repeating: "a", count: 40); let shaB = String(repeating: "b", count: 40); let shaC = String(repeating: "c", count: 40)

        let forceProj = ResolvedProject(id: "p-force", name: "Force", path: scratchPath)
        let push = GitPushRequest(projectID: "p-force", branch: "main", forceWithLease: GitPushLease(expectedCommit: shaA, localCommit: shaB))
        func askForce(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "git_push", proj: String = "p-force", remote: String = "origin", branch: String = "main", exp: String = shaA, loc: String = shaB) async {
            await env.askDetail(e, id, tool: tool, key: AgentForcePushRules.detailKey, ["projectID": .string(proj), "remote": .string(remote), "branch": .string(branch), "expectedCommit": .string(exp), "localCommit": .string(loc), "overwritten": .array([]), "overwrittenCount": .number(1)], sessionScope: false)
        }
        await assertApprovalRule("force-push", env: env, alwaysAsks: true, project: forceProj, ask: { await askForce($0, $1) }, mismatches: [("expected", { await askForce($0, $1, exp: shaC) }), ("local", { await askForce($0, $1, loc: shaC) }), ("branch", { await askForce($0, $1, branch: "release") }), ("remote", { await askForce($0, $1, remote: "upstream") }), ("project", { await askForce($0, $1, proj: "p-else") }), ("tool", { await askForce($0, $1, tool: "git_pull") })], authorize: { await AgentForcePushRules.authorize(push, session: $0?.sessionID, registry: env.registry) })
        let (nonForced, noBranch, noLocal) = await (
            AgentForcePushRules.authorize(GitPushRequest(projectID: "p-force", branch: "main"), session: "force-push-relaxed", registry: env.registry),
            AgentForcePushRules.authorize(GitPushRequest(projectID: "p-force", forceWithLease: GitPushLease(expectedCommit: shaA, localCommit: shaB)), session: "force-push-relaxed", registry: env.registry),
            AgentForcePushRules.authorize(GitPushRequest(projectID: "p-force", branch: "main", forceWithLease: GitPushLease(expectedCommit: shaA)), session: "force-push-relaxed", registry: env.registry),
        )
        check(nonForced == nil && noBranch?.code == .badRequest && noLocal?.code == .badRequest, "non-forced push passes; forced push requires branch and localCommit")

        let squashProj = ResolvedProject(id: "p-squash", name: "Squash", path: scratchPath)
        let squash = GitSquashRequest(projectID: "p-squash", base: shaA, message: "Add clock", expectedHead: shaB)
        func askSquash(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "git_squash", proj: String = "p-squash", base: String = shaA, head: String = shaB, msg: String = "Add clock") async {
            await env.askDetail(e, id, tool: tool, key: AgentSquashRules.detailKey, ["projectID": .string(proj), "branch": .string("main"), "base": .string(base), "expectedHead": .string(head), "message": .string(msg), "count": .number(3), "commits": .array([]), "published": .number(0)], sessionScope: false)
        }
        let strictSquash = await assertApprovalRule("squash", env: env, alwaysAsks: false, project: squashProj, ask: { await askSquash($0, $1) }, mismatches: [("base", { await askSquash($0, $1, base: shaC) }), ("head", { await askSquash($0, $1, head: shaC) }), ("message", { await askSquash($0, $1, msg: "Other") }), ("project", { await askSquash($0, $1, proj: "p-else") }), ("tool", { await askSquash($0, $1, tool: "git_commit") })], authorize: { await AgentSquashRules.authorize(squash, session: $0?.sessionID, registry: env.registry) })
        let preview = await AgentSquashRules.authorize(GitSquashRequest(projectID: "p-squash", count: 3, preview: true), session: strictSquash.sessionID, registry: env.registry)
        check(preview == nil, "squash preview bypasses approval")

        let resetProj = ResolvedProject(id: "p-reset", name: "Pineora", path: scratchPath); let url = "https://github.com/owngoal-dev/Pineora.git"
        let reset = GitResetToRemoteRequest(projectID: "p-reset", remote: "origin", branch: "main", expectedRemoteCommit: shaA, expectedHead: shaB, expectedURL: url)
        func askReset(_ e: AgentSessionTable.Entry, _ id: String, tool: String = "git_reset_to_remote", proj: String = "p-reset", rc: String = shaA, h: String = shaB, u: String = url) async {
            await env.askDetail(e, id, tool: tool, key: AgentResetToRemoteRules.detailKey, ["projectID": .string(proj), "remote": .string("origin"), "url": .string(u), "branch": .string("main"), "remoteCommit": .string(rc), "head": .string(h), "unrelatedHistories": .bool(true), "lostCommitCount": .number(3), "projectFile": .string("repositoryWithProjectID")], sessionScope: false)
        }
        let strictReset = await assertApprovalRule("reset", env: env, alwaysAsks: true, project: resetProj, ask: { await askReset($0, $1) }, mismatches: [("remoteCommit", { await askReset($0, $1, rc: shaC) }), ("head", { await askReset($0, $1, h: shaC) }), ("url", { await askReset($0, $1, u: "https://github.com/other/repo.git") }), ("project", { await askReset($0, $1, proj: "p-other") }), ("tool", { await askReset($0, $1, tool: "git_push") })], authorize: { await AgentResetToRemoteRules.authorize(reset, session: $0?.sessionID, registry: env.registry) })
        await askReset(strictReset, "reset-exact-2"); await env.approve(strictReset, "reset-exact-2")
        var noURL = reset; noURL.expectedURL = nil; var noHead = reset; noHead.expectedHead = nil
        let (rNoURL, rNoHead, rExact) = await (AgentResetToRemoteRules.authorize(noURL, session: strictReset.sessionID, registry: env.registry), AgentResetToRemoteRules.authorize(noHead, session: strictReset.sessionID, registry: env.registry), AgentResetToRemoteRules.authorize(reset, session: strictReset.sessionID, registry: env.registry))
        let otherSess = await env.session("reset-other", mode: .full, project: resetProj)
        await askReset(otherSess, "theirs"); await env.approve(otherSess, "theirs")
        let crossSess = await AgentResetToRemoteRules.authorize(reset, session: strictReset.sessionID, registry: env.registry)
        check(rNoURL != nil && rNoHead != nil && rExact == nil && crossSess != nil, "reset requires expectedURL+expectedHead and isolates sessions")
    }

    // MARK: 12-13. Publish, Release & LoadCheckCancelRules

    do {
        let builds = [("b-hide", "iphoneos-arm64e", "a", "p-dist"), ("b-less", "iphoneos-arm64", "b", "p-dist"), ("b-other", "iphoneos-arm64", "c", "p-other")]
        let files = builds.map { "/data/Builds/\($0.3)/\($0.0)/com.example.clock_1.0_\($0.1).deb" }
        let digests = builds.map { "sha256:" + String(repeating: $0.2, count: 64) }
        for (i, b) in builds.enumerated() {
            await env.recordArtifact(id: b.0, path: files[i], digest: digests[i], projectID: b.3)
        }
        let distProj = ResolvedProject(id: "p-dist", name: "Dist", path: scratchPath)

        let pub = DistributionPublishRequest(files: Array(files.prefix(2)), digests: Array(digests.prefix(2)), repository: "someone/packages")
        let pubOne = DistributionPublishRequest(files: [files[0]], digests: [digests[0]], repository: "someone/packages")
        func askPub(_ e: AgentSessionTable.Entry, _ id: String, _ r: DistributionPublishRequest) async {
            let pkgs = zip(r.files, r.digests ?? []).map { JSONValue.object(["file": .string($0), "digest": .string($1), "packageID": .string("com.example.clock")]) }
            await env.askDetail(e, id, tool: "apelin_package_publish", key: AgentPublishRules.detailKey, ["repository": .string(r.repository ?? ""), "packages": .array(pkgs)])
        }
        let strictPub = await assertApprovalRule("publish", env: env, alwaysAsks: false, project: distProj, ask: { await askPub($0, $1, pub) }, mismatches: [("one pkg", { await askPub($0, $1, pubOne) }), ("digests", { await askPub($0, $1, DistributionPublishRequest(files: pub.files, digests: pub.digests?.reversed(), repository: "someone/packages")) }), ("repo", { await askPub($0, $1, DistributionPublishRequest(files: pub.files, digests: pub.digests, repository: "someone/else")) })], authorize: { await AgentPublishRules.authorize(pub, session: $0?.sessionID, registry: env.registry, artifacts: env.artifacts) })
        let (oneStillOK, pubUnbuilt, pubWrongDig, pubBare, pubShort) = await (
            AgentPublishRules.authorize(pubOne, session: strictPub.sessionID, registry: env.registry, artifacts: env.artifacts),
            AgentPublishRules.authorize(DistributionPublishRequest(files: ["/data/Builds/p-dist/hand.deb"], digests: [digests[0]], repository: "someone/packages"), session: "publish-relaxed", registry: env.registry, artifacts: env.artifacts),
            AgentPublishRules.authorize(DistributionPublishRequest(files: [files[0]], digests: [digests[1]], repository: "someone/packages"), session: "publish-full", registry: env.registry, artifacts: env.artifacts),
            AgentPublishRules.authorize(DistributionPublishRequest(files: pub.files), session: "publish-relaxed", registry: env.registry, artifacts: env.artifacts),
            AgentPublishRules.authorize(DistributionPublishRequest(files: pub.files, digests: [digests[0]], repository: "someone/packages"), session: "publish-relaxed", registry: env.registry, artifacts: env.artifacts),
        )
        check(oneStillOK == nil && pubUnbuilt?.code == .denied && pubWrongDig?.code == .denied && pubBare?.code == .badRequest && pubShort?.code == .badRequest, "publish enforces built artifacts, matching digests and required fields")

        let commit = String(repeating: "d", count: 40)
        func rel(_ idx: [Int] = [0, 1], proj: String = "p-dist", repo: String = "someone/clock", tag: String? = "v1.0", commit c: String? = commit, notes: String? = nil, dig: [String]? = nil) -> DistributionReleaseRequest {
            DistributionReleaseRequest(projectID: proj, repository: repo, files: idx.map { files[$0] }, digests: dig ?? idx.map { digests[$0] }, tag: tag, commit: c, notes: notes)
        }
        func askRel(_ e: AgentSessionTable.Entry, _ id: String, _ r: DistributionReleaseRequest) async {
            let pkgs = zip(r.files, r.digests).map { JSONValue.object(["file": .string($0), "digest": .string($1), "packageID": .string("com.example.clock")]) }
            var d: [String: JSONValue] = ["projectID": .string(r.projectID), "repository": .string(r.repository), "tag": .string(r.tag ?? ""), "commit": .string(r.commit ?? ""), "packages": .array(pkgs)]
            d["notes"] = r.notes.map(JSONValue.string)
            await env.askDetail(e, id, tool: "apelin_package_release", key: AgentReleaseRules.detailKey, d)
        }
        await assertApprovalRule("release", env: env, alwaysAsks: false, project: distProj, ask: { await askRel($0, $1, rel()) }, mismatches: [("one pkg", { await askRel($0, $1, rel([0])) }), ("repo", { await askRel($0, $1, rel(repo: "someone/else")) }), ("tag", { await askRel($0, $1, rel(tag: "v1.1")) }), ("commit", { await askRel($0, $1, rel(commit: String(repeating: "e", count: 40))) }), ("notes", { await askRel($0, $1, rel(notes: "Other")) }), ("digests", { await askRel($0, $1, rel(dig: Array(digests.prefix(2).reversed()))) })], authorize: { await AgentReleaseRules.authorize(rel(), session: $0?.sessionID, registry: env.registry, artifacts: env.artifacts) })
        for (label, req, sess, code) in [
            ("unbuilt", DistributionReleaseRequest(projectID: "p-dist", repository: "someone/clock", files: ["/data/Builds/p-dist/hand.deb"], digests: [digests[0]], tag: "v1.0", commit: commit), "release-relaxed", ApelinError.Code.denied),
            ("wrong digest", rel([0], dig: [digests[1]]), "release-full", .denied), ("other project's build", rel([2]), "release-full", .denied),
            ("other project", rel(proj: "p-other"), "release-full", .denied), ("no tag", rel(tag: nil), "release-relaxed", .badRequest), ("no commit", rel(commit: nil), "release-relaxed", .badRequest),
        ] {
            let err = await AgentReleaseRules.authorize(req, session: sess, registry: env.registry, artifacts: env.artifacts)
            check(err?.code == code, "release rejects \(label)")
        }

        _ = await env.session("lc-a"); _ = await env.session("lc-b")
        let ownCheck = await env.registry.create(kind: .confirmLoaded, owner: .diagnostics); let ownBuild = await env.registry.create(kind: .build, owner: .build); let appCheck = await env.registry.create(kind: .confirmLoaded, owner: .diagnostics)
        await env.table.recordStarted(ownCheck.taskID, session: "lc-a"); await env.table.recordStarted(ownBuild.taskID, session: "lc-a")
        for (label, id, caller, expected): (String, TaskID, Caller, ApelinError.Code?) in [
            ("own agent cancels check", ownCheck.taskID, .worker(.agent, instance: "lc-a"), nil), ("other session denied", ownCheck.taskID, .worker(.agent, instance: "lc-b"), .denied),
            ("unnamed agent denied", ownCheck.taskID, .worker(.agent, instance: nil), .denied), ("app check denied to agent", appCheck.taskID, .worker(.agent, instance: "lc-a"), .denied),
            ("agent build badRequest", ownBuild.taskID, .worker(.agent, instance: "lc-a"), .badRequest), ("app cancels check", appCheck.taskID, .app, nil),
            ("app build badRequest", ownBuild.taskID, .app, .badRequest), ("missing notFound", TaskID("no-such-task"), .app, .notFound),
        ] {
            let err = await LoadCheckCancelRules.refusal(ConfirmLoadedCancelRequest(taskID: id), caller: caller, registry: env.registry)
            check(err?.code == expected, "loadCheckCancel: \(label)")
        }
    }
}

func rootRunChecks() async {
    let env = await SessionHostTestEnv.make("root", projectID: "p-root", projectName: "Root")
    let install = ["irisin-cli", "install", "--yes", "mobilesubstrate"]
    func setMode(_ mode: ApprovalMode, _ id: String) async {
        await env.table.setMode(mode, session: id); await env.ledger.setMode(mode, session: id)
    }
    func ask(_ e: AgentSessionTable.Entry, _ id: String, _ words: [String] = install, root: Bool, scope: Bool = false, dir: String = ".") async {
        await env.ask(e, id, tool: "shell_run", detail: argvDetail(words, key: root ? RunCodeApproval.rootCommandDetail : "command"), workingDirectory: dir, sessionScope: scope)
    }
    func who(_ e: AgentSessionTable.Entry, _ words: [String] = install, _ approval: RunCodeApproval, root: Bool = true, dir: String = ".") async -> AgentRunCode.Identity? {
        let cur = await env.table.entry(e.sessionID) ?? e
        return try? await AgentApprovals.authorize(AgentRunCodeRequest(sessionID: e.sessionID, spec: .argv(words), workingDirectory: dir, approval: approval, asRoot: root ? true : nil), entry: cur, registry: env.registry, ledger: env.ledger, installRoot: "/")
    }

    let strict = await env.session("root-strict", syncLedger: true)
    for ev: RunCodeApproval in [.relaxed, .preset("ls"), .session, .user(approvalID: "never-asked")] {
        let r = await who(strict, ["ls"], ev); check(r == nil, "Strict refuses root on \(ev)")
    }
    await ask(strict, "plain", root: false); await env.relay(strict, "plain", ownerVerified: true)
    let (plainForRoot, plainKept) = await (who(strict, install, .user(approvalID: "plain")), env.kept(strict, "plain"))
    await ask(strict, "r1", root: true)
    let (noCheck, badCheck, r1Kept, denyOK) = await (env.relay(strict, "r1", ownerVerified: nil), env.relay(strict, "r1", ownerVerified: false), env.kept(strict, "r1"), env.relay(strict, "r1", decision: .deny))
    check(plainForRoot == nil && plainKept && !noCheck && !badCheck && !r1Kept && denyOK, "mobile card refused for root; root requires ownerVerified==true; deny does not")

    await ask(strict, "r2", root: true); await env.relay(strict, "r2", ownerVerified: true)
    let (badCmd, badDir, badMob, r2Kept, r2OK, r2Again) = await (who(strict, ["irisin-cli", "remove", "--yes", "mobilesubstrate"], .user(approvalID: "r2")), who(strict, install, .user(approvalID: "r2"), dir: "Sources"), who(strict, install, .user(approvalID: "r2"), root: false), env.kept(strict, "r2"), who(strict, install, .user(approvalID: "r2")), who(strict, install, .user(approvalID: "r2")))
    await ask(strict, "r-sess", root: true, scope: true); await env.relay(strict, "r-sess", scope: .session, ownerVerified: true)
    let grantsAfterRoot = await env.table.entry(strict.sessionID)?.runCodeGrants ?? []
    await ask(strict, "m-sess", root: false, scope: true); await env.relay(strict, "m-sess", scope: .session, ownerVerified: true)
    let (mobGrant, rootGrant) = await (who(strict, install, .session, root: false), who(strict, install, .session, root: true))
    await ask(strict, "r-ref", root: true); await env.relay(strict, "r-ref", ownerVerified: true, workerTakesIt: false)
    let refRun = await who(strict, install, .user(approvalID: "r-ref"))
    check(badCmd == nil && badDir == nil && badMob == nil && r2Kept && r2OK == .root && r2Again == nil && grantsAfterRoot.isEmpty && mobGrant == .mobile(preset: nil) && rootGrant == nil && refRun == nil, "root approval exact, single-use, no session grant or refused relay")

    let relaxed = await env.session("root-relaxed", mode: .relaxed, syncLedger: true)
    let (relMob, relRootUnasked) = await (who(relaxed, install, .relaxed, root: false), who(relaxed, install, .relaxed))
    await ask(relaxed, "rel-r", root: true); await env.relay(relaxed, "rel-r", ownerVerified: true)
    let relRootOK = await who(relaxed, install, .user(approvalID: "rel-r"))
    let full = await env.session("root-full", mode: .full, syncLedger: true)
    let (fRoot, fMob) = await (who(full, install, .relaxed), who(full, ["make"], .relaxed, root: false))
    await env.ledger.setMode(.confirm, session: full.sessionID); let fDisagree = await who(full, install, .relaxed)
    await env.ledger.forgetSession(full.sessionID); let fForgot = await who(full, install, .relaxed)
    await setMode(.full, full.sessionID); let fBack = await who(full, install, .relaxed)
    await setMode(.confirm, full.sessionID); let fLeftC = await who(full, install, .relaxed)
    await setMode(.relaxed, full.sessionID); let fLeftR = await who(full, install, .relaxed)
    check(relMob == .mobile(preset: nil) && relRootUnasked == nil && relRootOK == .root && fRoot == .root && fMob == .mobile(preset: nil) && fDisagree == nil && fForgot == nil && fBack == .root && fLeftC == nil && fLeftR == nil, "Relaxed asks for root; Full requires table+ledger agreement & honors switches")

    let closing = await env.session("root-closing", syncLedger: true); await ask(closing, "rc", root: true); await env.relay(closing, "rc", ownerVerified: true); await env.table.forgetGrants(closing.sessionID)
    let reopened = await env.session("root-reopen", syncLedger: true); await ask(reopened, "rr", root: true); await env.relay(reopened, "rr", ownerVerified: true)
    await env.table.add(AgentSessionTable.Entry(sessionID: reopened.sessionID, task: reopened.task, project: reopened.project, mode: .confirm, createdAt: Date()))
    let restarted = await env.session("root-restart", mode: .full, syncLedger: true); let freshLedger = ApprovalLedger(directory: scratch.appendingPathComponent("root-fresh-ledger"))
    let ended = await env.session("root-ended", mode: .full, syncLedger: true); await env.registry.finish(ended.task.taskID, .succeeded, message: "closed")
    let (afterForget, afterReopen, afterRestart, freshMode, endedRoot, endedMob) = await (
        who(closing, install, .user(approvalID: "rc")), who(reopened, install, .user(approvalID: "rr")),
        try? AgentApprovals.authorize(AgentRunCodeRequest(sessionID: restarted.sessionID, spec: .argv(install), approval: .relaxed, asRoot: true), entry: restarted, registry: env.registry, ledger: freshLedger, installRoot: "/"),
        freshLedger.mode(session: restarted.sessionID), who(ended, install, .relaxed), who(ended, ["make"], .relaxed, root: false),
    )
    check(afterForget == nil && afterReopen == nil && afterRestart == nil && freshMode == .confirm && endedRoot == nil && endedMob == .mobile(preset: nil), "close/reopen/restart/ended task all block root")

    let mobFull = await env.session("root-mob-full", mode: .full, syncLedger: true)
    let legacy = try? JSONCoding.decode(AgentRunCodeRequest.self, from: Data(#"{"sessionID":"root-mob-full","spec":{"argv":{"_0":["make"]}},"workingDirectory":".","timeoutSeconds":120,"approval":{"relaxed":{}}}"#.utf8))
    let (nilFlag, falseFlag, legacyWho) = await (
        try? AgentApprovals.authorize(AgentRunCodeRequest(sessionID: mobFull.sessionID, spec: .argv(["make"]), approval: .relaxed, asRoot: nil), entry: mobFull, registry: env.registry, ledger: env.ledger, installRoot: "/"),
        try? AgentApprovals.authorize(AgentRunCodeRequest(sessionID: mobFull.sessionID, spec: .argv(["make"]), approval: .relaxed, asRoot: false), entry: mobFull, registry: env.registry, ledger: env.ledger, installRoot: "/"),
        legacy.asyncMap { try? await AgentApprovals.authorize($0, entry: mobFull, registry: env.registry, ledger: env.ledger, installRoot: "/") },
    )
    check(nilFlag == .mobile(preset: nil) && falseFlag == .mobile(preset: nil) && legacy?.asRoot == nil && legacyWho == .mobile(preset: nil), "absent/false/legacy asRoot runs mobile in Full")
    for mode: ApprovalMode in [.confirm, .relaxed, .full] {
        let e = await env.session("root-never-\(mode.rawValue)", mode: mode, syncLedger: true)
        await ask(e, "nr", root: true); await env.relay(e, "nr", ownerVerified: true)
        for ev: RunCodeApproval in [.relaxed, .preset("ls"), .session, .user(approvalID: "nr")] {
            let r = await who(e, install, ev, root: false); check(r != .root, "\(mode) without asRoot never root on \(ev)")
        }
        let still = await env.kept(e, "nr"); check(still, "\(mode): unused root card unspent")
    }

    let norm = await env.session("root-norm", syncLedger: true)
    await ask(norm, "n-dot", root: true, dir: "."); await env.relay(norm, "n-dot", ownerVerified: true)
    await ask(norm, "n-src", root: true, dir: "Sources"); await env.relay(norm, "n-src", ownerVerified: true)
    let (normEmpty, normBad, normGood) = await (who(norm, install, .user(approvalID: "n-dot"), dir: ""), who(norm, install, .user(approvalID: "n-src"), dir: "Build"), who(norm, install, .user(approvalID: "n-src"), dir: "Sources"))
    check(normEmpty == .root && normBad == nil && normGood == .root, "root dir matching normalizes '.'/'' and rejects mismatch")

    let wire = await env.session("root-wire", syncLedger: true)
    for (i, shape) in [
        (#"{"argv":{"_0":["irisin-cli","install","--yes","x"]}}"#, RunCodeSpec.argv(["irisin-cli", "install", "--yes", "x"])),
        (#"{"shell":{"_0":"irisin-cli install --yes x | tee log"}}"#, .script(interpreter: "sh", source: "irisin-cli install --yes x | tee log")),
        (#"{"script":{"interpreter":"python3","source":"print(1)"}}"#, .script(interpreter: "python3", source: "print(1)")),
    ].enumerated() {
        await env.ask(wire, "w-\(i)", tool: "shell_run", detail: .object([RunCodeApproval.rootCommandDetail: json(shape.0)])); await env.approve(wire, "w-\(i)")
        let cur = await env.table.entry(wire.sessionID) ?? wire
        let r = try? await AgentApprovals.authorize(AgentRunCodeRequest(sessionID: wire.sessionID, spec: shape.1, approval: .user(approvalID: "w-\(i)"), asRoot: true), entry: cur, registry: env.registry, ledger: env.ledger, installRoot: "/")
        check(r == .root, "root wire shape \(i) matches")
    }

    var track = AgentNoticeTrack(sessionID: "0b9d3c1e-6a64-4c2f-9d3e-2f1a7c5b8e11")
    let rn = track.take("approvalRequested", payload: .object(["approvalID": .string("r"), "tool": .string("shell_run"), "detail": argvDetail(install, key: RunCodeApproval.rootCommandDetail)]), title: "Install", posted: .init())
    let pn = track.take("approvalRequested", payload: .object(["approvalID": .string("p"), "tool": .string("shell_run"), "detail": argvDetail(install)]), title: "Install", posted: .init())
    let rootEnv = AgentRunCode.environment(preset: nil, project: env.project, installRoot: "/", home: "/var/mobile", asRoot: true)
    let mobEnv = AgentRunCode.environment(preset: nil, project: env.project, installRoot: "/", home: "/var/mobile")
    check(rn?.subtitle == .key("Root Approval Required") && pn?.subtitle == .key("Approval Required") && Set(rootEnv).subtracting(mobEnv) == ["HOME=\(AgentRunCode.rootHome)"] && Set(mobEnv).subtracting(rootEnv) == ["HOME=/var/mobile"] && rootEnv.contains("APELIN_PROJECT_ROOT=\(scratchPath)"), "root banner subtitle and HOME-only env diff")

    func runRoot(_ id: String, _ spec: RunCodeSpec, dir: String = ".", timeout: Int = 10) async -> AgentRunCodeResponse? {
        try? await AgentRunCode.run(AgentRunCodeRequest(sessionID: id, spec: spec, workingDirectory: dir, timeoutSeconds: timeout, approval: .relaxed, asRoot: true), as: .root, project: env.project, installRoot: "/", home: NSHomeDirectory(), stopsSeen: 0)
    }
    let (idResp, timed, escaped, ranged, loud) = await (
        runRoot("root-id", .argv(["id", "-u"])), runRoot("root-to", .argv(["sleep", "5"]), timeout: 1),
        runRoot("root-esc", .argv(["id"]), dir: "../.."), runRoot("root-rng", .argv(["id"]), timeout: 99999),
        runRoot("root-loud", .script(interpreter: "sh", source: "yes x | head -c 400000")),
    )
    check(idResp?.exitCode == 0 && idResp?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == String(geteuid()) && timed?.timedOut == true && timed?.exitCode == -1 && escaped == nil && ranged == nil && loud?.truncated == true && loud?.stdout.utf8.count == 256 * 1024, "root run spawns as host uid and enforces timeout, boundary, range and 256 KiB cap")
}

func screenConsentChecks() async {
    let env = await SessionHostTestEnv.make("screen", projectID: "p-screen", projectName: "Screen")

    let oldOpen = try? JSONCoding.decode(AgentOpenRequest.self, from: Data(#"{"approvalMode":"relaxed"}"#.utf8))
    let oldPrompt = try? JSONCoding.decode(AgentPromptRequest.self, from: Data(#"{"sessionID":"s","text":"hi"}"#.utf8))
    check(ScreenConsent.asks(nil) && ScreenConsent.asks(true) && !ScreenConsent.asks(false) && oldOpen != nil && ScreenConsent.asks(oldOpen?.asksBeforeScreen) && oldPrompt != nil && oldPrompt?.asksBeforeScreen == nil, "ScreenConsent wire defaults")

    let screenSpecs: [RunCodeSpec] = [.argv(["icli", "url", "open", "https://example.com"]), .argv(["/var/jb/usr/bin/icli", "screen", "info"]), .argv(["ICLI", "--help"]), .argv(["env", "icli", "app", "list"]), .argv(["sh", "-c", "icli app launch com.apple.Preferences"]), .argv(["uiopen", "https://example.com"]), .argv(["uishoot"]), .script(interpreter: "sh", source: "x=$(icli screen info); echo \"$x\""), .script(interpreter: "python3", source: "import subprocess\nsubprocess.run([\"icli\", \"input\", \"type\", \"hi\"])")]
    let plainSpecs: [RunCodeSpec] = [.argv(["ls", "-la"]), .argv(["make", "all"]), .argv(["musicli"]), .argv(["cat", "Sources/iclient.c"]), .script(interpreter: "sh", source: "echo publicli")]
    check(screenSpecs.allSatisfy(ScreenConsent.usesScreen) && plainSpecs.allSatisfy { !ScreenConsent.usesScreen($0) }, "ScreenConsent.usesScreen classifies commands")

    let treeDetail = json(#"{"screenControl":{"operation":"readUITree","request":{}}}"#)
    let prefsDetail = json(#"{"screenControl":{"operation":"readUITree","request":{"targetID":"com.apple.Preferences"}}}"#)
    let tapDetail = json(#"{"screenControl":{"operation":"uiAction","request":{"action":{"tap":{"x":10,"y":20.5}}}}}"#)
    let openURL = ["icli", "url", "open", "https://example.com"]
    let openDetail = json(#"{"command":{"argv":{"_0":["icli","url","open","https://example.com"]}},"screenControl":{"operation":"agentRunCode"}}"#)
    let rootDetail = json(#"{"rootCommand":{"argv":{"_0":["icli","url","open","https://example.com"]}},"screenControl":{"operation":"agentRunCode"}}"#)
    let plainDetail = json(#"{"command":{"argv":{"_0":["icli","url","open","https://example.com"]}}}"#)
    let shellDetail = json(#"{"command":{"shell":{"_0":"icli screen info | head"}},"screenControl":{"operation":"agentRunCode"}}"#)

    func askAndRelay(_ e: AgentSessionTable.Entry, _ id: String, tool: AgentToolName, detail: JSONValue, ownerVerified: Bool? = nil) async {
        await env.ask(e, id, tool: tool.rawValue, detail: detail, sessionScope: false)
        await env.relay(e, id, ownerVerified: ownerVerified)
    }
    func passes(_ req: some OperationRequest, from e: AgentSessionTable.Entry, caller: Caller? = nil) async -> Bool {
        guard let wire = try? WireRequest(req) else { return false }
        return await AgentScreenRules.authorize(wire, caller: caller ?? .worker(.agent, instance: e.sessionID), registry: env.registry) == nil
    }
    func runID(_ e: AgentSessionTable.Entry, _ spec: RunCodeSpec, _ approval: RunCodeApproval, root: Bool = false, dir: String = ".") async -> AgentRunCode.Identity? {
        let cur = await env.table.entry(e.sessionID) ?? e
        return try? await AgentApprovals.authorize(AgentRunCodeRequest(sessionID: e.sessionID, spec: spec, workingDirectory: dir, approval: approval, asRoot: root ? true : nil), entry: cur, registry: env.registry, ledger: env.ledger, installRoot: "/")
    }

    let tree = ReadUITreeRequest(); let tap = UIActionRequest(action: .tap(x: 10, y: 20.5)); let openSpec = RunCodeSpec.argv(openURL)
    for mode: ApprovalMode in [.confirm, .relaxed, .full] {
        let e = await env.session("scr-\(mode.rawValue)", mode: mode, syncLedger: true)
        let (uTree, uTap) = await (passes(tree, from: e), passes(tap, from: e))
        await askAndRelay(e, "tree", tool: .screenReadTree, detail: treeDetail)
        let (badTgt, badOp, kTree, okTree, repTree) = await (passes(ReadUITreeRequest(targetID: "com.apple.Preferences"), from: e), passes(tap, from: e), env.kept(e, "tree"), passes(tree, from: e), passes(tree, from: e))
        await askAndRelay(e, "prefs", tool: .screenReadTree, detail: prefsDetail)
        let namedOK = await passes(ReadUITreeRequest(targetID: "com.apple.Preferences"), from: e)
        await askAndRelay(e, "tap", tool: .screenInteract, detail: tapDetail)
        let (badXY, badApp, badAct, okTap, repTap) = await (passes(UIActionRequest(action: .tap(x: 10, y: 21)), from: e), passes(UIActionRequest(targetID: "com.apple.mobilesafari", action: .tap(x: 10, y: 20.5)), from: e), passes(UIActionRequest(action: .type(text: "hi")), from: e), passes(tap, from: e), passes(tap, from: e))
        await askAndRelay(e, "tap2", tool: .screenInteract, detail: tapDetail)
        let scopedTap = await passes(UIActionRequest(action: .tap(x: 10, y: 20.5), refusedBundleIDs: ["x"]), from: e)
        check(!uTree && !uTap && !badTgt && !badOp && kTree && okTree && !repTree && namedOK && !badXY && !badApp && !badAct && okTap && !repTap && scopedTap, "\(mode): readUITree and uiAction exact, once and ignore refusedBundleIDs")

        for ev: RunCodeApproval in [.relaxed, .preset("ls"), .session, .user(approvalID: "never-asked")] {
            let r = await runID(e, openSpec, ev); check(r == nil, "\(mode): icli refused on \(ev)")
        }
        await askAndRelay(e, "plain", tool: .shellRun, detail: plainDetail)
        let (plainRun, plainKept) = await (runID(e, openSpec, .user(approvalID: "plain")), env.kept(e, "plain"))
        await askAndRelay(e, "open", tool: .shellRun, detail: openDetail)
        let (badCmd, badDir, badRoot, kOpen, okOpen, repOpen) = await (runID(e, .argv(["icli", "url", "open", "https://example.org"]), .user(approvalID: "open")), runID(e, openSpec, .user(approvalID: "open"), dir: "Sources"), runID(e, openSpec, .user(approvalID: "open"), root: true), env.kept(e, "open"), runID(e, openSpec, .user(approvalID: "open")), runID(e, openSpec, .user(approvalID: "open")))
        await askAndRelay(e, "sh", tool: .shellRun, detail: shellDetail)
        let (shOK, makeOK) = await (runID(e, .script(interpreter: "sh", source: "icli screen info | head"), .user(approvalID: "sh")), runID(e, .argv(["make"]), mode.asks ? .user(approvalID: "never-asked") : .relaxed))
        check(plainRun == nil && plainKept && badCmd == nil && badDir == nil && badRoot == nil && kOpen && okOpen == .mobile(preset: nil) && repOpen == nil && shOK == .mobile(preset: nil) && ((makeOK == nil) == mode.asks), "\(mode): icli shell_run requires screen-marked exact card; plain commands obey mode")
    }

    let mixed = await env.session("scr-mixed", mode: .relaxed)
    await askAndRelay(mixed, "wt", tool: .screenInteract, detail: treeDetail)
    await askAndRelay(mixed, "nm", tool: .screenReadTree, detail: .object([:]))
    let (wtPass, appPass, noSessPass) = await (passes(tree, from: mixed), passes(tree, from: mixed, caller: .app), passes(tree, from: mixed, caller: .worker(.agent, instance: "none")))
    let off = await env.session("scr-off", mode: .relaxed, asks: false)
    let (offTree, offTap, offIcli) = await (passes(tree, from: off), passes(tap, from: off), runID(off, openSpec, .relaxed))
    await env.table.setAsksBeforeScreen(true, session: off.sessionID); let onAgain = await passes(tree, from: off)
    await env.table.setAsksBeforeScreen(false, session: off.sessionID); let offAgain = await passes(tree, from: off)
    let strictOff = await env.session("scr-strict-off", mode: .confirm, asks: false)
    await askAndRelay(strictOff, "plain", tool: .shellRun, detail: plainDetail)
    let strictOffOK = await runID(strictOff, openSpec, .user(approvalID: "plain"))
    let fullRoot = await env.session("scr-full-root", mode: .full, syncLedger: true)
    let frUnasked = await runID(fullRoot, openSpec, .relaxed, root: true)
    await env.ask(fullRoot, "fr", tool: AgentToolName.shellRun.rawValue, detail: rootDetail)
    let frUnverified = await env.relay(fullRoot, "fr")
    await env.relay(fullRoot, "fr", ownerVerified: true)
    let (frMob, frRoot) = await (runID(fullRoot, openSpec, .user(approvalID: "fr"), root: false), runID(fullRoot, openSpec, .user(approvalID: "fr"), root: true))
    let closing = await env.session("scr-close", mode: .relaxed)
    await askAndRelay(closing, "c", tool: .shellRun, detail: openDetail); await env.table.forgetGrants(closing.sessionID)
    let afterClose = await runID(closing, openSpec, .user(approvalID: "c"))
    let c1 = try? AgentConversationRules.childOpen(AgentOpenRequest(approvalMode: .relaxed, asksBeforeScreen: false, prompt: "go"), opener: mixed, target: env.project)
    let c2 = try? AgentConversationRules.childOpen(AgentOpenRequest(approvalMode: .relaxed, asksBeforeScreen: true, prompt: "go"), opener: off, target: env.project)
    let p1 = try? AgentConversationRules.childPrompt(AgentPromptRequest(sessionID: off.sessionID, text: "go", asksBeforeScreen: false), sender: mixed, target: off, descriptorCount: 0)
    let pApp = AgentConversationRules.appPrompt(AgentPromptRequest(sessionID: off.sessionID, text: "go", asksBeforeScreen: false))
    check(!wtPass && appPass && !noSessPass && offTree && offTap && offIcli == .mobile(preset: nil) && !onAgain && offAgain && strictOffOK == .mobile(preset: nil) && frUnasked == nil && !frUnverified && frMob == nil && frRoot == .root && afterClose == nil && c1?.asksBeforeScreen == true && c2?.asksBeforeScreen == false && p1 != nil && p1?.asksBeforeScreen == nil && pApp.asksBeforeScreen == false, "screen consent toggles, app bypass, root icli, close cleanup and conversation inheritance")

    // Issue #121: agentUpdatePolicy is app-only and descendant lookup reaches nested child chats
    check(CallerPolicy.allows(.app, .agentUpdatePolicy) && !CallerPolicy.allows(.worker(.agent, instance: "s"), .agentUpdatePolicy), "agentUpdatePolicy is restricted to app caller")
    let rootSess = await env.session("pol-root", mode: .relaxed, asks: true)
    let childSess = await env.session("pol-child", mode: .relaxed, asks: true, parent: rootSess.sessionID, depth: 1)
    let grandSess = await env.session("pol-grand", mode: .relaxed, asks: true, parent: childSess.sessionID, depth: 2)
    let descendants = await Set(env.table.descendantSessionIDs(of: rootSess.sessionID))
    check(descendants == [childSess.sessionID, grandSess.sessionID], "descendantSessionIDs collects nested child chats")
}

private extension Optional {
    func asyncMap<U>(_ transform: (Wrapped) async -> U) async -> U? {
        guard let self else { return nil }; return await transform(self)
    }
}
