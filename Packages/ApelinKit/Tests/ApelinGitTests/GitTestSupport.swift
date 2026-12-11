import ApelinCore
@testable import ApelinGit
import Darwin
import Foundation
import XCTest

let testAuthor = GitSignature(name: "Apelin Test", email: "test@apelin.invalid")

struct TestRemote {
    let base: URL
    let bare: URL
    let seed: GitRepository
    var url: String {
        bare.path
    }

    func dir(_ name: String, create: Bool = false) throws -> URL {
        let folder = base.appendingPathComponent(name, isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return folder
    }

    func clone(branch: String? = nil, name: String? = nil) throws -> GitRepository {
        let folder = try dir(name ?? "clone-\(UUID().uuidString)", create: true)
        _ = try GitClone.into(folder, url: bare.path, branch: branch)
        return try GitRepository(at: folder)
    }

    func mainCommit() throws -> String? {
        try clone().head().commit
    }
}

func loopbackAddress(port: UInt16 = 0) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return address
}

func launchGit(_ arguments: [String]) -> Process? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    return (try? process.run()) != nil ? process : nil
}

extension XCTestCase {
    func scratch(_ prefix: String = "apelin-git") -> URL {
        let base = URL(fileURLWithPath: CanonicalPath.resolve(NSTemporaryDirectory())!, isDirectory: true)
        let url = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func makeRepo(_ prefix: String = "apelin-git", branch: String = "main") throws -> GitRepository {
        try GitRepository.create(at: scratch(prefix), initialBranch: branch)
    }

    func write(_ text: String, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String, in root: URL) -> String? {
        FileManager.default.contents(atPath: root.appendingPathComponent(path).path).map { String(decoding: $0, as: UTF8.self) }
    }

    @discardableResult
    func commit(_ files: [String: String], in repository: GitRepository, message: String) throws -> String {
        for (path, text) in files {
            try write(text, path, in: repository.workdir)
        }
        try repository.stage(Array(files.keys))
        return try repository.commit(message: message, author: testAuthor)
    }

    @discardableResult
    func pushCommit(_ files: [String: String], in repository: GitRepository, message: String) throws -> String {
        let id = try commit(files, in: repository, message: message)
        _ = try repository.push()
        return id
    }

    func makeRemote(commits: [([String: String], String)] = [(["README": "one\n"], "First")], prefix: String = "apelin-remote") throws -> TestRemote {
        let base = scratch(prefix)
        let bare = base.appendingPathComponent("remote.git", isDirectory: true)
        try GitRepository.createBare(at: bare)
        let seed = try GitRepository.create(at: base.appendingPathComponent("seed", isDirectory: true))
        for (files, message) in commits {
            try commit(files, in: seed, message: message)
        }
        try seed.addRemote("origin", url: bare.path)
        _ = try seed.push()
        return TestRemote(base: base, bare: bare, seed: seed)
    }

    func assertGitError(_ kind: GitError.Kind, containing words: [String] = [], file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> some Any) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual((error as? GitError)?.kind, kind, "\(error)", file: file, line: line)
            for fragment in words {
                XCTAssertTrue("\(error)".contains(fragment), "\(error)", file: file, line: line)
            }
        }
    }
}
