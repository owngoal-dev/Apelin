import ApelinCore
import Foundation
import XCTest

final class CustomInstructionsStoreTests: XCTestCase {
    private let projectID = "6f1c5b0e-0000-4000-8000-00000000beef"
    private func file(_ root: URL, _ rel: String) -> URL {
        root.appendingPathComponent("Instructions/" + rel)
    }

    func testScopesBoundsKeysAndStaleSaves() throws {
        try withTempDir { root in
            let store = CustomInstructionsStore(root: root)
            XCTAssertEqual(store.read(.allChats), SavedInstructions.none)
            XCTAssertEqual(try store.load(.project(projectID)), .init(text: "", setAside: nil))
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.path))

            try store.save("  Check my premises first.\n\n", for: .allChats, replacing: "")
            try store.save("Package each patch on its own.", for: .project(projectID), replacing: "")
            XCTAssertEqual(store.read(.allChats), .text("Check my premises first."))
            XCTAssertEqual(store.read(.project(projectID)), .text("Package each patch on its own."))
            XCTAssertEqual(store.read(.project("another-project")), SavedInstructions.none)
            XCTAssertEqual(try String(contentsOf: file(root, "global.md"), encoding: .utf8), "Check my premises first.\n")
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file(root, "global.md").path)[.posixPermissions] as? Int, 0o600)

            // Stale window cannot undo another save or clear.
            let window = try store.load(.allChats).text
            try CustomInstructionsStore(root: root).save(" \n", for: .allChats, replacing: "Check my premises first.")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(root, "global.md").path))
            XCTAssertThrowsError(try store.save("Edited.", for: .allChats, replacing: window)) { XCTAssertEqual($0 as? CustomInstructionsError, .changed) }
            XCTAssertThrowsError(try store.save("New.", for: .allChats, replacing: "Other")) { XCTAssertEqual($0 as? CustomInstructionsError, .changed) }
            XCTAssertEqual(store.projectIDs(), [projectID])

            // Bounds and invalid keys / contents
            let most = String(repeating: "规", count: CustomInstructionsStore.maximumCharacters)
            try store.save(most, for: .allChats, replacing: "")
            XCTAssertEqual(store.read(.allChats), .text(most))
            XCTAssertThrowsError(try store.save(most + "x", for: .allChats, replacing: most)) { XCTAssertEqual($0 as? CustomInstructionsError, .tooLong) }
            XCTAssertThrowsError(try store.save("a\u{0}b", for: .allChats, replacing: most)) { XCTAssertEqual($0 as? CustomInstructionsError, .invalidContent) }
            for key in ["temporary:6f1c5b0e", "../global", "", "-x", ".hidden", String(repeating: "a", count: 65), "a/b", "café"] {
                XCTAssertFalse(CustomInstructionsStore.isProjectKey(key), key)
                XCTAssertThrowsError(try store.save("x", for: .project(key), replacing: "")) { XCTAssertEqual($0 as? CustomInstructionsError, .invalidProject) }
                XCTAssertEqual(store.read(.project(key)), SavedInstructions.none)
            }
            XCTAssertTrue(CustomInstructionsStore.isProjectKey(projectID) && CustomInstructionsStore.isProjectKey("project-1A2B3C4D"))
            for bytes in [Data(String(repeating: "a", count: CustomInstructionsStore.maximumCharacters + 1).utf8),
                          Data([0xFF, 0xFE, 0x41]), Data("a\u{0}b".utf8), Data(count: CustomInstructionsStore.maximumBytes + 1)]
            {
                try bytes.write(to: file(root, "global.md"))
                XCTAssertEqual(store.read(.allChats), .unreadable)
            }
        }
    }

    func testExpandedInstructionLimitsPerScope() throws {
        XCTAssertEqual(CustomInstructionsStore.maximumCharacters, 20_000)
        XCTAssertEqual(CustomInstructionsStore.maximumBytes, 128 * 1024)
        let maxBody = 128 * 1024 - 1
        XCTAssertEqual(CustomInstructionsStore.maximumTextBytes, maxBody)
        let characters = String(repeating: "☀️", count: 20_000)
        let emoji = "👨‍👩‍👧‍👦"
        let (count, remainder) = maxBody.quotientAndRemainder(dividingBy: emoji.utf8.count)
        let bytes = String(repeating: emoji, count: count) + String(repeating: "x", count: remainder)
        XCTAssertLessThan(bytes.count + 1, 20_000)
        XCTAssertEqual(bytes.utf8.count, maxBody)
        try withTempDir { root in
            let store = CustomInstructionsStore(root: root)
            for scope in [InstructionsScope.allChats, .project(projectID)] {
                try store.save(characters, for: scope, replacing: "")
                XCTAssertEqual(store.read(scope), .text(characters))
                XCTAssertThrowsError(try store.save(characters + "x", for: scope, replacing: characters)) {
                    XCTAssertEqual($0 as? CustomInstructionsError, .tooLong)
                }
                let draft = CustomInstructionsStore.Draft(" " + bytes + " ")
                XCTAssertEqual(draft.byteCount, maxBody)
                XCTAssertNil(draft.validationError)
                try store.save(bytes, for: scope, replacing: characters)
                XCTAssertEqual(store.read(scope), .text(bytes))
                XCTAssertEqual(CustomInstructionsStore.Draft(bytes + "x").validationError, .tooLong)
                XCTAssertThrowsError(try store.save(bytes + "x", for: scope, replacing: bytes)) {
                    XCTAssertEqual($0 as? CustomInstructionsError, .tooLong)
                }
                XCTAssertEqual(store.read(scope), .text(bytes))
            }
        }
    }

    func testUnsafeFilesLinksSetAsideAndGoneProjectCleanup() throws {
        try withTempDir { root in
            let store = CustomInstructionsStore(root: root)
            try store.save("Mine.", for: .allChats, replacing: "")
            let (global, outside) = (file(root, "global.md"), root.appendingPathComponent("outside.md"))
            try Data("Someone else's.".utf8).write(to: outside)
            try FileManager.default.removeItem(at: global)
            try FileManager.default.createSymbolicLink(at: global, withDestinationURL: outside)
            XCTAssertEqual(store.read(.allChats), .unreadable)
            XCTAssertThrowsError(try store.save("New.", for: .allChats, replacing: "")) { XCTAssertEqual($0 as? CustomInstructionsError, .changed) }
            let loaded = try store.load(.allChats)
            let aside = try XCTUnwrap(loaded.setAside)
            XCTAssertEqual(loaded.text, ""); XCTAssertTrue(aside.hasPrefix("global.md.unreadable-"))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file(root, aside).path), outside.path)
            XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "Someone else's.")
            try store.save("New.", for: .allChats, replacing: loaded.text)

            let other = root.appendingPathComponent("other.md")
            try FileManager.default.linkItem(at: global, to: other)
            XCTAssertEqual(store.read(.allChats), .unreadable)
            try FileManager.default.removeItem(at: other)
            try FileManager.default.setAttributes([.posixPermissions: 0o622], ofItemAtPath: global.path)
            XCTAssertEqual(store.read(.allChats), .unreadable)
            let again = try store.load(.allChats)
            XCTAssertNotNil(again.setAside); XCTAssertNotEqual(again.setAside, aside)
            XCTAssertEqual(store.read(.allChats), SavedInstructions.none)
        }

        try withTempDir { root in
            let store = CustomInstructionsStore(root: root)
            let elsewhere = root.appendingPathComponent("Elsewhere", isDirectory: true)
            try FileManager.default.createDirectory(at: elsewhere.appendingPathComponent("Projects"), withIntermediateDirectories: true)
            try Data("Planted.".utf8).write(to: elsewhere.appendingPathComponent("global.md"))
            try FileManager.default.createSymbolicLink(at: store.folder, withDestinationURL: elsewhere)
            XCTAssertEqual(store.read(.allChats), .unreadable); XCTAssertNil(store.projectIDs())
            XCTAssertThrowsError(try store.load(.allChats)) { XCTAssertEqual($0 as? CustomInstructionsError, .unsafeFile) }
            XCTAssertThrowsError(try store.save("x", for: .allChats, replacing: "")) { XCTAssertEqual($0 as? CustomInstructionsError, .unsafeFile) }
            try FileManager.default.removeItem(at: store.folder)
            try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: store.folder.appendingPathComponent("Projects"), withDestinationURL: elsewhere.appendingPathComponent("Projects"))
            XCTAssertEqual(store.read(.project(projectID)), .unreadable)
            XCTAssertThrowsError(try store.save("x", for: .project(projectID), replacing: ""))
        }

        try withTempDir { root in
            let store = CustomInstructionsStore(root: root)
            let (kept, gone) = ("11111111-0000-4000-8000-000000000001", "22222222-0000-4000-8000-000000000002")
            let projects = root.appendingPathComponent("Projects", isDirectory: true)
            func makeProj(_ name: String, _ manifest: String?) throws {
                let d = projects.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                if let manifest {
                    try Data(manifest.utf8).write(to: d.appendingPathComponent("apelin-project.json"))
                }
            }
            try store.save("Kept.", for: .project(kept), replacing: "")
            try store.save("Gone.", for: .project(gone), replacing: "")
            try store.save("Everywhere.", for: .allChats, replacing: "")
            try Data("x".utf8).write(to: file(root, "Projects/\(gone).md.unreadable-1800000000"))
            XCTAssertEqual(store.removeGoneProjects(), [])
            try makeProj("Kept", #"{"projectID":"\#(kept)"}"#); try makeProj("Gone", #"{"projectID":"\#(gone)"}"#)
            try FileManager.default.createSymbolicLink(at: projects.appendingPathComponent("Linked"), withDestinationURL: root)
            try Data().write(to: projects.appendingPathComponent("notes.txt"))
            try FileManager.default.createDirectory(at: projects.appendingPathComponent(".Next.creating-1a2b"), withIntermediateDirectories: true)
            XCTAssertEqual(store.removeGoneProjects(), []); XCTAssertEqual(store.projectIDs(), [kept, gone])
            try FileManager.default.removeItem(at: projects.appendingPathComponent("Gone"))
            try makeProj("Importing", nil); XCTAssertEqual(store.removeGoneProjects(), [])
            try makeProj("Importing", "{"); XCTAssertEqual(store.removeGoneProjects(), [])
            try makeProj("Importing", #"{"projectID":"33333333-0000-4000-8000-000000000003"}"#)
            XCTAssertEqual(store.removeGoneProjects(), [gone])
            XCTAssertEqual(store.projectIDs(), [kept]); XCTAssertEqual(store.read(.allChats), .text("Everywhere."))
            try store.removeProject(kept); try store.removeProject(kept)
            XCTAssertEqual(store.read(.project(kept)), SavedInstructions.none)
        }
    }

    func testConcurrentWritersAndMemoryStore() async throws {
        try await withTempDirAsync { root in
            try CustomInstructionsStore(root: root).save("Start.", for: .project(projectID), replacing: "")
            let id = projectID
            let accepted = await withTaskGroup(of: String?.self) { group -> [String] in
                for i in 0 ..< 12 {
                    group.addTask {
                        let text = "Writer \(i): " + String(repeating: "x", count: 1500)
                        return (try? CustomInstructionsStore(root: root).save(text, for: .project(id), replacing: "Start.")) != nil ? text : nil
                    }
                }
                var out: [String] = []
                for await t in group {
                    if let t {
                        out.append(t)
                    }
                }
                return out
            }
            XCTAssertEqual(accepted.count, 1)
            XCTAssertEqual(CustomInstructionsStore(root: root).read(.project(projectID)), .text(accepted[0]))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file(root, "Projects").path), ["\(projectID).md"])
        }

        // MemoryStore CRUD, stale revisions, concurrent writers, unsafe files, and bounds
        try await withTempDirAsync { root in
            let store = MemoryStore(root: root)
            let global = MemoryRecord(title: "Language", body: "Use Chinese.")
            let project = MemoryRecord(title: "Target", body: "Support iOS 16.", projectID: "first")
            var snap = try store.save(global, revision: store.read().revision)
            snap = try store.save(project, revision: snap.revision)
            XCTAssertEqual(try MemoryStore(root: root).read(), snap)
            XCTAssertEqual(snap.forProject("first").records, [global, project])
            XCTAssertEqual(snap.forProject("other").records, [global])
            let edited = MemoryRecord(id: global.id, title: "Language", body: "Use English.")
            snap = try store.save(edited, replacing: global.id, revision: snap.revision)
            XCTAssertEqual(snap.records.first, edited)
            let beforeDel = snap
            snap = try MemoryStore(root: root).delete(id: global.id, revision: snap.revision)
            XCTAssertEqual(snap.records, [project])
            XCTAssertThrowsError(try store.save(edited, replacing: edited.id, revision: beforeDel.revision)) { XCTAssertEqual($0 as? MemoryStoreError, .changed) }
            XCTAssertThrowsError(try store.save(MemoryRecord(title: "A", body: "B"), revision: beforeDel.revision)) { XCTAssertEqual($0 as? MemoryStoreError, .changed) }
            XCTAssertThrowsError(try store.save(MemoryRecord(title: " ", body: "text"), revision: snap.revision))
            XCTAssertThrowsError(try store.save(MemoryRecord(title: "Two\nlines", body: "text"), revision: snap.revision))
            XCTAssertThrowsError(try store.save(MemoryRecord(id: project.id, title: project.title, body: project.body), replacing: project.id, revision: snap.revision))

            let longRec = MemoryRecord(title: String(repeating: "标题", count: 100), body: String(repeating: "正文", count: 1500))
            snap = try store.save(longRec, revision: snap.revision)
            XCTAssertThrowsError(try store.save(MemoryRecord(id: longRec.id, title: "Large", body: String(repeating: "x", count: MemoryStore.maximumContentBytes)), replacing: longRec.id, revision: snap.revision)) {
                XCTAssertEqual($0 as? MemoryStoreError, .full)
            }
            snap = try store.delete(id: longRec.id, revision: snap.revision)
            for i in 0 ..< 16 {
                snap = try store.save(MemoryRecord(title: "Note \(i)", body: String(repeating: "x", count: 1950)), revision: snap.revision)
            }
            XCTAssertThrowsError(try store.save(MemoryRecord(title: "Too much", body: String(repeating: "x", count: 2000)), revision: snap.revision)) { XCTAssertEqual($0 as? MemoryStoreError, .full) }
        }

        try await withTempDirAsync { root in
            let rev = try MemoryStore(root: root).read().revision
            let accepted = await withTaskGroup(of: Bool.self) { group -> Int in
                for i in 0 ..< 12 {
                    group.addTask { (try? MemoryStore(root: root).save(MemoryRecord(title: "W \(i)", body: "S"), revision: rev)) != nil }
                }
                var n = 0; for await ok in group where ok {
                    n += 1
                }; return n
            }
            XCTAssertEqual(accepted, 1)
            XCTAssertEqual(try MemoryStore(root: root).read().records.count, 1)

            let (outside, file, lock) = (root.appendingPathComponent("outside.json"), root.appendingPathComponent("memories.json"), root.appendingPathComponent("memories.lock"))
            try Data("secret".utf8).write(to: outside)
            try FileManager.default.removeItem(at: file); try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
            XCTAssertThrowsError(try MemoryStore(root: root).read()); XCTAssertEqual(try String(contentsOf: outside), "secret")
            try FileManager.default.removeItem(at: file); try FileManager.default.linkItem(at: outside, to: file)
            XCTAssertThrowsError(try MemoryStore(root: root).read())
            try FileManager.default.removeItem(at: file); try Data("broken".utf8).write(to: file)
            XCTAssertThrowsError(try MemoryStore(root: root).read())
            XCTAssertThrowsError(try MemoryStore(root: root).save(MemoryRecord(title: "New", body: "Text"), revision: "empty"))
            XCTAssertEqual(try String(contentsOf: file), "broken")
            try FileManager.default.removeItem(at: file); try FileManager.default.removeItem(at: lock)
            try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: outside)
            XCTAssertThrowsError(try MemoryStore(root: root).read())
        }
    }
}
