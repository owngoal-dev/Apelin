import ApelinCore
@testable import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class ProjectManifestFormatTests: XCTestCase {
    func testFormatVectorsTextPreservationAndDigests() throws {
        let vectors = try XCTUnwrap(StrictJSON.parse(contentsOf: Repository.fixtures.appendingPathComponent("manifest-format.json")).arrayValue)
        XCTAssertFalse(vectors.isEmpty)
        for v in vectors {
            let name = v["name"]?.stringValue ?? "?"
            let text = try Data(XCTUnwrap(v["text"]?.stringValue).utf8)
            let actual = ProjectManifestFormat.formatted(text)
            XCTAssertEqual(actual.map { String(decoding: $0, as: UTF8.self) }, v["formatted"]?.stringValue, name)
            guard let actual else { continue }
            XCTAssertEqual(ProjectManifestFormat.formatted(actual), actual, name)
            XCTAssertEqual(try StrictJSON.parse(actual).description, try StrictJSON.parse(text).description, name)
        }

        let formatted = try XCTUnwrap(ProjectManifestFormat.formatted(Data(#"{"z":{"b":[3,1,2],"a":"é \/ \u0007"},"a":[{}],"m":-0}"#.utf8)))
        XCTAssertEqual(String(decoding: formatted, as: UTF8.self), "{\n  \"z\": {\n    \"b\": [\n      3,\n      1,\n      2\n    ],\n    \"a\": \"é / \\u0007\"\n  },\n  \"a\": [\n    {}\n  ],\n  \"m\": 0\n}\n")
        XCTAssertEqual(try StrictJSON.parse(formatted).objectValue?.keys, ["z", "a", "m"])
        for invalid in [#"{"version": 1.0}"#, #"{"a":"\u+041"}"#, #"{"a":"\u-000"}"#] {
            XCTAssertNil(ProjectManifestFormat.formatted(Data(invalid.utf8)), invalid)
        }
        XCTAssertNotNil(ProjectManifestFormat.formatted(Data(#"{"a":"A"}"#.utf8)))

        try withScratch { scratch in
            let root = scratch.appendingPathComponent("project")
            try FileManager.default.copyItem(at: Repository.fixtures.appendingPathComponent("digest/cli-with-script/project"), to: root)
            let manifest = root.appendingPathComponent(ProjectStore.projectFileName)
            let oneLine = try Data((StrictJSON.parse(contentsOf: manifest).description + "\n").utf8)
            try FileManager.default.removeItem(at: manifest); try oneLine.write(to: manifest)
            let before = try ApprovalDigests.compute(projectAt: root)
            XCTAssertTrue(try ProjectManifestFormat.formatFile(in: root))
            XCTAssertNotEqual(try Data(contentsOf: manifest), oneLine)
            XCTAssertEqual(try ApprovalDigests.compute(projectAt: root), before)
        }
    }

    func testFormatFileSafetyAndAllWriters() throws {
        try withScratch { scratch in
            let manifest = scratch.appendingPathComponent(ProjectStore.projectFileName)
            let oneLine = Data(#"{"schemaVersion":1,"projectID":"p","kind":"workspace","buildSystem":"external"}"#.utf8)
            try oneLine.write(to: manifest); XCTAssertEqual(chmod(manifest.path, 0o640), 0)
            XCTAssertTrue(try ProjectManifestFormat.formatFile(in: scratch))
            let formatted = try Data(contentsOf: manifest)
            XCTAssertEqual(formatted, ProjectManifestFormat.formatted(oneLine))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest.path)[.posixPermissions] as? Int, 0o640)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [ProjectStore.projectFileName])
            let inode = try FileManager.default.attributesOfItem(atPath: manifest.path)[.systemFileNumber] as? Int
            XCTAssertFalse(try ProjectManifestFormat.formatFile(in: scratch))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest.path)[.systemFileNumber] as? Int, inode)

            try Data(#"{"schemaVersion": 1.0}"#.utf8).write(to: manifest)
            XCTAssertFalse(try ProjectManifestFormat.formatFile(in: scratch))

            let outside = scratch.appendingPathComponent("outside.json")
            try oneLine.write(to: outside); try FileManager.default.removeItem(at: manifest)
            try FileManager.default.createSymbolicLink(atPath: manifest.path, withDestinationPath: outside.path)
            XCTAssertThrowsError(try ProjectManifestFormat.formatFile(in: scratch))
            XCTAssertEqual(try Data(contentsOf: outside), oneLine)

            // Linked project folder, oversized manifest, and FIFO refusal
            let (projects, elsewhere) = (scratch.appendingPathComponent("Projects"), scratch.appendingPathComponent("elsewhere"))
            try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            try oneLine.write(to: elsewhere.appendingPathComponent(ProjectStore.projectFileName))
            let linked = projects.appendingPathComponent("Linked")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: elsewhere)
            XCTAssertThrowsError(try ProjectManifestFormat.formatFile(in: linked))
            XCTAssertEqual(try Data(contentsOf: elsewhere.appendingPathComponent(ProjectStore.projectFileName)), oneLine)

            let large = projects.appendingPathComponent("Large")
            try FileManager.default.createDirectory(at: large, withIntermediateDirectories: true)
            let big = Data(#"{"schemaVersion":1,"note":"\#(String(repeating: "x", count: ProjectManifestFormat.maximumBytes))"}"#.utf8)
            try big.write(to: large.appendingPathComponent(ProjectStore.projectFileName))
            XCTAssertFalse(try ProjectManifestFormat.formatFile(in: large))

            let piped = projects.appendingPathComponent("Piped")
            try FileManager.default.createDirectory(at: piped, withIntermediateDirectories: true)
            XCTAssertEqual(mkfifo(piped.appendingPathComponent(ProjectStore.projectFileName).path, 0o644), 0)
            XCTAssertThrowsError(try ProjectManifestFormat.formatFile(in: piped))
        }

        try withStore { _, folder, store in
            let catalog = ExtensionCatalog(directory: Repository.extensions)
            for item in catalog.usable {
                let ext = try XCTUnwrap(item.manifest)
                for tpl in ext.templates {
                    for auto in [false, true] {
                        let c = try store.create(templateID: "\(ext.id)/\(tpl.id)", name: "\(tpl.id) \(auto)", values: [:], catalog: catalog, registry: sampleRegistry(), automaticallyName: auto)
                        let data = try Data(contentsOf: c.root.appendingPathComponent(ProjectStore.projectFileName))
                        XCTAssertEqual(ProjectManifestFormat.formatted(data), data)
                        XCTAssertEqual(try StrictJSON.parse(data)["autoName"]?.boolValue, auto ? true : nil)
                    }
                }
            }
            let ws = try store.createEmpty(name: "Apple", automaticallyName: true)
            let file = URL(fileURLWithPath: ws.path).appendingPathComponent(ProjectStore.projectFileName)
            let initial = try Data(contentsOf: file)
            XCTAssertEqual(ProjectManifestFormat.formatted(initial), initial)
            XCTAssertEqual(try StrictJSON.parse(initial).objectValue?.keys, ["schemaVersion", "projectID", "kind", "buildSystem", "displayName", "autoName"])
            try Data(StrictJSON.parse(initial).description.utf8).write(to: file)
            _ = try ProjectMetadata.rename(.init(projectID: ws.projectID, displayName: "Weather Widget"), in: folder)
            let renamed = try Data(contentsOf: file)
            XCTAssertEqual(ProjectManifestFormat.formatted(renamed), renamed)
            XCTAssertEqual(try StrictJSON.parse(renamed)["displayName"]?.stringValue, "Weather Widget")
        }
    }

    func testMetadataRenameRulesAndDisplayNameCandidates() throws {
        let original = Data("{\n  \"projectID\": \"stable\",\n  \"section\": \"Tweaks\"\n}\n".utf8)
        XCTAssertEqual(try ProjectMetadata.initial(original, name: "Manual", automaticallyName: false), original)
        XCTAssertEqual(try ProjectMetadata.initial(Data(#"{"projectID": "stable", "section": "Tweaks"}"#.utf8), name: "Manual", automaticallyName: false), original)
        let auto = try ProjectMetadata.initial(original, name: "Apple", automaticallyName: true)
        XCTAssertEqual(String(decoding: auto, as: UTF8.self), "{\n  \"displayName\": \"Apple\",\n  \"autoName\": true,\n  \"projectID\": \"stable\",\n  \"section\": \"Tweaks\"\n}\n")
        XCTAssertEqual(try StrictJSON.parse(ProjectMetadata.initial(auto, name: "Orange", automaticallyName: true))["displayName"]?.stringValue, "Orange")

        XCTAssertEqual(ProjectDisplayName.candidate("  Weather\n Widget  "), "Weather Widget")
        XCTAssertNil(ProjectDisplayName.candidate(" \n ")); XCTAssertNil(ProjectDisplayName.candidate("Bad\0Name"))
        XCTAssertEqual(ProjectDisplayName.candidate("one two three four five six seven eight nine"), "one two three four five six seven eight")

        try withStore { home, folder, store in
            let created = try store.createEmpty(name: "Apple", automaticallyName: true)
            let first = try ProjectMetadata.rename(.init(projectID: created.projectID, displayName: "Weather Widget", onlyIfAutomatic: true), in: folder)
            XCTAssertTrue(first.changed); XCTAssertEqual(try store.root(of: created.projectID).root.path, created.path)
            let second = try ProjectMetadata.rename(.init(projectID: created.projectID, displayName: "Wrong", onlyIfAutomatic: true), in: folder)
            XCTAssertFalse(second.changed); XCTAssertEqual(second.displayName, "Weather Widget")
            _ = try ProjectMetadata.rename(.init(projectID: "Apple", displayName: "My Own Name"), in: folder)
            let final = try StrictJSON.parse(contentsOf: URL(fileURLWithPath: created.path).appendingPathComponent("apelin-project.json"))
            XCTAssertEqual(final["displayName"]?.stringValue, "My Own Name"); XCTAssertEqual(final["autoName"]?.boolValue, false)

            let manual = try store.createEmpty(name: "Manual")
            XCTAssertFalse(try ProjectMetadata.rename(.init(projectID: manual.projectID, displayName: "Candidate", onlyIfAutomatic: true), in: folder).changed)
            let manifest = URL(fileURLWithPath: manual.path).appendingPathComponent("apelin-project.json")
            let outside = home.appendingPathComponent("outside.json"); let origData = try Data(contentsOf: manifest)
            try origData.write(to: outside); try FileManager.default.removeItem(at: manifest)
            try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: outside)
            for req in [ProjectRenameRequest(projectID: "Manual", displayName: "Escape"), ProjectRenameRequest(projectID: "../outside", displayName: "Escape"), ProjectRenameRequest(projectID: "Manual", displayName: "Two\nLines")] {
                XCTAssertThrowsError(try ProjectMetadata.rename(req, in: folder))
            }
            XCTAssertEqual(try Data(contentsOf: outside), origData)

            // Externally edited displayName beats automatic candidate
            let orange = try store.createEmpty(name: "Orange", automaticallyName: true)
            let oFile = URL(fileURLWithPath: orange.path).appendingPathComponent("apelin-project.json")
            var doc = try XCTUnwrap(StrictJSON.parse(contentsOf: oFile).objectValue)
            doc["displayName"] = .string("Chosen Outside the App")
            try Data(JSONDocument.object(doc).description.utf8).write(to: oFile, options: .atomic)
            let extEdit = try ProjectMetadata.rename(.init(projectID: orange.projectID, displayName: "Candidate", onlyIfAutomatic: true), in: folder)
            XCTAssertFalse(extEdit.changed); XCTAssertEqual(extEdit.displayName, "Chosen Outside the App")
        }
    }

    func testProjectDeletionRemovesFolderInstructionsAndRefusesUnsafeTargets() throws {
        try withStore { home, folder, store in
            let doomed = try store.createEmpty(name: "Weather")
            let kept = try store.createEmpty(name: "Clock")
            let outside = home.appendingPathComponent("outside.txt")
            try Data("keep".utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(at: URL(fileURLWithPath: doomed.path).appendingPathComponent("link"), withDestinationURL: outside)
            let instructions = CustomInstructionsStore(root: folder.root)
            try instructions.save("A.", for: .project(doomed.projectID), replacing: "")
            try instructions.save("B.", for: .project(kept.projectID), replacing: "")

            let deleted = try ProjectDeletion.delete(ProjectDeleteRequest(projectID: doomed.projectID, projectName: "Weather"), in: folder)
            XCTAssertEqual(deleted, ProjectDeleteResponse(projectID: doomed.projectID, projectName: "Weather"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.path))
            XCTAssertEqual(try Data(contentsOf: outside), Data("keep".utf8))
            XCTAssertEqual(instructions.read(.project(doomed.projectID)), SavedInstructions.none)
            XCTAssertEqual(instructions.read(.project(kept.projectID)), .text("B."))

            // Unsafe deletion refusals
            let weather2 = try store.createEmpty(name: "Weather")
            let elsewhere = home.appendingPathComponent("Elsewhere", isDirectory: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: kept.path), to: elsewhere)
            try FileManager.default.createSymbolicLink(at: folder.projects.appendingPathComponent("Linked"), withDestinationURL: elsewhere)
            try FileManager.default.createDirectory(at: folder.projects.appendingPathComponent("Bare"), withIntermediateDirectories: true)
            let refusals: [(ProjectDeleteRequest, ApelinError.Code)] = [
                (.init(projectID: kept.projectID, projectName: "Weather"), .conflict),
                (.init(projectID: kept.projectID, projectName: "Linked"), .badRequest),
                (.init(projectID: kept.projectID, projectName: "Bare"), .badRequest),
                (.init(projectID: kept.projectID, projectName: "Gone"), .notFound),
                (.init(projectID: kept.projectID, projectName: "../Elsewhere"), .badRequest),
                (.init(projectID: "no-such-project"), .notFound),
            ]
            for (req, expectedCode) in refusals {
                XCTAssertThrowsError(try ProjectDeletion.delete(req, in: folder)) { XCTAssertEqual(($0 as? ApelinError)?.code, expectedCode) }
            }
            for path in [weather2.path, kept.path, elsewhere.path, folder.projects.appendingPathComponent("Bare").path] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
            }
            _ = try ProjectDeletion.delete(ProjectDeleteRequest(projectID: kept.projectID), in: folder)
            XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
        }
    }
}
