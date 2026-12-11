import ApelinCore
@testable import ApelinEnvironment
@testable import ApelinGit
@testable import ApelinProject
@testable import ApelinProtocol
import Foundation
import XCTest

// MARK: - Local git service, excludes & path safety

final class GitServiceTests: XCTestCase {
    private func writeApelinFiles(_ f: GitServiceFixture, in root: URL) throws {
        try f.write(root, "Attachments/4b0c0f5e-0000-4000-8000-000000000001", "image")
        try f.write(root, ".Tweak.m.apelin-1F2E3D4C", "partial")
    }

    private func committedMode(_ path: String, in root: URL) throws -> String {
        let git = Process(), output = Pipe()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", root.path, "ls-tree", "HEAD", "--", path]
        git.standardOutput = output
        git.standardError = FileHandle.nullDevice
        try git.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        git.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
    }

    func testLocalOpsInitExcludesAndAuthorFromSettings() throws {
        let f = try GitServiceFixture(self)
        let id = "8a6f3c1e-0000-4000-8000-000000000002"
        let root = try f.project(name: "Hello", id: id, kind: "tweak", gitInit: true)
        try f.write(root, "main.c", "int x;\n")

        let status = try f.status(id)
        XCTAssertTrue(try status.branch == "main" && Set(status.entries.map(\.path)) == ["apelin-project.json", "main.c"] && f.status("Hello") == status)
        _ = try f.git.stage(GitStageRequest(projectID: id, paths: ["main.c", "apelin-project.json"]))
        XCTAssertTrue(try f.git.diff(GitDiffRequest(projectID: id, staged: true)).diff.contains("+int x;"))
        _ = try f.git.unstage(GitUnstageRequest(projectID: id, paths: ["apelin-project.json"]))
        let commit = try f.git.commit(GitCommitRequest(projectID: id, message: "Start", authorName: "A", authorEmail: "a@apelin.invalid"))
        XCTAssertEqual(try f.status(id).head, commit.commitID)

        try f.write(root, "x", "x\n")
        _ = try f.git.stage(GitStageRequest(projectID: "Hello", paths: ["x"]))
        try writeFile(#"{"authorName": "Settings Person", "authorEmail": "settings@apelin.invalid"}"#, to: f.home.layout.gitSettings)
        XCTAssertEqual(try f.git.commit(GitCommitRequest(projectID: "Hello", message: "From settings")).commitID.count, 40)

        // Older repository (`Hello`) has no excludes until Attachments/ appears, then backfills once.
        XCTAssertFalse(((try? f.read(root, ".git/info/exclude")) ?? "").contains("/Attachments/"))
        try writeApelinFiles(f, in: root)
        XCTAssertEqual(try f.status(id).entries.map(\.path), ["apelin-project.json"])
        let written = try f.read(root, ".git/info/exclude")
        XCTAssertTrue(try ProjectExcludes.apelinFiles.allSatisfy { p in written.components(separatedBy: "\n").count(where: { $0 == p }) == 1 } && f.status(id).entries.count == 1 && f.read(root, ".git/info/exclude") == written)

        // Fresh project: untouched main repo, takes import, excludes Apelin files.
        let (freshID, freshRoot) = try f.emptyWorkspace(name: "Fresh")
        let freshRepo = try GitRepository(at: freshRoot)
        XCTAssertTrue(freshRepo.isUntouched && freshRepo.head() == GitHead(branch: "main", commit: nil))
        XCTAssertNoThrow(try f.git.checkCloneInto(GitCloneIntoRequest(projectID: freshID, url: "/tmp/a.git")))
        try writeApelinFiles(f, in: freshRoot)
        XCTAssertTrue(try f.status(freshID).entries.map(\.path) == ["apelin-project.json"] && !f.git.diff(GitDiffRequest(projectID: freshID)).diff.contains("Attachments"))
        _ = try f.git.commit(GitCommitRequest(projectID: freshID, message: "First", all: true))
        try FileManager.default.removeItem(at: freshRoot.appendingPathComponent("Attachments"))
        XCTAssertEqual(try f.status(freshID).entries, [])

        // Explicit init creates main once with excludes.
        let plainID = "8a6f3c1e-0000-4000-8000-000000000108"
        let plainRoot = try f.project(name: "Plain", id: plainID, kind: "tweak")
        assertApelinError(.notFound, reason: .notARepository) { try f.status(plainID) }
        XCTAssertEqual(try f.git.initialize(GitInitRequest(projectID: plainID)), GitInitResponse(branch: "main"))
        XCTAssertTrue(try GitRepository(at: plainRoot).isUntouched)
        assertApelinError(.conflict) { try f.git.initialize(GitInitRequest(projectID: plainID)) }
        let exclude = try f.read(plainRoot, ".git/info/exclude")
        try writeApelinFiles(f, in: plainRoot)
        XCTAssertTrue(try ProjectExcludes.apelinFiles.allSatisfy { exclude.contains($0 + "\n") } && f.status(plainID).entries.map(\.path) == ["apelin-project.json"])
    }

    func testCommitAllAndExecutableBit() throws {
        let f = try GitServiceFixture(self)
        let id = "8a6f3c1e-0000-4000-8000-000000000109"
        let root = try f.project(name: "Plain", id: id, kind: "tweak")
        _ = try f.git.initialize(GitInitRequest(projectID: id))
        func commitAll(_ project: String, _ message: String) throws {
            _ = try f.git.commit(GitCommitRequest(projectID: project, message: message, authorName: "A", authorEmail: "a@apelin.invalid", all: true))
        }
        for (path, text) in [(".gitignore", "build/\n"), ("build/out.o", "o"), ("a.m", "a\n"), ("b.m", "b\n")] {
            try f.write(root, path, text)
        }
        try commitAll(id, "First")
        XCTAssertEqual(try f.status(id).entries, [])

        try f.write(root, "a.m", "a2\n")
        try FileManager.default.removeItem(at: root.appendingPathComponent("b.m"))
        try f.write(root, "c.m", "c\n")
        try commitAll(id, "Second")
        XCTAssertEqual(try f.status(id).entries, [])
        assertApelinError(.badRequest) { try commitAll(id, "Empty") }
        try f.write(root, "a.m", "a3\n")
        assertApelinError(.badRequest) { try f.git.commit(GitCommitRequest(projectID: id, message: "Staged only", authorName: "A", authorEmail: "a@apelin.invalid")) }

        // Mode changes (chmod +x) are staged and committed by `all: true` (issue #79).
        let execRoot = f.home.layout.data.projects.appendingPathComponent("Exec", isDirectory: true)
        try FileManager.default.createDirectory(at: execRoot, withIntermediateDirectories: true)
        try EmptyRepository.make(in: execRoot)
        let script = execRoot.appendingPathComponent("Scripts/release.sh")
        try writeFile("#!/bin/sh\necho release\n", to: script)
        XCTAssertEqual(chmod(script.path, 0o644), 0)
        try commitAll("Exec", "Add")
        XCTAssertEqual(try committedMode("Scripts/release.sh", in: execRoot), "100644")
        XCTAssertEqual(chmod(script.path, 0o755), 0)
        XCTAssertEqual(try f.status("Exec").entries.map(\.path), ["Scripts/release.sh"])
        try commitAll("Exec", "Exec")
        XCTAssertEqual(try committedMode("Scripts/release.sh", in: execRoot), "100755")
    }

    func testPathsProjectsAndCloneChecks() throws {
        let f = try GitServiceFixture(self, localRemotes: false)
        let root = try f.project(name: "Hello", id: "8a6f3c1e-0000-4000-8000-000000000002", kind: "tweak", gitInit: true)
        try f.write(f.home.home, "outside", "secret\n")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: f.home.home.path)

        for path in ["../outside", "/etc/passwd", "link/outside", ""] {
            XCTAssertThrowsError(try f.git.stage(GitStageRequest(projectID: "Hello", paths: [path])), path) {
                XCTAssertTrue([.badRequest, .denied].contains(($0 as? ApelinError)?.code), "\(path): \($0)")
            }
        }
        XCTAssertThrowsError(try f.git.diff(GitDiffRequest(projectID: "Hello", path: "../outside")))
        for badID in ["..", "../Projects", "Nope", "Hello/..", "/"] {
            XCTAssertThrowsError(try f.status(badID), badID)
        }
        try FileManager.default.createSymbolicLink(atPath: f.home.layout.data.projects.appendingPathComponent("Away").path, withDestinationPath: f.home.home.path)
        assertApelinError(.notFound) { try f.status("Away") }

        assertApelinError(.conflict) { try f.git.checkClone(GitCloneRequest(url: "https://github.com/a/b.git", branch: "main", projectName: "Hello")) }
        assertApelinError(.badRequest) { try f.git.checkClone(GitCloneRequest(url: "https://github.com/a/b.git", branch: "main", projectName: "../x")) }
        assertApelinError(.badRequest) { try f.git.checkClone(GitCloneRequest(url: "ssh://github.com/a/b.git", branch: "main", projectName: "New")) }
        XCTAssertNoThrow(try f.git.checkClone(GitCloneRequest(url: "https://github.com/a/b.git", branch: "main", projectName: "New")))
    }
}

// MARK: - Environment worker lifecycle

final class EnvironmentWorkerTests: XCTestCase {
    func testImportRunsAsTaskAndResumesCleanly() async throws {
        let f = try GitServiceFixture(self, localRemotes: false)
        try SDKFixture.make(at: f.home.inbox.appendingPathComponent("iPhoneOS99.0.sdk"))
        let taskID = TaskID("resumed-import"), partial = f.home.layout.staging.appendingPathComponent("\(taskID.rawValue)/partial")
        try writeFile("half", to: partial)

        var ids: [String] = []
        for attempt in 0 ..< 2 {
            let (worker, log) = f.worker()
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            let state = try await runTask(worker, SDKImportRequest(source: .inbox(path: "iPhoneOS99.0.sdk")), taskID: taskID, resumed: attempt > 0, log: log)
            XCTAssertTrue(state["state"]?.stringValue == TaskState.succeeded.rawValue && log.last("result")?.value(at: "sdk.canonicalName")?.stringValue == "iphoneos99.0" && log.kinds.last == TaskEvent.stateKind)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.home.layout.staging.appendingPathComponent(taskID.rawValue).path))
            ids.append(log.last("result")?.value(at: "sdk.id")?.stringValue ?? "")
            let listed = try await decodeReply(worker, SDKListRequest())
            XCTAssertEqual(listed.sdks.map(\.canonicalName), ["iphoneos99.0"])
        }
        XCTAssertTrue(ids[0] == ids[1] && SDKStore(layout: f.home.layout).list().count == 1)
    }

    func testCutOffCloneSweptAndResumedCloneMatchesOwnTask() async throws {
        let f = try GitServiceFixture(self, localRemotes: false)
        let projects = f.home.layout.data.projects
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("Half/.git/objects"), withIntermediateDirectories: true)
        try f.write(projects, "Mine/notes.txt", "mine")
        for (marker, target) in [("task-a", "Half"), ("task-b", "Mine"), ("task-c", "../Mine")] {
            try f.write(f.home.layout.cloneMarkers, marker, target)
        }
        let (worker, log) = f.worker()
        XCTAssertTrue(!FileManager.default.fileExists(atPath: projects.appendingPathComponent("Half").path) && FileManager.default.fileExists(atPath: projects.appendingPathComponent("Mine/notes.txt").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.home.layout.cloneMarkers.path), [])
        XCTAssertNoThrow(try f.git.checkClone(GitCloneRequest(url: "https://github.com/a/b.git", branch: "main", projectName: "Half")))

        let req = GitCloneRequest(url: "https://github.com/a/b.git", branch: "main", projectName: "Cloned")
        let repo = try GitRepository.create(at: projects.appendingPathComponent("Cloned", isDirectory: true))
        _ = try f.commit(["main.c": "int x;\n"], in: repo, message: "Start")
        try repo.addRemote("origin", url: req.url)
        try repo.setLocalConfigValue("other-task", for: "apelin.cloneTask")

        let refused = try await send(worker, req, taskID: TaskID("my-task"), resumed: true)
        assertApelinError(.conflict) { try refused.result.get() }
        let state = try await runTask(worker, req, taskID: TaskID("other-task"), resumed: true, log: log)
        XCTAssertEqual(state["state"]?.stringValue, TaskState.succeeded.rawValue)
    }

    func testResumedCloneOverTheNetwork() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["APELIN_SKIP_NETWORK_TESTS"] != nil, "APELIN_SKIP_NETWORK_TESTS is set")
        let f = try GitServiceFixture(self, localRemotes: false)
        let req = GitCloneRequest(url: "https://github.com/libgit2/TestGitRepository.git", branch: "first-merge", projectName: "Cloned"), taskID = TaskID("clone-task")
        XCTAssertEqual(try f.git.clone(req, into: f.git.checkClone(req), taskID: taskID, reporter: .silent)["commit"]?.stringValue, "0966a434eb1a025db6b71485ab63a3bfbea520b6")

        let (worker, log) = f.worker()
        let state = try await runTask(worker, req, taskID: taskID, resumed: true, log: log)
        XCTAssertTrue(try state["state"]?.stringValue == TaskState.succeeded.rawValue && log.last("result")?["commit"]?.stringValue == "0966a434eb1a025db6b71485ab63a3bfbea520b6" && f.status("Cloned").branch == "first-merge")
        let fresh = try await send(worker, req, taskID: TaskID("new"))
        let elsewhere = try await send(worker, GitCloneRequest(url: "https://github.com/a/b.git", branch: "first-merge", projectName: "Cloned"), taskID: taskID, resumed: true)
        XCTAssertThrowsError(try fresh.result.get())
        XCTAssertThrowsError(try elsewhere.result.get())
    }

    func testBadRequestsAreRepliesAndCancelStopsTask() async throws {
        let f = try GitServiceFixture(self, localRemotes: false)
        let (worker, log) = f.worker()
        let badSDK = try await send(worker, SDKImportRequest(source: .url("http://example.com/x.zip")), taskID: TaskID.make())
        let badTC = try await send(worker, ToolchainSetupRequest(components: []), taskID: TaskID.make())
        XCTAssertThrowsError(try badSDK.result.get())
        XCTAssertThrowsError(try badTC.result.get())
        XCTAssertEqual(worker.activeTasks, [])
        let root = try SDKFixture.make(at: f.home.inbox.appendingPathComponent("iPhoneOS99.0.sdk"))
        for index in 0 ..< 400 {
            try Data(count: 64 * 1024).write(to: root.appendingPathComponent("usr/lib/blob\(index).dat"))
        }
        let taskID = TaskID("cancel-me")
        _ = try await send(worker, SDKImportRequest(source: .inbox(path: "iPhoneOS99.0.sdk")), taskID: taskID).result.get()
        worker.cancel(taskID)
        let state = await log.waitForTerminalState()
        XCTAssertTrue(state?["state"]?.stringValue == TaskState.cancelled.rawValue && SDKStore(layout: f.home.layout).list().isEmpty)
    }
}

// MARK: - Console scripts

final class ConsoleScriptTests: XCTestCase {
    func testScriptsDecode() throws {
        let scripts = (0 ..< 5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }.appendingPathComponent("Documents/Console/scripts")
        let names = try FileManager.default.contentsOfDirectory(atPath: scripts.path).filter { name in ["i2-", "r1-", "t1-", "t2-"].contains { name.hasPrefix($0) } && name.hasSuffix(".json") }
        XCTAssertEqual(Set(names), ["i2-sdk-import.json", "i2-git.json", "i2-git-commit.json", "i2-git-remote.json", "r1-resume-build.json", "r1-resume-sdk-import.json", "t1-toolchain-setup.json", "t2-toolchain-remove.json"])
        for name in names {
            let script = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: scripts.appendingPathComponent(name)))
            guard case let .array(steps)? = script["steps"] else { return XCTFail("\(name) has no steps") }
            for step in steps where !["expect", "wait"].contains(step["op"]?.stringValue ?? "") {
                let operation = try XCTUnwrap(try AppOperation(rawValue: XCTUnwrap(step["op"]?.stringValue)), name)
                XCTAssertNoThrow(try decode(operation.requestType, step["request"] ?? .object([:])), "\(name): \(operation)")
            }
        }
    }

    private func decode<R: OperationRequest>(_: R.Type, _ value: JSONValue) throws {
        _ = try value.decode(R.self)
    }
}
