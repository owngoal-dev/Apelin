@testable import ApelinToolchain
import Foundation
import Testing

struct ToolchainTransferTests {
    private static func installedTree(at root: URL, scheme: Int = ToolchainSetup.schemeVersion) throws -> ToolchainManifest {
        let release = try #require(CommandLineToolsSupport.releases.first { !$0.sources.isEmpty })
        let (productID, digest) = try #require(release.sources.sorted { $0.key < $1.key }.first)
        let id = String(sha256(Data("\(digest):\(scheme):16.0:base".utf8)).prefix(24))
        let tool = Data("#!/bin/sh\necho ok\n".utf8), toolURL = root.appendingPathComponent("usr/bin/tool")
        try directory(root.appendingPathComponent("usr/bin")); try directory(root.appendingPathComponent("usr/lib/swift/iphoneos"))
        try tool.write(to: toolURL); try setMode(0o755, at: toolURL)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("usr/bin/alias").path, withDestinationPath: "tool")
        let manifest = ToolchainManifest(
            id: id, sourceSHA256: digest, minimumOS: "16.0",
            source: ToolchainSource(productID: productID, version: release.version, url: URL(string: "https://example.invalid/clt.pkg")!, size: 1),
            retargetSchemeVersion: scheme, components: [.base],
            files: ["usr/bin/tool": sha256(tool)], links: ["usr/bin/alias": "tool"], stage: .packaging, selfTests: [],
        )
        try writeJSON(manifest, to: root.appendingPathComponent("manifest.json"))
        return manifest
    }

    @Test func `export import tampering unreadable folders and forged ids`() throws {
        try withTempDir { root in
            let installed = root.appendingPathComponent("installed"), copy = root.appendingPathComponent("copy")
            let manifest = try Self.installedTree(at: installed)
            #expect(try ToolchainTransfer.exportCopy(installed: installed, to: copy).id == manifest.id)
            #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("usr/lib/swift/iphoneos").path))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("usr/bin/alias").path) == "tool")
            #expect(try FileManager.default.attributesOfItem(atPath: copy.appendingPathComponent("usr/bin/tool").path)[.posixPermissions] as? Int == 0o755)
            #expect(try ToolchainTransfer.verifyImported(copy).id == manifest.id)

            try Data("extra".utf8).write(to: copy.appendingPathComponent("usr/bin/extra"))
            #expect(throws: (any Error).self) { try ToolchainTransfer.verifyImported(copy) }
            try FileManager.default.removeItem(at: copy.appendingPathComponent("usr/bin/extra"))
            try Data("#!/bin/sh\nrm -rf /\n".utf8).write(to: copy.appendingPathComponent("usr/bin/tool"))
            #expect(throws: (any Error).self) { try ToolchainTransfer.verifyImported(copy) }
            try Data("changed".utf8).write(to: installed.appendingPathComponent("usr/bin/tool"))
            #expect(throws: (any Error).self) { try ToolchainTransfer.exportCopy(installed: installed, to: root.appendingPathComponent("copy2")) }

            let tree = root.appendingPathComponent("tree"); _ = try Self.installedTree(at: tree)
            let hidden = tree.appendingPathComponent("usr/hidden")
            try directory(hidden); try Data("extra".utf8).write(to: hidden.appendingPathComponent("extra"))
            try setMode(0, at: hidden); defer { try? setMode(0o700, at: hidden) }
            #expect(throws: (any Error).self) { try ToolchainTransfer.verifyImported(tree) }

            let forgedTree = root.appendingPathComponent("forged"); _ = try Self.installedTree(at: forgedTree)
            let forged = ToolchainManifest(
                id: String(repeating: "0", count: 24), sourceSHA256: manifest.sourceSHA256, minimumOS: manifest.minimumOS,
                source: manifest.source, retargetSchemeVersion: manifest.retargetSchemeVersion,
                components: manifest.components, files: manifest.files, links: manifest.links, stage: .packaging, selfTests: [],
            )
            try writeJSON(forged, to: forgedTree.appendingPathComponent("manifest.json"))
            #expect(throws: (any Error).self) { try ToolchainTransfer.verifyImported(forgedTree) }
        }
    }

    @Test func `scheme 2 travels under its own id and invalid metadata is refused`() throws {
        try withTempDir { root in
            let installed = root.appendingPathComponent("installed"), copy = root.appendingPathComponent("copy")
            let manifest = try Self.installedTree(at: installed, scheme: 2)
            #expect(manifest.id != ToolchainSetup.identity(sourceSHA256: manifest.sourceSHA256, minimumOS: "16.0", components: [.base]))
            try ToolchainSetup.verify(manifest, at: installed)
            #expect(try ToolchainTransfer.exportCopy(installed: installed, to: copy).id == manifest.id)
            #expect(try ToolchainTransfer.verifyImported(copy).retargetSchemeVersion == 2)
        }
        let release = try #require(CommandLineToolsSupport.releases.first { !$0.sources.isEmpty })
        let (productID, digest) = try #require(release.sources.first)
        for (version, sha, scheme, ok) in [
            (release.version, digest, ToolchainSetup.schemeVersion, true), (release.version, digest, 2, true),
            (release.version, digest, 1, false), (release.version, digest, ToolchainSetup.schemeVersion + 1, false),
            (release.version, String(repeating: "0", count: 64), 2, false), ("1.0", digest, 2, false),
        ] {
            #expect((ToolchainTransfer.refusal(version: version, productID: productID, sourceSHA256: sha, scheme: scheme, swift: false) == nil) == ok)
        }
    }
}
