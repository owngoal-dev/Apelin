import ApelinCore
@testable import ApelinEnvironment
import ApelinProtocol
import XCTest

final class ProjectArchivesTests: XCTestCase {
    private func archive(_ entries: [ArchiveFixture.Entry], kind: ArchiveFixture.Kind = .zip, in root: URL, named name: String = "Attachments/5f0c") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ArchiveFixture.write(entries, kind: kind, to: url)
    }

    private func extract(_ home: TemporaryHome, _ id: String, _ path: String = "Attachments/5f0c", to destination: String) throws -> ArchiveExtractResult {
        let archives = ProjectArchives(layout: home.layout)
        let staging = try home.layout.makeStaging("extract-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        return try archives.run(archives.prepare(ArchiveExtractRequest(projectID: id, path: path, destination: destination)), staging: staging, reporter: .silent)
    }

    func testProjectAndChatWorkspaceTakeAnArchiveWithoutItsRepository() throws {
        let home = try TemporaryHome(self), chat = UUID().uuidString
        let roots = ["Hello": home.layout.data.projects.appendingPathComponent("Hello"), "temporary:" + chat: home.layout.data.root.appendingPathComponent("Temporary/" + chat)]
        let entries = [
            ArchiveFixture.Entry(name: "src", directory: true), ArchiveFixture.Entry(name: "src/main.c", data: Data("int main;".utf8)),
            ArchiveFixture.Entry(name: "run.sh", data: Data("true".utf8), mode: 0o755),
            ArchiveFixture.Entry(name: "src/.git/hooks/pre-commit", data: Data("id".utf8), mode: 0o755), ArchiveFixture.Entry(name: ".GIT/config", data: Data("x".utf8)),
        ]
        for (id, root) in roots {
            for kind in [ArchiveFixture.Kind.zip, .tarXZ, .tarZstd] {
                let name = "Attachments/\(kind)", folder = "Unpacked/\(kind)"
                try archive(entries, kind: kind, in: root, named: name)
                XCTAssertEqual(try extract(home, id, name, to: folder), ArchiveExtractResult(extracted: 3, skipped: 2))
                let unpacked = root.appendingPathComponent(folder)
                XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: unpacked.path).sorted(), ["run.sh", "src", "src/main.c"])
                XCTAssertEqual(try String(contentsOf: unpacked.appendingPathComponent("src/main.c"), encoding: .utf8), "int main;")
                XCTAssertTrue(FileManager.default.isExecutableFile(atPath: unpacked.appendingPathComponent("run.sh").path))
            }
        }
        assertApelinError(.notFound) { try self.extract(home, "temporary:" + UUID().uuidString, to: "out") }
        assertApelinError(.notFound) { try self.extract(home, "temporary:../Projects/Hello", to: "out") }
    }

    func testNamesFromAChineseWindowsZipAreRead() throws {
        let home = try TemporaryHome(self), root = home.layout.data.projects.appendingPathComponent("Hello"), zip = root.appendingPathComponent("a.zip")
        try archive([ArchiveFixture.Entry(name: "QQQQ/QQQQ.txt", data: Data("x".utf8))], in: root, named: "a.zip")
        var bytes = try Data(contentsOf: zip)
        while let found = bytes.range(of: Data("QQQQ".utf8)) {
            bytes.replaceSubrange(found, with: [0xD6, 0xD0, 0xCE, 0xC4])
        }
        try bytes.write(to: zip)
        XCTAssertEqual(try extract(home, "Hello", "a.zip", to: "a").extracted, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a/中文/中文.txt"), encoding: .utf8), "x")
    }

    func testRefusalsLeaveNothingBehind() throws {
        let home = try TemporaryHome(self), root = home.layout.data.projects.appendingPathComponent("Hello")
        try archive([ArchiveFixture.Entry(name: "a", data: Data("a".utf8))], in: root)
        try archive([ArchiveFixture.Entry(name: "a", data: Data("a".utf8)), ArchiveFixture.Entry(name: "../../escape", data: Data("x".utf8))], in: root, named: "evil.zip")
        try archive([ArchiveFixture.Entry(name: ".git/config", data: Data("x".utf8))], in: root, named: "repository.zip")
        try Data("plain text".utf8).write(to: root.appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("away").path, withDestinationPath: home.home.path)
        let before = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()

        assertApelinError(.conflict) { try self.extract(home, "Hello", to: "Attachments") }
        assertApelinError(.conflict) { try self.extract(home, "Hello", to: "notes.txt") }
        for destination in ["", ".", "../out", "/tmp/out", ".git", "sub/.Git/hooks"] {
            assertApelinError(.badRequest) { try self.extract(home, "Hello", to: destination) }
        }
        assertApelinError(.denied) { try self.extract(home, "Hello", to: "away/out") }
        assertApelinError(.notFound) { try self.extract(home, "Hello", "missing.zip", to: "out") }
        for path in ["Attachments", "notes.txt", "evil.zip", "repository.zip", "../Hello/evil.zip"] {
            assertApelinError(.badRequest) { try self.extract(home, "Hello", path, to: "deep/out") }
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.layout.data.projects.appendingPathComponent("escape").path))
    }

    func testTheWorkerRunsItAsATask() async throws {
        let home = try TemporaryHome(self), log = EventLog(), root = home.layout.data.projects.appendingPathComponent("Hello")
        try archive([ArchiveFixture.Entry(name: "a", data: Data("a".utf8))], in: root)
        let worker = EnvironmentWorker(layout: home.layout, backend: FakeBackend(), installer: FakeInstaller()) { _, kind, payload in log.append(kind, payload) }
        let state = try await runTask(worker, ArchiveExtractRequest(projectID: "Hello", path: "Attachments/5f0c", destination: "out"), taskID: TaskID("extract"), log: log)
        XCTAssertEqual(state["state"]?.stringValue, TaskState.succeeded.rawValue)
        XCTAssertEqual(try log.events.first { $0.0 == "result" }?.1?.decode(ArchiveExtractResult.self), ArchiveExtractResult(extracted: 1, skipped: 0))
    }
}
