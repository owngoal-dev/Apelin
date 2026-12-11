@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("Project and package tools")
struct ProjectAndPackageToolsTests {
    private static func plist(_ bundleID: String) -> String {
        #"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>\#(bundleID)</string></dict></plist>"#
    }

    private static func manifest(kind: String = "tweak", packageID: String? = nil) -> String {
        let pkg = packageID.map { #","package":{"id":"\#($0)","version":"0.0.1"}"# } ?? ""
        return #"{"schemaVersion":1,"projectID":"x","kind":"\#(kind)","products":[{"id":"main","type":"\#(kind == "app" ? "app" : "dylib")","name":"Demo","sources":["Sources/*.m"],"infoPlist":"Resources/Info.plist"}]\#(pkg)}"#
    }

    @Test
    func `project create passes typed template values and TemplateValue round-trips`() async throws {
        let h = try ToolHarness(mode: .confirm)
        defer { h.remove() }
        #expect(try await h.text(.templateList).contains("wiki.qaq.apelin.dev.tweak/tweak"))
        let created = try await h.text(.projectCreate, [
            "template": "wiki.qaq.apelin.dev.tweak/tweak", "name": "Clock",
            "values": ["filterBundles": ["com.apple.springboard"], "count": 2, "enabled": true],
        ])
        #expect(created.contains("project-1") && created.contains("apelin_conversation_create") && h.asked.isEmpty)
        #expect(h.fake.requests(ProjectCreateRequest.self).first?.values["filterBundles"] == .array([.string("com.apple.springboard")]))
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.projectCreate, ["template": "t/x", "name": "Bad", "values": ["xs": [1]]]) }
        for value in [TemplateValue.string("x"), .boolean(true), .integer(42), .list(["a", "b"])] {
            #expect(try JSONDecoder().decode(TemplateValue.self, from: JSONEncoder().encode(value)) == value)
        }
    }

    @Test
    func `project rename runs free on own project, asks for another, and project delete refuses self`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        let other = try h.home.addProject(name: "Other", id: "p-other", displayName: "Other App")
        #expect(try await h.text(.projectRename, ["display_name": "Clock", "automatic": true]).contains("Clock") && h.asked.isEmpty)
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.projectRename, ["project": .string(other.id), "display_name": "New", "automatic": true]) }
        _ = try await h.run(.projectRename, ["project": .string(other.id), "display_name": "Timer"])
        #expect(h.asked.count == 1 && !h.asked[0].allowsSessionScope && h.asked[0].reason.contains("Other App"))

        try h.home.write("apelin-project.json", #"{"projectID":"\#(h.home.project.id)"}"#)
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.projectDelete, ["project": .string(h.home.project.id)]) }
        _ = try await h.run(.projectDelete, ["project": "Other"])
        #expect(h.asked.count == 2 && !h.asked[1].allowsSessionScope && h.fake.requests(ProjectDeleteRequest.self).last?.projectName == "Other")

        h.fake.clearRequests(); h.setDecision(.deny(reason: "keep"))
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.projectDelete, ["project": "Other"]) }
        #expect(h.fake.requests(ProjectDeleteRequest.self).isEmpty)
    }

    @Test
    func `external workspace build refuses without script, asks with script, and install gates by artifact digest`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        try h.home.write("apelin-project.json", #"{"projectID":"\#(h.home.project.id)","kind":"workspace"}"#)
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.projectBuild) }
        #expect(h.asked.isEmpty)

        try h.home.write("apelin-project.json", #"{"projectID":"\#(h.home.project.id)","kind":"workspace","external":{"script":"Scripts/build.sh"}}"#)
        _ = try await h.run(.projectBuild, ["configuration": "release", "bootstrap": "roothide"])
        let card = try #require(h.asked.last)
        #expect(!card.allowsSessionScope && card.reason.contains("Scripts/build.sh"))
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageInstall, ["artifact_id": "missing", "artifact_digest": "d"]) }
        await h.digests.addArtifact("art-ext", packaging: "sha256:extpkg")
        _ = try await h.run(.packageInstall, ["artifact_id": "art-ext", "artifact_digest": "d"])
        #expect(h.asked.count == 2)
    }

    @Test
    func `package list filters, package remove validates against installations, and confirmLoaded caps wait`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        let other = try h.home.addProject(name: "Other", id: "p-other")
        let all = [
            InstallationSummary(installationID: "inst-1", packageID: "com.a.one", version: "1.0", projectID: other.id, installedAt: Date(), removable: true),
            InstallationSummary(installationID: "inst-2", packageID: "com.a.two", version: "2.0", projectID: h.home.project.id, installedAt: Date(), removable: false, reason: "replaced externally"),
        ]
        h.fake.on(.installationList) { req in
            let r = try req.decode(InstallationListRequest.self)
            return (InstallationListResponse(installations: all.filter { (r.packageID == nil || $0.packageID == r.packageID) && (r.projectID == nil || $0.projectID == r.projectID) }), [])
        }
        #expect(try await h.text(.packageList, ["project": "Other"]).contains("inst-1"))
        #expect(h.fake.requests(InstallationListRequest.self).last?.projectID == other.id)
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageRemove, [:]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageRemove, ["installation_id": "a", "package_id": "b"]) }
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.packageRemove, ["package_id": "com.a.two"]) }
        #expect(h.asked.isEmpty)

        _ = try await h.run(.packageRemove, ["package_id": "com.a.one"])
        #expect(h.asked.count == 1 && !h.asked[0].allowsSessionScope && h.asked[0].reason.contains("com.a.one") && h.asked[0].reason.contains("Other"))
        #expect(h.fake.requests(RemovePackageRequest.self).last?.installationID == "inst-1")
        _ = try await h.run(.packageConfirmLoaded, ["build_id": "b1", "target": "SpringBoard", "wait_seconds": 999])
        #expect(h.fake.requests(ConfirmLoadedRequest.self).last?.logWindowSeconds == Double(HostClient.maximumConfirmWaitSeconds))
    }

    @Test
    func `package publish and release validate build records before asking and send exact digests`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        let pkgRepo = try h.home.addProject(name: "Packages", id: "p-repo")
        try h.home.linkDistribution(fullName: "me/packages", projectID: pkgRepo.id)
        try h.home.writeBuildArtifact(buildID: "b-rh", bootstrap: "roothide", architecture: "iphoneos-arm64e", digest: "sha256:rh")
        try h.home.writeBuildArtifact(buildID: "b-rl", bootstrap: "rootless", architecture: "iphoneos-arm64", digest: "sha256:rl")
        try h.home.writeBuildArtifact(buildID: "b-dbg", configuration: "Debug", digest: "sha256:dbg")
        try h.home.writeBuildArtifact(buildID: "b-gone", version: "9.9.9", createFile: false)
        try h.home.writeBuildArtifact(buildID: "b-other", projectID: pkgRepo.id)

        for ids: [KWWKAI.JSONValue] in [[], ["b-rh", "b-rh"], ["b-dbg"], ["b-gone"]] {
            await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packagePublish, ["build_ids": .array(ids)]) }
        }
        #expect(h.asked.isEmpty)

        h.fake.onTask(.distributionPublish, taskID: "pub-1", events: [
            ("result", .object(["repository": .string("me/packages"), "published": .array([.string("a.deb"), .string("b.deb")]), "skipped": .array([])])),
            stateEvent(.succeeded),
        ])
        #expect(try await h.text(.packagePublish, ["build_ids": ["b-rh", "b-rl"]]).contains("me/packages"))
        #expect(h.asked.count == 1 && !h.asked[0].allowsSessionScope && h.fake.requests(DistributionPublishRequest.self).last?.digests == ["sha256:rh", "sha256:rl"])

        h.fake.on(.gitStatus, reply: GitStatusResponse(branch: "main", head: String(repeating: "d", count: 40)))
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageRelease, ["build_ids": ["b-other"], "repository": "me/clock"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageRelease, ["build_ids": ["b-rh"], "repository": "me/clock", "notes": .string("ghp_" + String(repeating: "x", count: 36))]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageRelease, ["build_ids": ["b-rh"]]) }

        h.fake.on(.gitRemoteList, reply: GitRemoteListResponse(remotes: [GitRemoteSummary(name: "origin", url: "https://github.com/me/clock.git")]))
        try h.fake.onTask(.distributionRelease, taskID: "rel-1", events: [
            ("result", ApelinCore.JSONValue(encoding: DistributionReleaseResult(
                repository: "me/clock", tag: "v1.0.0", commit: String(repeating: "d", count: 40),
                url: "https://github.com/me/clock/releases/tag/v1.0.0", uploaded: ["a.deb"], skipped: [], checksums: "added", created: true,
            ))),
            stateEvent(.succeeded),
        ])
        #expect(try await h.text(.packageRelease, ["build_ids": ["b-rh", "b-rl"], "notes": "First release"]).contains("v1.0.0"))
        let relReq = try #require(h.fake.requests(DistributionReleaseRequest.self).last)
        #expect(h.asked.count == 2 && !h.asked[1].allowsSessionScope && relReq.repository == "me/clock" && relReq.tag == "v1.0.0" && relReq.digests == ["sha256:rh", "sha256:rl"])
    }

    @Test
    func `app install emits relaunchHint with bundle id or safe fallback, skips tweaks and failures, and skills match`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        let args: KWWKAI.JSONValue = ["artifact_id": "artifact-1", "artifact_digest": "deb-digest-1"]
        try h.home.write("apelin-project.json", Self.manifest(kind: "app"))
        try h.home.write("Resources/Info.plist", Self.plist("local.apelin.demo"))
        let ok = try await h.json(.packageInstall, args)
        let hint = try #require(ok["relaunchHint"] as? String)
        #expect(h.asked.isEmpty && ok["succeeded"] as? Bool == true)
        #expect(hint.contains("If local.apelin.demo is running, it still runs the previous build.") && hint.contains("icli app kill --force local.apelin.demo, then icli app launch local.apelin.demo") && hint.contains("shell_run as mobile"))

        let infoURL = h.home.projectURL.appendingPathComponent("Resources/Info.plist")
        try FileManager.default.removeItem(at: infoURL)
        let missing = try #require(await h.json(.packageInstall, args)["relaunchHint"] as? String)
        #expect(missing.contains("icli app kill --force <bundle id>, then icli app launch <bundle id>") && missing.contains("CFBundleIdentifier"))

        let outside = h.home.home.appendingPathComponent("Info.plist")
        try Self.plist("local.apelin.demo").write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: infoURL, withDestinationURL: outside)
        let linked = try #require(await h.json(.packageInstall, args)["relaunchHint"] as? String)
        #expect(!linked.contains("local.apelin.demo"))

        try FileManager.default.removeItem(at: infoURL)
        try h.home.write("Resources/Info.plist", Self.plist("demo; rm -rf ~"))
        let malformed = try #require(await h.json(.packageInstall, args)["relaunchHint"] as? String)
        #expect(malformed.contains("<bundle id>") && !malformed.contains("rm -rf"))

        try h.home.write("apelin-project.json", Self.manifest(kind: "tweak"))
        try h.home.write("Resources/Info.plist", Self.plist("local.apelin.demo"))
        let tweak = try await h.json(.packageInstall, args)
        #expect(tweak["succeeded"] as? Bool == true && tweak["relaunchHint"] == nil)

        try h.home.write("apelin-project.json", Self.manifest(kind: "app"))
        h.fake.onTask(.installPackage, kind: .install, taskID: "tx-fail", events: [stateEvent(.failed, "dpkg failed")])
        let failed = try await h.json(.packageInstall, args)
        #expect(failed["succeeded"] as? Bool == false && failed["relaunchHint"] == nil)

        let icli = try #require(BuiltInSkills.all.first { $0.name == "apelin-icli" }).body
        let install = try #require(BuiltInSkills.all.first { $0.name == "apelin-packaging-and-install" }).body
        #expect(icli.contains("`app kill --force <bundle id>`") && !icli.contains("`app kill <"))
        #expect(install.contains("`relaunchHint`") && install.contains("never with `root: true`"))
    }

    @Test
    func `placeholder identifiers surface on automatic rename and uninstalled Debug builds only`() async throws {
        let h = try ToolHarness(decision: .approve(.once))
        defer { h.remove() }
        try h.home.write("apelin-project.json", Self.manifest(kind: "app", packageID: "local.apelin.banana"))
        try h.home.write("Resources/Info.plist", Self.plist("local.apelin.banana"))
        let both = try #require(await h.json(.projectRename, ["display_name": "Lock Screen Clock", "automatic": true])["identifierHint"] as? String)
        #expect(both.hasPrefix("This project's package ID local.apelin.banana and app bundle ID local.apelin.banana are placeholders") && both.contains("file_grep for local.apelin."))

        try h.home.write("apelin-project.json", Self.manifest(packageID: "local.apelin.banana"))
        #expect(try await (h.json(.projectRename, ["display_name": "Clock", "automatic": true])["identifierHint"] as? String)?.hasPrefix("This project's package ID local.apelin.banana is a placeholder") == true)
        #expect(try await h.json(.projectRename, ["display_name": "Clock"])["identifierHint"] == nil)

        try h.home.write("apelin-project.json", Self.manifest(kind: "app", packageID: "com.example.clock"))
        try h.home.write("Resources/Info.plist", Self.plist("com.example.clock"))
        #expect(try await h.json(.projectRename, ["display_name": "Clock", "automatic": true])["identifierHint"] == nil)
        try h.home.write("Resources/Info.plist", Self.plist("local.apelin.banana"))
        #expect(try await (h.json(.projectRename, ["display_name": "Clock", "automatic": true])["identifierHint"] as? String)?.hasPrefix("This project's app bundle ID local.apelin.banana is a placeholder") == true)

        try h.home.write("apelin-project.json", Self.manifest(packageID: "local.apelin.banana"))
        h.fake.on(.installationList, reply: InstallationListResponse(installations: []))
        let built = try await h.json(.projectBuild)
        let hint = try #require(built["identifierHint"] as? String)
        #expect(built["succeeded"] as? Bool == true && hint.contains("local.apelin.banana is a placeholder") && hint.contains("nothing it built is installed now"))
        #expect(h.fake.requests(InstallationListRequest.self).map(\.projectID) == [h.home.project.id])
        #expect(try await h.json(.projectBuild, ["configuration": "release"])["identifierHint"] == nil)

        h.fake.fail(.installationList, ApelinError(.internal, "unavailable"))
        #expect(try await h.json(.projectBuild)["identifierHint"] == nil)
        h.fake.on(.installationList, reply: InstallationListResponse(installations: [
            InstallationSummary(installationID: "11111111-1111-4111-8111-111111111111", packageID: "local.apelin.banana", version: "0.0.1", projectID: h.home.project.id, installedAt: Date(timeIntervalSince1970: 1_790_000_000), removable: true),
        ]))
        #expect(try await h.json(.projectBuild)["identifierHint"] == nil)

        h.fake.on(.installationList, reply: InstallationListResponse(installations: []))
        try h.home.write("apelin-project.json", Self.manifest(packageID: "com.example.clock"))
        let before = h.fake.requests(InstallationListRequest.self).count
        #expect(try await h.json(.projectBuild)["identifierHint"] == nil && h.fake.requests(InstallationListRequest.self).count == before)

        try h.home.write("apelin-project.json", Self.manifest(packageID: "local.apelin.Banana; rm -rf ~"))
        #expect(try await h.json(.projectBuild)["identifierHint"] == nil)
        await h.runner.setMode(.relaxed)
        try h.home.write("apelin-project.json", #"{"schemaVersion":1,"projectID":"x","kind":"workspace","buildSystem":"external","external":{"script":"apelin/build.sh"},"package":{"id":"local.apelin.banana"}}"#)
        #expect(try await h.json(.projectBuild)["identifierHint"] == nil)
    }
}
