@testable import ApelinCore
import Foundation
import XCTest

func withTempDir<T>(_ body: (URL) throws -> T) throws -> T {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("apelin-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let resolved = URL(fileURLWithPath: CanonicalPath.resolve(url.path)!, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: resolved) }
    return try body(resolved)
}

func withTempDirAsync<T>(_ body: (URL) async throws -> T) async throws -> T {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("apelin-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let resolved = URL(fileURLWithPath: CanonicalPath.resolve(url.path)!, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: resolved) }
    return try await body(resolved)
}

final class ApelinCoreTests: XCTestCase {
    func testCanonicalPathProjectNameDataFolderAndJSONValue() throws {
        XCTAssertTrue(CanonicalPath.containsNUL("/tmp/a\u{0}b"))
        XCTAssertNil(CanonicalPath.resolve("/tmp\u{0}/x"))
        XCTAssertTrue(CanonicalPath.isCanonical("/a/b/c", inside: "/a/b"))
        XCTAssertTrue(CanonicalPath.isCanonical("/a/b", inside: "/a/b"))
        XCTAssertFalse(CanonicalPath.isCanonical("/a/bc", inside: "/a/b"))
        XCTAssertFalse(CanonicalPath.isCanonical("/a", inside: "/a/b"))
        XCTAssertTrue(CanonicalPath.isPlainRelative("Sources/Tweak.m"))
        for bad in ["../x", "a/../../x", "/etc/passwd", ""] {
            XCTAssertFalse(CanonicalPath.isPlainRelative(bad), bad)
        }

        let nameRules: [(String, ProjectName.Problem?)] = [
            ("Hello Tweak", nil), ("", .empty), ("a/b", .containsSlash), ("a\u{0}", .containsNUL),
            (".", .dotName), ("..", .dotName), (".hidden", .leadingDot), ("a\nb", .containsControlCharacter),
            (String(repeating: "x", count: 256), .tooLong),
        ]
        for (name, problem) in nameRules {
            XCTAssertEqual(ProjectName.validate(name), problem, name)
        }

        let mobile = DataFolder(home: "/var/mobile")
        XCTAssertEqual(mobile.root.path, "/var/mobile/Documents/wiki.qaq.apelin")
        XCTAssertEqual(mobile.project(named: "Hello")?.path, "/var/mobile/Documents/wiki.qaq.apelin/Projects/Hello")
        XCTAssertNil(mobile.project(named: "../x"))

        try withTempDir { base in
            let (inside, outside) = (base.appendingPathComponent("inside"), base.appendingPathComponent("outside"))
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let link = inside.appendingPathComponent("escape")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertFalse(CanonicalPath.resolved(link.path, isInside: inside.path))
            XCTAssertTrue(CanonicalPath.resolved(inside.path, isInside: base.path))

            let folder = DataFolder(root: base)
            try folder.makeLevels(to: folder.consoleInbox)
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.consoleInbox.path, isDirectory: &isDir) && isDir.boolValue)
            XCTAssertThrowsError(try folder.makeLevels(to: URL(fileURLWithPath: "/tmp/elsewhere")))

            let project = try XCTUnwrap(folder.project(named: "Example"))
            try folder.makeLevels(to: project)
            let keep = base.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: keep)
            try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("link"), withDestinationURL: keep)
            try folder.removeProject(named: "Example"); try folder.removeProject(named: "Example")
            XCTAssertFalse(FileManager.default.fileExists(atPath: project.path))
            XCTAssertEqual(try String(contentsOf: keep), "keep")
            try FileManager.default.createSymbolicLink(at: project, withDestinationURL: base)
            for bad in ["Example", "../keep.txt", "bad\u{0}name"] {
                XCTAssertThrowsError(try folder.removeProject(named: bad))
            }
            XCTAssertEqual(try String(contentsOf: keep), "keep")
        }

        try withTempDir { base in
            let folder = DataFolder(root: base)
            let other = base.appendingPathComponent("other/Example")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: folder.projects, withDestinationURL: other.deletingLastPathComponent())
            XCTAssertThrowsError(try folder.removeProject(named: "Example"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        }

        let value = try JSONCoding.decode(JSONValue.self, from: Data(#"{"a":{"b":[1,{"c":"x"}]},"n":2.5,"t":true,"z":null}"#.utf8))
        XCTAssertEqual(value.value(at: "a.b.1.c"), .string("x"))
        XCTAssertEqual(value.value(at: "a.b.0"), .number(1))
        XCTAssertEqual(value.value(at: "t"), .bool(true)); XCTAssertEqual(value.value(at: "z"), .null)
        XCTAssertNil(value.value(at: "a.missing"))
        XCTAssertEqual(try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(value)), value)
        XCTAssertEqual(try String(decoding: JSONCoding.encode(JSONValue.number(3)), as: UTF8.self), "3")
    }

    func testBootstrapRootPathAndHostSigning() throws {
        let old = "/private/var/containers/Bundle/Application/.jbroot-F1E6FD3C82204430"
        let new = "/private/var/containers/Bundle/Application/.jbroot-809D56B82B2E1CEA"
        XCTAssertTrue(BootstrapRootPath.isRootName(".jbroot-F1E6FD3C82204430"))
        XCTAssertTrue(BootstrapRootPath.isRootName(".jbroot-809D56B82B2E1CEA"))
        for bad in [".jbroot-F1E6FD3C82204431", ".jbroot", ".jbroot-test"] {
            XCTAssertFalse(BootstrapRootPath.isRootName(Substring(bad)), bad)
        }
        XCTAssertEqual(BootstrapRootPath.rebased(old + "/usr/lib/x", onto: new + "/var/mobile/Documents/wiki.qaq.apelin"), new + "/usr/lib/x")
        XCTAssertEqual(BootstrapRootPath.rebased(old, onto: new), new)
        let shortOld = "/var/containers/Bundle/Application/.jbroot-F1E6FD3C82204430/usr/lib"
        XCTAssertEqual(BootstrapRootPath.rebased(shortOld, onto: new + "/var/mobile"), "/var/containers/Bundle/Application/.jbroot-809D56B82B2E1CEA/usr/lib")
        XCTAssertEqual(BootstrapRootPath.rebased(shortOld, onto: old + "/var/mobile"), shortOld)
        XCTAssertEqual(BootstrapRootPath.belowRoot(old + "/etc/hosts"), "etc/hosts")
        XCTAssertEqual(BootstrapRootPath.belowRoot(new + "/etc/hosts"), "etc/hosts")
        XCTAssertEqual(BootstrapRootPath.belowRoot(old), "")
        XCTAssertNil(BootstrapRootPath.belowRoot("/var/jb/etc/hosts"))
        XCTAssertEqual(BootstrapRootPath.rebased("/var/jb/usr/lib/x", onto: new + "/var/mobile"), "/var/jb/usr/lib/x")
        XCTAssertEqual(BootstrapRootPath.rebased(old + "/usr/lib", onto: "/var/jb"), old + "/usr/lib")

        try withTempDir { base in
            func makeRoot(_ name: String = ".jbroot-F1E6FD3C82204430", files: [String] = []) throws -> String {
                let dir = base.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for f in files {
                    FileManager.default.createFile(atPath: dir.appendingPathComponent(f).path, contents: Data("1900".utf8))
                }
                return dir.path
            }
            let marked = try makeRoot(files: [".thebootstrapped"])
            XCTAssertTrue(HostSigning.isRoothideBootstrap(installRoot: marked))
            XCTAssertEqual(HostSigning.toolchainRefusal(installRoot: marked), HostSigning.bootstrapRefusal)
            XCTAssertTrue(try HostSigning.isRoothideBootstrap(installRoot: makeRoot(".jbroot-809D56B82B2E1CEA", files: [".bootstrapped"])))
            let link = base.appendingPathComponent("installroot").path
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: marked)
            XCTAssertTrue(HostSigning.isRoothideBootstrap(installRoot: link))
            XCTAssertTrue(HostSigning.isRoothideBootstrap(installRoot: marked + "/"))

            for other in try [makeRoot("d", files: [".installed_dopamine"]), makeRoot("jb", files: [".thebootstrapped"]),
                              makeRoot(".jbroot-F1E6FD3C82204431", files: [".thebootstrapped"]),
                              base.appendingPathComponent(".jbroot-809D56B82B2E1CEA-missing").path, "/var/jb"]
            {
                XCTAssertNil(HostSigning.toolchainRefusal(installRoot: other), other)
            }
            let dirMark = try makeRoot(".jbroot-F1E6FD3C82204430-dir")
            try FileManager.default.createDirectory(atPath: dirMark + "/.thebootstrapped", withIntermediateDirectories: false)
            XCTAssertFalse(HostSigning.isRoothideBootstrap(installRoot: dirMark))
            let linked = base.appendingPathComponent("sub/.jbroot-809D56B82B2E1CEA", isDirectory: true)
            try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
            let target = base.appendingPathComponent("elsewhere").path
            FileManager.default.createFile(atPath: target, contents: Data())
            try FileManager.default.createSymbolicLink(atPath: linked.path + "/.thebootstrapped", withDestinationPath: target)
            XCTAssertFalse(HostSigning.isRoothideBootstrap(installRoot: linked.path))
        }
    }

    func testPreservedListAndUnreadableFileSetAside() throws {
        struct Record: Codable, Equatable {
            enum Kind: String, Codable { case c, swift }
            var id: String; var kind: Kind; var made: Date
        }
        for (encoder, decoder) in [(JSONEncoder(), JSONDecoder()), (JSONCoding.encoder(), JSONCoding.decoder())] {
            let good = Record(id: "a", kind: .c, made: Date(timeIntervalSince1970: 1_700_000_000))
            let goodJSON = try String(decoding: encoder.encode(good), as: UTF8.self)
            var list = try decoder.decode(PreservedList<Record>.self, from: Data(#"[\#(goodJSON),{"id":"b","kind":"rust","made":0},{"id":"c"}]"#.utf8))
            XCTAssertEqual(list.items, [good]); XCTAssertEqual(list.unreadable.count, 2)
            list.items.append(Record(id: "d", kind: .swift, made: good.made))
            let again = try decoder.decode(PreservedList<Record>.self, from: encoder.encode(list))
            XCTAssertEqual(again.items.map(\.id), ["a", "d"]); XCTAssertEqual(again.unreadable, list.unreadable)
        }
        try withTempDir { folder in
            let file = folder.appendingPathComponent("registry.json")
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            try Data("{".utf8).write(to: file)
            let first = try XCTUnwrap(UnreadableFile.setAside(file, now: now))
            XCTAssertEqual(first.lastPathComponent, "registry.json.unreadable-1800000000")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            try Data("{".utf8).write(to: file)
            let second = try XCTUnwrap(UnreadableFile.setAside(file, now: now))
            XCTAssertEqual(second.lastPathComponent, "registry.json.unreadable-1800000000-2")
            XCTAssertEqual(try Data(contentsOf: first), Data("{".utf8))
            XCTAssertNil(UnreadableFile.setAside(file, now: now))
        }
    }
}
