@testable import ApelinToolHost
import Darwin
import Foundation
import Testing

@Suite("ToolManifest")
final class ToolManifestTests {
    private let root = NSTemporaryDirectory() + "apelin-tool-manifest-\(UUID().uuidString)"
    private let id = "wiki.qaq.apelin.agent-tools.sample"
    private var policy: ToolManifestPolicy {
        ToolManifestPolicy(requiredOwner: getuid())
    }

    init() throws {
        try FileManager.default.createDirectory(atPath: root + "/usr/libexec/apelin/agent-tools", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/usr/share/apelin/agent-tools/\(id)/licenses", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: fakeToolExecutable, toPath: root + "/usr/libexec/apelin/agent-tools/sample")
        chmod(root + "/usr/libexec/apelin/agent-tools/sample", 0o755)
        FileManager.default.createFile(atPath: root + "/usr/share/apelin/agent-tools/\(id)/licenses/LICENSE", contents: Data("MIT".utf8))
        try writeManifest(manifest())
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    private func manifest(executable: String = "usr/libexec/apelin/agent-tools/sample") -> ToolManifest {
        ToolManifest(
            id: id, name: "Sample", version: "1.0.0", license: "MIT", licenseFiles: ["licenses/LICENSE"], executable: executable,
            tools: [ToolDescriptor(name: "echo", description: "Echo.", parameters: ["type": "object"], risk: .readOnly)],
        )
    }

    private func writeManifest(_ manifest: ToolManifest, id: String? = nil) throws {
        let dir = root + "/usr/share/apelin/agent-tools/\(id ?? self.id)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: URL(fileURLWithPath: dir + "/manifest.json"))
        chmod(dir + "/manifest.json", 0o644)
    }

    @Test func `validation ownership and recheck`() throws {
        let validated = try ToolManifestValidator.validate(installRoot: root, id: id, policy: policy)
        #expect(validated.manifest.tools.map(\.name) == ["echo"] && validated.licensePaths.count == 1)
        #expect(try validated.executablePath == (CanonicalPath.resolve(root + "/usr/libexec/apelin/agent-tools/sample")))
        try ToolManifestValidator.recheckExecutable(validated, policy: policy)

        #expect(#expect(throws: ToolManifestError.self) { try ToolManifestValidator.validate(installRoot: root, id: id) }?.reason.contains("owned by uid") == true)
        chmod(root + "/usr/libexec/apelin/agent-tools/sample", 0o775)
        #expect(#expect(throws: ToolManifestError.self) { try ToolManifestValidator.validate(installRoot: root, id: id, policy: policy) }?.reason.contains("writable by group or others") == true)
        chmod(root + "/usr/libexec/apelin/agent-tools/sample", 0o777)
        #expect(throws: ToolManifestError.self) { try ToolManifestValidator.recheckExecutable(validated, policy: policy) }
    }

    @Test func `escapes and invalid fields refused`() throws {
        symlink("/bin/ls", root + "/usr/libexec/apelin/agent-tools/escape")
        for (exe, expected) in [("../../bin/ls", nil), ("usr/libexec/apelin/agent-tools/escape", "resolves outside"), ("/bin/ls", nil)] {
            try writeManifest(manifest(executable: exe))
            let err = #expect(throws: ToolManifestError.self) { try ToolManifestValidator.validate(installRoot: root, id: id, policy: policy) }
            expected.map { #expect(err?.reason.contains($0) == true) }
        }
        let mutations: [(inout ToolManifest) -> Void] = [
            { $0.tools.append($0.tools[0]) }, { $0.tools[0].parameters = ["type": "string"] }, { $0.id = "wiki.qaq.other" }, { $0.protocolVersions = [42] },
        ]
        for mutate in mutations {
            var bad = manifest(); mutate(&bad); try writeManifest(bad)
            #expect(throws: ToolManifestError.self) { try ToolManifestValidator.validate(installRoot: root, id: id, policy: policy) }
        }
        ["../escape", "bad\u{0}id"].forEach { badID in #expect(throws: ToolManifestError.self) { try ToolManifestValidator.validate(installRoot: root, id: badID, policy: policy) } }
    }

    @Test func `discovery and client start from validated manifest`() async throws {
        var broken = manifest()
        broken.id = "wiki.qaq.apelin.agent-tools.broken"
        broken.executable = "usr/libexec/missing"
        try writeManifest(broken, id: broken.id)
        let found = ToolManifestValidator.discover(installRoot: root, policy: policy)
        #expect(found.count == 2 && found.compactMap { try? $0.get().manifest.id } == [id])
        #expect(found.compactMap { switch $0 { case .success: nil; case let .failure(e): e.id } } == [broken.id])

        var fake = manifest()
        fake.id = "wiki.qaq.apelin.agent-tools.fake"
        fake.licenseFiles = nil
        try writeManifest(fake, id: fake.id)
        let client = try ToolHostClient(validated: ToolManifestValidator.validate(installRoot: root, id: fake.id, policy: policy), policy: policy)
        #expect(try await client.start().peer.name == fake.id)
        #expect(await client.call(tool: "echo", arguments: ["text": "from the manifest"]).result?.text == "from the manifest")
        await client.terminate()
    }

    @Test func `canonical path helpers`() {
        #expect(CanonicalPath.isInside("/var/jb/usr/bin", root: "/var/jb") && CanonicalPath.isInside("/var/jb", root: "/var/jb"))
        #expect(!CanonicalPath.isInside("/var/jbx/usr", root: "/var/jb") && CanonicalPath.isInside("/anything", root: "/"))
        #expect(CanonicalPath.isPlainRelative("usr/libexec/tool"))
        ["usr/../tool", "/usr/tool", "usr//tool"].forEach { #expect(!CanonicalPath.isPlainRelative($0)) }
        #expect(throws: CanonicalPath.Failure.embeddedNUL) { try CanonicalPath.resolve("/tmp\u{0}/x") }
    }
}
