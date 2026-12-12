import ApelinCore
import ApelinDebArchive
import ApelinDebian
@testable import ApelinEnvironment
@testable import ApelinGit
import ApelinProject
@testable import ApelinProtocol
import Foundation
import XCTest

/// Shared harness for package-repository and GitHub Release tests.
struct DistributionFixture {
    let home: TemporaryHome; let github = FakeGitHub(); let store = MemoryGitCredentialStore()
    let service: DistributionService; let remotes: URL
    let project: ProjectCreateResponse?; let repository: GitRepository?

    init(_ test: XCTestCase, signedIn: Bool = true, releaseRepo: String? = nil, initialCommit: String? = "First") throws {
        home = try TemporaryHome(test); remotes = home.home.appendingPathComponent("remotes", isDirectory: true)
        if signedIn {
            try store.save(GitCredential(username: "someone", token: FakeGitHub.defaultToken), forHost: "github.com")
        }
        var git = GitService(layout: home.layout, credentials: store); git.acceptsLocalRemotes = true
        var service = DistributionService(layout: home.layout, git: git, credentials: store)
        github.wire(&service)
        let remotes = remotes; service.remoteURL = { remotes.appendingPathComponent($0 + ".git").path }
        self.service = service
        if let fullName = releaseRepo {
            let parts = fullName.split(separator: "/").map(String.init)
            github.addRepo(parts[1], owner: parts[0])
            let bareURL = remotes.appendingPathComponent(fullName + ".git", isDirectory: true)
            try GitRepository.createBare(at: bareURL)
            let created = try ProjectStore(dataFolder: home.layout.data).createEmpty(name: "Tweak")
            let repo = try GitRepository(at: URL(fileURLWithPath: created.path, isDirectory: true))
            try repo.addRemote("origin", url: bareURL.path)
            project = created; repository = repo
            if let initialCommit {
                try commit(initialCommit)
            }
        } else {
            project = nil; repository = nil
        }
    }

    var head: String {
        repository?.head().commit ?? ""
    }

    func bare(_ fullName: String) throws -> URL {
        let url = remotes.appendingPathComponent(fullName + ".git", isDirectory: true)
        try GitRepository.createBare(at: url); return url
    }

    func seedBare(_ fullName: String, files: [String: String], message: String) throws -> URL {
        let url = try bare(fullName), seed = try GitRepository.create(at: home.home.appendingPathComponent("seed-\(UUID().uuidString)", isDirectory: true))
        try files.forEach { try writeFile($1, to: seed.workdir.appendingPathComponent($0)) }
        try seed.stage(Array(files.keys)); try seed.commit(message: message, author: GitSignature(name: "Someone", email: "someone@apelin.invalid"))
        try seed.addRemote("origin", url: url.path); _ = try seed.push(); return url
    }

    func projectDir(_ name: String) -> URL {
        home.layout.data.projects.appendingPathComponent(name, isDirectory: true)
    }

    func build(_ package: String = "com.example.tweak", version: String = "1.0", architecture: String = "iphoneos-arm64", marker: UInt8 = 1, project id: String? = nil) throws -> URL {
        try makeDeb(in: home.layout.data.root, project: id ?? project?.projectID ?? "p", package: package, version: version, architecture: architecture, marker: marker)
    }

    func both(version: String = "1.0", marker: UInt8 = 1) throws -> [URL] {
        try [build(version: version, architecture: "iphoneos-arm64e", marker: marker), build(version: version, architecture: "iphoneos-arm64", marker: marker)]
    }

    func createPackages() async throws -> URL {
        let url = try bare("someone/packages"); _ = try await service.create(.init(name: "packages"), name: "packages", reporter: .silent); return url
    }

    func publish(_ linked: DistributionRepository, files: [URL], digests: [String]? = nil) async throws -> JSONValue {
        try await service.publish(linked, files: files, digests: digests, staging: home.layout.makeStaging(UUID().uuidString), reporter: .silent)
    }

    func published(_ project: String = "packages") -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: projectDir(project).appendingPathComponent("debs").path)) ?? []).filter { $0.hasSuffix(".deb") }.sorted()
    }

    func commits(in bare: URL) throws -> [String] {
        let git = Process(), output = Pipe()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git"); git.arguments = ["--git-dir=\(bare.path)", "log", "--format=%s", "main"]
        git.standardOutput = output; git.standardError = FileHandle.nullDevice
        try git.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); git.waitUntilExit()
        return git.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init) : []
    }

    @discardableResult
    func commit(_ message: String) throws -> String {
        let repo = try XCTUnwrap(repository)
        try writeFile(message + "\n", to: repo.workdir.appendingPathComponent("notes.txt"))
        try repo.stageAll(); return try repo.commit(message: message, author: GitSignature(name: "Someone", email: "someone@example.com"))
    }

    func push(_ branch: String = "main") throws {
        _ = try XCTUnwrap(repository).push(remote: "origin", branch: branch)
    }

    func releaseRequest(_ files: [URL], repository: String = "someone/tweak", tag: String? = nil, commit: String? = nil, notes: String? = nil) throws -> DistributionReleaseRequest {
        try DistributionReleaseRequest(projectID: project?.projectID ?? "p", repository: repository, files: files.map(\.path), digests: files.map(sha256Tag), tag: tag, commit: commit, notes: notes)
    }

    func release(_ request: DistributionReleaseRequest, log: EventLog? = nil) async throws -> DistributionReleaseResult {
        try await service.release(service.prepareRelease(request), staging: home.layout.makeStaging(UUID().uuidString), reporter: log?.reporter ?? .silent).decode(DistributionReleaseResult.self)
    }
}

final class DistributionTests: XCTestCase {
    func testCreatePagesOrgListAndUnlink() async throws {
        let fixture = try DistributionFixture(self); let bare = try fixture.bare("someone/packages")
        let name = try fixture.service.prepareCreate(.init(name: "packages")); let log = EventLog()
        let result = try await fixture.service.create(.init(name: name), name: name, reporter: log.reporter)

        XCTAssertEqual(log.events.filter { $0.0 == "stage" }.compactMap { $0.1?["stage"]?.stringValue }, ["creating", "preparing", "pushing", "publishing"])
        let root = fixture.projectDir("packages")
        [DistributionTemplate.workflowPath, "scripts/update-repository.sh", "index.html", "README.md", "debs/README.md"].forEach { XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path), $0) }
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent(DistributionTemplate.workflowPath), encoding: .utf8).contains("- main\n"))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("scripts/update-repository.sh").path))
        XCTAssertEqual(try fixture.commits(in: bare), ["Set up the package repository"]); XCTAssertEqual(try GitService(layout: fixture.home.layout).status(.init(projectID: "packages")).entries, [])
        XCTAssertEqual(fixture.github.requests.first { $0.path == "/repos/someone/packages/pages" && $0.method == "POST" }?.body?["build_type"] as? String, "workflow")

        let linked = try XCTUnwrap(result["repository"]?.decode(DistributionRepository.self))
        XCTAssertEqual(linked.fullName, "someone/packages"); XCTAssertEqual(linked.sourceURL, "https://someone.github.io/packages/"); XCTAssertEqual(linked.projectName, "packages")
        let listed = try await fixture.service.list(.init(repositories: true))
        XCTAssertEqual(listed.account, "someone"); XCTAssertEqual(listed.linked, linked); XCTAssertEqual(listed.repositories.map(\.fullName), ["someone/packages"])
        _ = try fixture.service.unlink(); XCTAssertNil(fixture.service.linked())

        // Organization creation excludes read-only repos from list; own login routes to /user/repos; Pages refusal warns but keeps link.
        let org = try DistributionFixture(self); org.github.organizations["OwnGoal"] = true
        org.github.addRepo("notes", owner: "Readers", push: false); org.github.addRepo("site", owner: "Team")
        let orgBare = try org.bare("OwnGoal/packages"); let orgReq = DistributionRepositoryCreateRequest(name: "packages", owner: "OwnGoal")
        let orgRes = try await org.service.create(orgReq, name: org.service.prepareCreate(orgReq), reporter: .silent)
        XCTAssertTrue(org.github.requests.contains { $0.method == "POST" && $0.path == "/orgs/OwnGoal/repos" }); XCTAssertFalse(org.github.requests.contains { $0.method == "POST" && $0.path == "/user/repos" })
        XCTAssertEqual(try org.commits(in: orgBare), ["Set up the package repository"])
        let orgLinked = try XCTUnwrap(orgRes["repository"]?.decode(DistributionRepository.self))
        XCTAssertEqual(orgLinked.fullName, "OwnGoal/packages"); XCTAssertEqual(orgLinked.sourceURL, "https://owngoal.github.io/packages/")
        let orgListed = try await org.service.list(.init(repositories: true))
        XCTAssertEqual(Set(orgListed.repositories.map(\.fullName)), ["OwnGoal/packages", "Team/site"]); XCTAssertEqual(orgListed.organizations, ["OwnGoal", "Team"])

        let own = DistributionRepositoryCreateRequest(name: "own", owner: "someone"); _ = try org.bare("someone/own")
        _ = try await org.service.create(own, name: org.service.prepareCreate(own), reporter: .silent)
        XCTAssertTrue(org.github.requests.contains { $0.method == "POST" && $0.path == "/user/repos" })

        org.github.refusePages = true; _ = try org.bare("someone/private-packages"); let warnLog = EventLog()
        let warnRes = try await org.service.create(.init(name: "private-packages"), name: "private-packages", reporter: warnLog.reporter)
        guard case let .array(warnings)? = warnRes["warnings"] else { return XCTFail("no warnings") }
        XCTAssertEqual(warnings.count, 1); XCTAssertTrue(warnings[0].stringValue?.contains("GitHub Actions") == true)
        XCTAssertEqual(warnLog.kinds.filter { $0 == "warning" }.count, 1); XCTAssertNotNil(org.service.linked())
    }

    func testCreateAndLinkValidationChecks() throws {
        let fixture = try DistributionFixture(self)
        ["", "two words", "a/b", "..", "x.git", String(repeating: "a", count: 101)].forEach { name in assertApelinError(.badRequest) { try fixture.service.prepareCreate(.init(name: name)) } }
        ["", "-team", "a--b", "has space", String(repeating: "a", count: 40)].forEach { owner in assertApelinError(.badRequest) { try fixture.service.prepareCreate(.init(name: "x", owner: owner)) } }
        _ = try ProjectStore(dataFolder: fixture.home.layout.data).createEmpty(name: "taken")
        assertApelinError(.conflict) { try fixture.service.prepareCreate(.init(name: "taken")) }
        ["", "someone", "a/b/c", "someone/two words"].forEach { bad in assertApelinError(.badRequest) { try fixture.service.prepareLink(.init(fullName: bad)) } }
        let signedOut = try DistributionFixture(self, signedIn: false)
        assertApelinError(.denied, reason: .authenticationRequired) { try signedOut.service.prepareCreate(.init(name: "packages")) }
    }

    func testLinkClonesOverwritesAndInitializesEmpty() async throws {
        let fixture = try DistributionFixture(self)
        let bare = try fixture.seedBare("someone/apt", files: ["index.html": "mine\n"], message: "My page")
        fixture.github.addRepo("apt"); fixture.github.pages["someone/apt"] = ["html_url": "https://someone.github.io/apt/", "build_type": "legacy"]
        try fixture.service.prepareLink(.init(fullName: "someone/apt"))
        let result = try await fixture.service.link(.init(fullName: "someone/apt"), reporter: .silent)
        let root = fixture.projectDir("apt")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("index.html"), encoding: .utf8), "mine\n"); XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(DistributionTemplate.workflowPath).path))
        XCTAssertEqual(try fixture.commits(in: bare), ["Add the package index and its GitHub Pages workflow", "My page"]); XCTAssertTrue(fixture.github.requests.contains { $0.method == "PUT" && $0.path == "/repos/someone/apt/pages" })
        XCTAssertEqual(try result["repository"]?.decode(DistributionRepository.self).projectName, "apt")
        _ = try await fixture.service.link(.init(fullName: "someone/apt"), reporter: .silent)
        XCTAssertEqual(try fixture.commits(in: bare).count, 2); XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.projectDir("apt 2").path))

        let empty = try fixture.bare("someone/empty"); fixture.github.addRepo("empty")
        _ = try await fixture.service.link(.init(fullName: "someone/empty"), reporter: .silent)
        XCTAssertEqual(try fixture.commits(in: empty), ["Add the package index and its GitHub Pages workflow"]); XCTAssertEqual(fixture.service.linked()?.fullName, "someone/empty")

        // Overwrite replaces maintained template files while preserving user banners and debs.
        let upd = try DistributionFixture(self)
        let updBare = try upd.seedBare("someone/apt", files: ["index.html": "old page\n", "README.md": "old readme\n", "sileo-featured.json": "{\"banners\": []}\n", "debs/a_1_iphoneos-arm64.deb": "deb\n"], message: "Old template")
        upd.github.addRepo("apt"); _ = try await upd.service.link(.init(fullName: "someone/apt", overwrite: true), reporter: .silent)
        let updRoot = upd.projectDir("apt"), page = try String(contentsOf: updRoot.appendingPathComponent("index.html"), encoding: .utf8)
        XCTAssertTrue(page.contains("Open in Irisin") && !page.contains("Sileo")); XCTAssertNotEqual(try String(contentsOf: updRoot.appendingPathComponent("README.md"), encoding: .utf8), "old readme\n")
        XCTAssertEqual(try Data(contentsOf: updRoot.appendingPathComponent("CydiaIcon.png")), DistributionTemplate.icon)
        XCTAssertEqual(try String(contentsOf: updRoot.appendingPathComponent("sileo-featured.json"), encoding: .utf8), "{\"banners\": []}\n")
        XCTAssertEqual(try String(contentsOf: updRoot.appendingPathComponent("debs/a_1_iphoneos-arm64.deb"), encoding: .utf8), "deb\n")
        XCTAssertEqual(try upd.commits(in: updBare), ["Update the package repository from Apelin's template", "Old template"])
        _ = try await upd.service.link(.init(fullName: "someone/apt", overwrite: true), reporter: .silent); XCTAssertEqual(try upd.commits(in: updBare).count, 2)
    }

    func testPublishCommitsSkipsRefusesConflictsAndPushesPriorCommits() async throws {
        let fixture = try DistributionFixture(self); let bare = try await fixture.createPackages()
        let rootless = try fixture.build("com.example.tweak", version: "1:1.0"), roothide = try fixture.build("com.example.tweak", version: "1:1.0", architecture: "iphoneos-arm64e")
        let (linked, files) = try fixture.service.preparePublish(.init(files: [rootless.path, roothide.path]))
        let result = try await fixture.publish(linked, files: files)
        let names = ["com.example.tweak_1%3a1.0_iphoneos-arm64.deb", "com.example.tweak_1%3a1.0_iphoneos-arm64e.deb"]
        XCTAssertEqual(result["published"], .array(names.map(JSONValue.string))); XCTAssertEqual(result["repository"], .string("someone/packages"))
        zip(names, [rootless, roothide]).forEach { XCTAssertTrue(FileManager.default.contentsEqual(atPath: fixture.projectDir("packages").appendingPathComponent("debs/\($0)").path, andPath: $1.path)) }
        XCTAssertEqual(try fixture.commits(in: bare), ["Publish com.example.tweak 1:1.0", "Set up the package repository"])

        let again = try await fixture.publish(linked, files: [rootless])
        XCTAssertEqual(again["skipped"], .array([.string(names[0])])); XCTAssertNil(again["commit"])
        let newer = try fixture.build("com.example.tweak", version: "1:1.1"), changed = try fixture.build("com.example.tweak", version: "1:1.0", marker: 2)
        await assertApelinErrorAsync(.conflict) { try await fixture.publish(linked, files: [newer, changed]) }
        XCTAssertEqual(fixture.published(), names); XCTAssertEqual(try fixture.commits(in: bare).count, 2)

        // Prior unpushed local commit reaches GitHub on the next publish even when bytes are skipped.
        let unpushed = try DistributionFixture(self); let unpushedBare = try await unpushed.createPackages()
        let built = try unpushed.build("com.example.tweak", version: "1.0"), name = "com.example.tweak_1.0_iphoneos-arm64.deb"
        let clone = unpushed.projectDir("packages"); try FileManager.default.copyItem(at: built, to: clone.appendingPathComponent("debs/\(name)"))
        let repo = try GitRepository(at: clone); try repo.stage(["debs/\(name)"])
        _ = try repo.commit(message: "Publish com.example.tweak 1.0", author: GitSignature(name: "someone", email: "someone@users.noreply.github.com"))
        XCTAssertEqual(try unpushed.commits(in: unpushedBare), ["Set up the package repository"])
        let (uLinked, uFiles) = try unpushed.service.preparePublish(.init(files: [built.path]))
        let pushed = try await unpushed.publish(uLinked, files: uFiles)
        XCTAssertEqual(pushed["skipped"], .array([.string(name)])); XCTAssertNil(pushed["commit"])
        XCTAssertEqual(try unpushed.commits(in: unpushedBare), ["Publish com.example.tweak 1.0", "Set up the package repository"])
    }

    func testPublishDigestsDuplicatesAndValidation() async throws {
        let fixture = try DistributionFixture(self)
        let outside = fixture.home.home.appendingPathComponent("elsewhere.deb"); try writeFile("x", to: outside)
        [[], [outside.path], ["/etc/hosts"], Array(repeating: outside.path, count: 17)].forEach { bad in assertApelinError(.badRequest) { try fixture.service.preparePublish(.init(files: bad)) } }
        let roothide = try fixture.build("com.example.tweak", version: "1.0", architecture: "iphoneos-arm64e")
        let rootless = try fixture.build("com.example.tweak", version: "1.0"), other = try fixture.build("com.example.tweak", version: "1.0", marker: 2)
        assertApelinError(.notFound) { try fixture.service.preparePublish(.init(files: [rootless.path])) }

        let bare = try await fixture.createPackages(), digest = try sha256Tag(rootless)
        [[], [digest, digest], ["sha256:" + String(repeating: "A", count: 64)], [String(digest.dropFirst(7))], ["sha256:12"]].forEach { bad in assertApelinError(.badRequest) { try fixture.service.preparePublish(.init(files: [rootless.path], digests: bad)) } }
        assertApelinError(.conflict) { try fixture.service.preparePublish(.init(files: [rootless.path], digests: [digest], repository: "someone/elsewhere")) }
        XCTAssertNoThrow(try fixture.service.preparePublish(.init(files: [rootless.path], digests: [digest], repository: "Someone/Packages")))
        XCTAssertNoThrow(try fixture.service.preparePublish(.init(files: [rootless.path])))

        // Digest mismatch aborts the batch atomically; matching digests publish in request order; duplicate names rejected.
        let badReq = try DistributionPublishRequest(files: [roothide.path, rootless.path], digests: [sha256Tag(roothide), sha256Tag(other)], repository: "someone/packages")
        let (linked, files) = try fixture.service.preparePublish(badReq)
        await assertApelinErrorAsync(.conflict, containing: "none of the packages went in") { try await fixture.publish(linked, files: files, digests: badReq.digests) }
        XCTAssertEqual(fixture.published(), []); XCTAssertEqual(try fixture.commits(in: bare), ["Set up the package repository"])

        let ok = try await fixture.publish(linked, files: files, digests: [sha256Tag(roothide), digest])
        let names = ["com.example.tweak_1.0_iphoneos-arm64.deb", "com.example.tweak_1.0_iphoneos-arm64e.deb"]
        XCTAssertEqual(ok["published"], .array(names.reversed().map(JSONValue.string))); XCTAssertEqual(fixture.published(), names)
        XCTAssertEqual(try fixture.commits(in: bare), ["Publish com.example.tweak 1.0", "Set up the package repository"])
        try zip(names, [rootless, roothide]).forEach { XCTAssertEqual(try sha256Tag(fixture.projectDir("packages").appendingPathComponent("debs/\($0)")), try sha256Tag($1)) }
        let dupA = try fixture.build("com.example.other", version: "2.0"), dupB = try fixture.build("com.example.other", version: "2.0", marker: 3)
        await assertApelinErrorAsync(.badRequest) { try await fixture.publish(linked, files: [dupA, dupB]) }
        XCTAssertEqual(fixture.published(), names)

        try fixture.store.remove(host: "github.com")
        assertApelinError(.denied, reason: .authenticationRequired) { try fixture.service.preparePublish(.init(files: [rootless.path])) }
    }

    func testHelpersAndGitHubAPIErrorMapping() throws {
        let forms = ["https://github.com/Someone/apt.git", "https://github.com/someone/apt", "https://github.com/someone/apt/"]
        XCTAssertEqual(Set(forms.map(DistributionService.comparable)).count, 1)
        XCTAssertNotEqual(DistributionService.comparable("https://github.com/someone/apt2"), DistributionService.comparable(forms[0]))
        XCTAssertEqual(DistributionService.sourceURL(owner: "Someone", name: "packages"), "https://someone.github.io/packages/")
        XCTAssertEqual(DistributionService.sourceURL(owner: "Someone", name: "someone.github.io"), "https://someone.github.io/")
        XCTAssertEqual(try DistributionService.packageFileName(package: "com.a.b", version: "2:1.0~beta+1", architecture: "iphoneos-arm64"), "com.a.b_2%3a1.0~beta+1_iphoneos-arm64.deb")
        XCTAssertThrowsError(try DistributionService.packageFileName(package: "../x", version: "1", architecture: "a"))
        XCTAssertThrowsError(try DistributionService.packageFileName(package: "x", version: "1 2", architecture: "a"))

        func check(_ status: Int, _ body: String) throws {
            try GitHubAPI.check(XCTUnwrap(HTTPURLResponse(url: GitHubAPI.base, statusCode: status, httpVersion: nil, headerFields: nil)), Data(body.utf8))
        }
        XCTAssertNoThrow(try check(204, ""))
        assertApelinError(.denied, reason: .authenticationRequired) { try check(401, #"{"message":"Bad credentials"}"#) }
        assertApelinError(.notFound) { try check(404, "") }
        assertApelinError(.conflict, containing: "name already exists") { try check(422, #"{"message":"Repository creation failed.","errors":[{"message":"name already exists on this account"}]}"#) }
        assertApelinError(.unavailable) { try check(502, "<html>") }
    }

    func testTemplateTargetsIrisinOnly() throws {
        let generated = DistributionTemplate.files(
            repository: "someone/packages",
            sourceURL: "https://someone.github.io/packages/",
            branch: "main",
        )
        let byPath = Dictionary(uniqueKeysWithValues: generated.map { ($0.path, $0.contents) })
        let primaryTextPaths = [
            "index.html",
            "README.md",
            "scripts/update-repository.sh",
            DistributionTemplate.workflowPath,
        ]
        for path in primaryTextPaths {
            XCTAssertNotNil(byPath[path], "missing generated file \(path)")
        }

        let schemeRegex = try NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9+.-]*)://"#)
        var nonWebSchemes: Set<String> = []
        var textFilesChecked = 0

        for file in generated {
            guard let text = String(data: file.contents, encoding: .utf8) else { continue }
            textFilesChecked += 1

            let lowered = text.lowercased()
            XCTAssertFalse(lowered.contains("zebra"), "\(file.path) must not reference Zebra")
            XCTAssertFalse(lowered.contains("sileo://"), "\(file.path) must not contain sileo:// links")
            XCTAssertFalse(lowered.contains("zbra://"), "\(file.path) must not contain zbra:// links")

            if primaryTextPaths.contains(file.path) {
                XCTAssertFalse(text.contains("Sileo"), "\(file.path) must not reference Sileo")
            }

            // Allow only standard APT repository metadata identifiers (`sileo-featured.json`, `SileoDepiction`).
            let withoutProtocolIDs = text
                .replacingOccurrences(of: "sileo-featured.json", with: "")
                .replacingOccurrences(of: "SileoDepiction", with: "")
            XCTAssertFalse(
                withoutProtocolIDs.lowercased().contains("sileo"),
                "\(file.path) must not reference Sileo outside APT metadata identifiers",
            )

            let fullRange = NSRange(text.startIndex..., in: text)
            for match in schemeRegex.matches(in: text, range: fullRange) {
                guard let schemeRange = Range(match.range(at: 1), in: text) else { continue }
                let scheme = text[schemeRange].lowercased()
                if scheme != "http", scheme != "https" {
                    nonWebSchemes.insert(scheme)
                    XCTAssertEqual(scheme, "irisin", "\(file.path) has non-Irisin package manager scheme \(scheme)://")
                }
            }
        }

        XCTAssertGreaterThanOrEqual(textFilesChecked, primaryTextPaths.count)
        XCTAssertEqual(nonWebSchemes, ["irisin"])
        XCTAssertTrue(try XCTUnwrap(String(data: XCTUnwrap(byPath["index.html"]), encoding: .utf8)).contains("irisin://repository/add?url="))
        XCTAssertTrue(try XCTUnwrap(String(data: XCTUnwrap(byPath["scripts/update-repository.sh"]), encoding: .utf8)).contains("irisin://repository/add?url="))
        XCTAssertTrue(try XCTUnwrap(String(data: XCTUnwrap(byPath["README.md"]), encoding: .utf8)).contains("Irisin"))
    }
}
