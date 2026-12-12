@testable import ApelinAgentWorker
import struct ApelinProtocol.AgentAttachment
import enum ApelinProtocol.AgentToolName
import struct ApelinProtocol.ArchiveExtractRequest
import struct ApelinProtocol.TaskEvent
import struct ApelinProtocol.TaskHandle
import struct ApelinProtocol.TaskID
import CoreGraphics
import Foundation
import ImageIO
import KWWKAgent
import KWWKAI
import Testing

@Suite("Project root containment")
struct PathEscapeTests {
    let home: TemporaryHome, tools: ProjectFileTools, outside: URL

    init() throws {
        home = try TemporaryHome()
        try home.write("Sources/Tweak.m", "int a = 1;\n")
        outside = home.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret\n".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        tools = try ProjectFileTools(root: ScopedRoot(home.projectURL))
    }

    private func link(_ name: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: home.projectURL.appendingPathComponent(name).path, withDestinationPath: destination)
    }

    private func refused(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch let error as PathPolicyError {
            switch error { case .outsideRoot, .symlinkRefused, .embeddedNUL: return true; default: return false }
        } catch { return false }
    }

    @Test
    func `dot-dot, absolute, home and embedded NUL paths are refused`() {
        defer { home.remove() }
        for path in ["../../../../outside/secret.txt", outside.appendingPathComponent("secret.txt").path, "~/outside/secret.txt", "Sources/Tweak.m\0../../x"] {
            #expect(refused { _ = try tools.readFile(["path": .string(path)]) }, "\(path)")
        }
        for path in ["../escape.txt", "Sources/../../escape.txt", "new/../../escape.txt", "a\0b"] {
            #expect(refused { _ = try tools.writeFile(["path": .string(path), "content": "x"]) }, "\(path)")
        }
        #expect(!FileManager.default.fileExists(atPath: home.dataRoot.projects.appendingPathComponent("escape.txt").path))
    }

    @Test
    func `links leaving the project are not followed, internal links are read-only, and root links are caught`() throws {
        defer { home.remove() }
        try link("outdir", to: outside.path)
        try link("secret-link.txt", to: outside.appendingPathComponent("secret.txt").path)
        try link("dangling.txt", to: outside.appendingPathComponent("not-yet.txt").path)
        for path in ["outdir/secret.txt", "secret-link.txt"] {
            #expect(refused { _ = try tools.readFile(["path": .string(path)]) })
        }
        for path in ["outdir/new.txt", "outdir/deep/new.txt", "secret-link.txt", "dangling.txt"] {
            #expect(refused { _ = try tools.writeFile(["path": .string(path), "content": "x"]) })
        }
        #expect(refused { _ = try tools.patchFile(["path": "secret-link.txt", "old_text": "secret", "new_text": "pwned"]) })
        #expect(refused { _ = try tools.list(["path": "outdir"]) })
        #expect(refused { _ = try tools.grep(["pattern": "secret", "path": "outdir"]) })
        #expect(try String(contentsOf: outside.appendingPathComponent("secret.txt"), encoding: .utf8) == "secret\n")
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("new.txt").path))
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("not-yet.txt").path))
        #expect(try tools.grep(["pattern": "secret"]) == "(no matches)")
        try link("alias.m", to: home.projectURL.appendingPathComponent("Sources/Tweak.m").path)
        #expect(try tools.readFile(["path": "alias.m"]).contains("int a = 1;"))
        #expect(refused { _ = try tools.writeFile(["path": "alias.m", "content": "x"]) })
        let other = home.dataRoot.projects.appendingPathComponent("Linked")
        try FileManager.default.createSymbolicLink(atPath: other.path, withDestinationPath: outside.path)
        #expect(try !ScopedRoot(home.dataRoot.projects).contains(ScopedRoot(other).path))
    }

    @Test
    func `write, create, patch, search and project name rules work inside`() throws {
        defer { home.remove() }
        _ = try tools.createFile(["path": "Sources/New/Hook.m", "content": "// new\n"])
        #expect(try home.read("Sources/New/Hook.m") == "// new\n")
        #expect(throws: PathPolicyError.self) { _ = try tools.createFile(["path": "Sources/New/Hook.m", "content": "again"]) }
        _ = try tools.writeFile(["path": "Sources/Tweak.m", "content": "int a = 2;\nint b = 3;\n"])
        let result = try tools.patchFile(["path": "Sources/Tweak.m", "old_text": "int b = 3;", "new_text": "int b = 4;"])
        #expect(result.contains("-int b = 3;") && result.contains("+int b = 4;"))
        #expect(try home.read("Sources/Tweak.m") == "int a = 2;\nint b = 4;\n")
        _ = try tools.writeFile(["path": "twice.txt", "content": "x x"])
        #expect(throws: ToolArgumentError.self) { _ = try tools.patchFile(["path": "twice.txt", "old_text": "x", "new_text": "y"]) }
        _ = try tools.patchFile(["path": "twice.txt", "old_text": "x", "new_text": "y", "replace_all": true])
        #expect(try home.read("twice.txt") == "y y")
        #expect(try tools.find(["pattern": "*.m"]).contains("Sources/New/Hook.m"))
        #expect(try tools.grep(["pattern": "int b"]).contains("Sources/Tweak.m:2:"))
        #expect(try tools.list(["depth": 2]).contains("Sources/"))
        for bad in ["", ".", "..", ".hidden", "a/b", "a\0b"] {
            #expect(throws: PathPolicyError.self) { try ProjectName(bad) }
        }
        #expect(throws: Never.self) { try ProjectName("My Tweak") }
    }
}

@Suite("Read-only roots")
struct ReadOnlyRootTests {
    static let modes: [ApprovalMode] = [.confirm, .relaxed, .full]

    struct Fixture {
        let home: TemporaryHome
        let roots: ReadOnlyRoots
        var development: String {
            home.home.appendingPathComponent("jb/usr/share/apelin/development").path
        }

        var sdks: String {
            home.dataRoot.url.appendingPathComponent("SDKs").path
        }

        var outside: URL {
            home.home.appendingPathComponent("outside/secret.txt")
        }

        var header: String {
            development + "/x/support/include/Preferences/PSListController.h"
        }

        var sdkHeader: String {
            sdks + "/iPhoneOS18.2-aaaaaaaa/usr/include/sys/param.h"
        }

        init() throws {
            home = try TemporaryHome()
            try home.write("Sources/Pane.m", "#import <Preferences/PSListController.h>\n")
            roots = ReadOnlyRoots(installRoot: home.home.appendingPathComponent("jb").path, dataRoot: home.dataRoot)
            for (path, body) in [
                (header, "@interface PSSpecifier : NSObject\n- (void)setProperty:(id)property forKey:(NSString *)key;\n@end\n"),
                (sdkHeader, "#define MAXPATHLEN 1024\n"), (outside.path, "secret\n"),
            ] {
                let url = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try body.write(to: url, atomically: true, encoding: .utf8)
            }
        }

        func run(_ tool: AgentToolName, _ args: JSONValue, mode: ApprovalMode, readOnly: ReadOnlyRoots? = nil) async throws -> (text: String, asked: Int) {
            let asked = LockedBox(0), gateRef = LockedBox<ApprovalGate?>(nil)
            let gate = ApprovalGate {
                if case let .approvalRequested(r) = $0 {
                    asked.withValue { $0 += 1 }
                    let g = gateRef.withValue { $0 }
                    Task { try? await g?.resolve(r.id, decision: .deny(reason: "test")) }
                }
            }
            gateRef.withValue { $0 = gate }
            let runner = try ToolRunner(
                sessionID: UUID().uuidString, project: home.project, root: ScopedRoot(home.projectURL),
                policy: ApprovalPolicy(mode: mode), host: home.host(), digests: MockDigestLedger(),
                gate: gate, readOnlyRoots: readOnly ?? roots,
            )
            return try await (toolText(runner.run(.local(tool), toolCallID: UUID().uuidString, arguments: args, cancellation: nil)), asked.withValue { $0 })
        }

        func refusal(_ tool: AgentToolName, _ args: JSONValue, mode: ApprovalMode) async -> String? {
            do { _ = try await run(tool, args, mode: mode); return nil } catch { return error.localizedDescription }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `read and search tools reach extension and SDK roots by absolute path without asking`() async throws {
        let f = try Fixture()
        defer { f.home.remove() }
        for mode in Self.modes {
            let header = try await f.run(.fileRead, ["path": .string(f.header)], mode: mode)
            #expect(header.text.contains("setProperty:(id)property forKey:") && header.asked == 0, "\(mode)")
            let sdk = try await f.run(.fileRead, ["path": .string(f.sdkHeader)], mode: mode)
            #expect(sdk.text.contains("MAXPATHLEN") && sdk.asked == 0, "\(mode)")
            let listed = try await f.run(.fileList, ["path": .string(f.development + "/x/support/include"), "depth": 2], mode: mode)
            #expect(listed.text == "Preferences/\n  PSListController.h" && listed.asked == 0, "\(mode)")
            let grep = try await f.run(.fileGrep, ["pattern": "setProperty", "path": .string(f.development)], mode: mode)
            #expect(grep.text == f.header + ":2: - (void)setProperty:(id)property forKey:(NSString *)key;" && grep.asked == 0, "\(mode)")
            let found = try await f.run(.fileFind, ["pattern": "*.h", "path": .string(f.sdks)], mode: mode)
            #expect(found.text == f.sdkHeader && found.asked == 0, "\(mode)")
            #expect(try await f.run(.fileRead, ["path": .string(found.text)], mode: mode).text.contains("MAXPATHLEN"))
        }
        let real = try #require(realpath(f.header, nil).map { p in defer { free(p) }; return String(cString: p) })
        #expect(try await f.run(.fileRead, ["path": .string(real)], mode: .confirm).text.contains("PSSpecifier"))
        #expect(try await f.run(.fileFind, ["pattern": "*.m"], mode: .confirm).text == "Sources/Pane.m")
    }

    @Test(.timeLimit(.minutes(1)))
    func `write tools, relative paths, symlinks, outside paths and empty roots are refused`() async throws {
        let f = try Fixture()
        defer { f.home.remove() }
        let original = try String(contentsOfFile: f.header, encoding: .utf8)
        let writes: [(AgentToolName, JSONValue)] = [
            (.fileWrite, ["path": .string(f.header), "content": "x"]),
            (.fileEdit, ["path": .string(f.header), "old_text": "PSSpecifier", "new_text": "x"]),
            (.fileCreate, ["path": .string(f.development + "/x/support/include/New.h"), "content": "x"]),
            (.fileCreate, ["path": .string(f.sdks + "/iPhoneOS18.2-aaaaaaaa/usr/include/New.h"), "content": "x"]),
        ]
        try FileManager.default.createSymbolicLink(atPath: f.home.projectURL.appendingPathComponent("development").path, withDestinationPath: f.development)
        try FileManager.default.createSymbolicLink(atPath: f.sdks + "/iPhoneOS18.2-aaaaaaaa/usr/include/escape.txt", withDestinationPath: f.outside.path)
        let badReads: [JSONValue] = [
            ["path": "../../../../jb/usr/share/apelin/development/x/support/include/Preferences/PSListController.h"],
            ["path": "development/x/support/include/Preferences/PSListController.h"],
            ["path": .string(f.sdks + "/iPhoneOS18.2-aaaaaaaa/usr/include/escape.txt")],
            ["path": .string(f.outside.path)], ["path": "/etc/hosts"], ["path": .string(f.header + "\0")],
        ]
        for mode in Self.modes {
            for (tool, args) in writes {
                #expect(await f.refusal(tool, args, mode: mode)?.contains("is outside the project") == true, "\(tool.rawValue) \(mode)")
            }
            for args in badReads {
                #expect(await f.refusal(.fileRead, args, mode: mode)?.hasPrefix("refused: ") == true, "\(mode) \(args)")
            }
            #expect(await f.refusal(.fileList, ["path": "development"], mode: mode)?.hasPrefix("refused: ") == true)
        }
        #expect(try String(contentsOfFile: f.header, encoding: .utf8) == original)
        #expect(!FileManager.default.fileExists(atPath: f.development + "/x/support/include/New.h"))
        #expect(!FileManager.default.fileExists(atPath: f.sdks + "/iPhoneOS18.2-aaaaaaaa/usr/include/New.h"))
        let readMsg = try #require(await f.refusal(.fileRead, ["path": .string(f.outside.path)], mode: .confirm))
        #expect(readMsg.contains("is outside the project; the file tools also read, never write, an absolute path inside Apelin's development extensions (\(f.development)) or the registered SDKs (\(f.sdks))"))
        let writeMsg = try #require(await f.refusal(.fileWrite, ["path": .string(f.outside.path), "content": "x"], mode: .relaxed))
        #expect(!writeMsg.contains("also read"))
        await #expect(throws: ToolDeniedError.self) { _ = try await f.run(.fileRead, ["path": .string(f.header)], mode: .relaxed, readOnly: ReadOnlyRoots.none) }
    }
}

@Suite("Showing project files to the user")
struct FileShowTests {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
    static let pdf = Data("%PDF-1.4\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n%%EOF\n".utf8)
    let home: TemporaryHome, tools: ProjectFileTools

    init() throws {
        home = try TemporaryHome()
        try home.write("Sources/Tweak.m", "// tweak\n")
        try home.write("Makefile", "all:\n\tclang Tweak.m\n")
        try FileManager.default.createDirectory(at: home.projectURL.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try Self.png.write(to: home.projectURL.appendingPathComponent("Resources/icon.png"))
        try Self.pdf.write(to: home.projectURL.appendingPathComponent("notes.pdf"))
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00]).write(to: home.projectURL.appendingPathComponent("Tweak.dylib-part"))
        tools = try ProjectFileTools(root: ScopedRoot(home.projectURL))
    }

    private func shown(_ result: AgentToolResult) -> [AgentAttachment] {
        FileShow.attachments(of: AgentToolName.fileShow.rawValue, result: result, isError: false)
    }

    private func copy(_ file: AgentAttachment) throws -> Data {
        try Data(contentsOf: home.projectURL.appendingPathComponent(file.path))
    }

    @Test
    func `copies deduplicated files with names, MIME types, immutability and tool filtering`() throws {
        defer { home.remove() }
        let result = try tools.show(["paths": ["Resources/icon.png", "notes.pdf", "Resources/icon.png"]])
        let files = shown(result)
        #expect(files.map(\.name) == ["icon.png", "notes.pdf"] && files.map(\.mimeType) == ["image/png", "application/pdf"])
        #expect(try files.allSatisfy { $0.path.hasPrefix("Attachments/") } && files.map(copy) == [Self.png, Self.pdf])
        #expect(toolText(result) == "Shown to the user in this conversation: Resources/icon.png, notes.pdf.")
        try Data("%PDF-1.7 rewritten".utf8).write(to: home.projectURL.appendingPathComponent("notes.pdf"))
        #expect(try copy(files[1]) == Self.pdf)
        #expect(try shown(tools.show(["paths": ["Makefile", "Sources/Tweak.m", "Tweak.dylib-part"]])).map(\.mimeType) == ["text/plain", "text/plain", "application/octet-stream"])
        let one = try tools.show(["paths": ["notes.pdf"]])
        #expect(shown(one).count == 1)
        #expect(FileShow.attachments(of: AgentToolName.fileShow.rawValue, result: one, isError: true).isEmpty)
        #expect(FileShow.attachments(of: AgentToolName.fileRead.rawValue, result: one, isError: false).isEmpty)
        #expect(FileShow.attachments(of: "mcp__docs__file_show", result: one, isError: false).isEmpty)
    }

    @Test
    func `refuses outside, non-file, excessive count or size without copying, and enforces policy`() throws {
        defer { home.remove() }
        let outside = home.home.appendingPathComponent("outside.png")
        try Self.png.write(to: outside)
        try FileManager.default.createSymbolicLink(at: home.projectURL.appendingPathComponent("leak.png"), withDestinationURL: outside)
        #expect(mkfifo(home.projectURL.appendingPathComponent("pipe").path, 0o644) == 0)
        let large = home.projectURL.appendingPathComponent("large.mov")
        #expect(FileManager.default.createFile(atPath: large.path, contents: nil))
        func resize(_ size: Int) throws {
            let h = try FileHandle(forWritingTo: large); try h.truncate(atOffset: UInt64(size)); try h.close()
        }
        try resize(AgentSession.maximumAttachmentBytes + 1)
        for paths in [
            ["notes.pdf", "../outside.png"], ["notes.pdf", "leak.png"], ["notes.pdf", outside.path],
            ["notes.pdf", "Resources"], ["notes.pdf", "pipe"], ["notes.pdf", "large.mov"],
            ["notes.pdf", "missing.png"], Array(repeating: "notes.pdf", count: FileShow.maximumFiles + 1), [],
        ] {
            #expect(throws: (any Error).self, "\(paths)") { _ = try tools.show(["paths": .array(paths.map { .string($0) })]) }
        }
        #expect(throws: (any Error).self) { _ = try tools.show([:]) }
        #expect(!FileManager.default.fileExists(atPath: home.projectURL.appendingPathComponent("Attachments").path))
        try resize(AgentSession.maximumAttachmentBytes)
        #expect(try shown(tools.show(["paths": ["large.mov"]])).map(\.mimeType) == ["video/quicktime"])
        let root = try ScopedRoot(home.projectURL)
        #expect(ApprovalPolicy(mode: .confirm).evaluate(InvocationFacts(tool: .local(.fileShow), pathCheck: .inside), root: root) == .allow(.preset("file_show")))
        for mode in [ApprovalMode.relaxed, .confirm, .full] {
            if case .deny = ApprovalPolicy(mode: mode).evaluate(InvocationFacts(tool: .local(.fileShow), pathCheck: .outside("../x.png")), root: root) {} else {
                Issue.record("\(mode) allowed outside file_show")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `a session hands copies to the call result without asking in Strict mode`() async throws {
        defer { home.remove() }
        try Self.png.write(to: home.home.appendingPathComponent("outside.png"))
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "file_show", arguments: ["paths": ["notes.pdf", "../outside.png"], "reason": "Show"])], stopReason: .toolUse)),
            .message(fauxAssistantMessage(blocks: [fauxToolCall(name: "file_show", arguments: ["paths": ["notes.pdf"], "reason": "Show"])], stopReason: .toolUse)),
            .message(fauxAssistantMessage("Here are the notes.")),
        ])
        let session = try await home.session(provider: .registered(faux.getModel()), mode: .confirm)
        try await session.prompt("Let me see the notes")
        await session.waitForIdle()
        let records = try await session.log.records(afterSeq: 0)
        #expect(!records.contains {
            if case .approvalRequested = $0.event {
                true
            } else {
                false
            }
        })
        let results = records.compactMap {
            if case let .toolCallFinished(r) = $0.event {
                r
            } else {
                nil
            }
        }
        #expect(results.map(\.isError) == [true, false] && results.first?.attachments?.isEmpty == true)
        let file = try #require(results.last?.attachments?.first)
        #expect(results.last?.attachments?.count == 1 && file.name == "notes.pdf" && file.mimeType == "application/pdf")
        #expect(try copy(file) == Self.pdf)
        await session.close()
    }
}

@Suite("file_extract")
struct FileExtractTests {
    @Test
    func `asks the host for a new project folder, then lists it`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        try h.home.write("Attachments/5f0c", "PK")
        h.fake.onTask(.archiveExtract, taskID: "extract", events: [("result", .object(["extracted": .number(3), "skipped": .number(2)])), stateEvent(.succeeded)])
        let home = h.home
        h.fake.on(.archiveExtract) { request in
            let destination = try request.decode(ArchiveExtractRequest.self).destination
            for index in 0 ... ProjectFileTools.maxExtractedNames {
                try home.write("\(destination)/src/\(index).c", "")
            }
            return (TaskHandle(taskID: TaskID("extract"), kind: .environment), [])
        }
        let text = try await h.text(.fileExtract, ["path": "Attachments/5f0c", "destination": "Unpacked/site"])
        #expect(text.hasPrefix("Unpacked Attachments/5f0c into Unpacked/site (3 entries). Left out 2 entries of a git directory.\nsrc/\n"))
        #expect(text.hasSuffix("… 2 more lines; list the folder with file_list"))
        let request = try #require(h.fake.requests(ArchiveExtractRequest.self).first)
        #expect(request.projectID == h.home.project.id && request.path == "Attachments/5f0c" && request.destination == "Unpacked/site")
    }

    @Test
    func `paths outside the project, existing folders and failures are told plainly`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        try h.home.write("a.zip", "PK")
        try h.home.write("src/main.c", "")
        for (path, destination) in [("a.zip", "../out"), ("a.zip", "/tmp/out"), ("/etc/hosts", "out")] {
            await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.fileExtract, ["path": .string(path), "destination": .string(destination)]) }
        }
        for destination in ["src", "a.zip"] {
            await #expect(throws: PathPolicyError.alreadyExists(destination)) { _ = try await h.run(.fileExtract, ["path": "a.zip", "destination": .string(destination)]) }
        }
        await #expect(throws: PathPolicyError.gitDirectory(".git/hooks")) { _ = try await h.run(.fileExtract, ["path": "a.zip", "destination": ".git/hooks"]) }
        #expect(h.fake.requests(ArchiveExtractRequest.self).isEmpty)
        h.fake.onTask(.archiveExtract, taskID: "extract", events: [(TaskEvent.stateKind, .object(["state": .string("failed"), "message": .string("open the archive: Unrecognized archive format")]))])
        await #expect(throws: ToolFailure.self) { _ = try await h.run(.fileExtract, ["path": "a.zip", "destination": "out"]) }
    }
}

@Suite("file_read shows images")
struct FileReadImageTests {
    static let canEncodeHEIC = encoded([picture(width: 8, height: 8)], as: "public.heic") != nil
    let harness: ToolHarness

    init() throws {
        harness = try ToolHarness(mode: .confirm)
    }

    @Test
    func `reads PNG, opaque-to-JPEG, EXIF upright, nameless attachments, scaling and animated GIF frames`() async throws {
        defer { harness.remove() }
        try save("Assets/icon.png", Self.encoded([Self.picture(width: 100, height: 50, alpha: true)], as: "public.png"))
        let png = try await harness.run(.fileRead, ["path": "Assets/icon.png"])
        let pngImg = try #require(picture(png))
        #expect(png.content.count == 2 && toolText(png).hasPrefix("Read image Assets/icon.png: PNG, 100×50; shown as a 100×50 PNG."))
        #expect(pngImg.mimeType == "image/png" && pngImg.width == 100 && pngImg.height == 50)
        try save("shot.png", Self.encoded([Self.picture(width: 60, height: 40)], as: "public.png"))
        try harness.home.write("Sources/Tweak.m", "int a = 1;\n")
        let shot = try #require(try await picture(harness.run(.fileRead, ["path": "shot.png"])))
        #expect(shot.mimeType == "image/jpeg")
        let source = try await harness.run(.fileRead, ["path": "Sources/Tweak.m", "frame": 2])
        #expect(source.content.count == 1 && toolText(source) == "1\tint a = 1;\n2\t\n")
        let photo = try #require(Self.encoded([Self.picture(width: 4000, height: 3000, noise: true)], as: "public.jpeg", quality: 0.9))
        #expect(photo.count > ProjectFileTools.maxReadBytes)
        try save("photo.jpg", photo)
        let scaled = try await harness.run(.fileRead, ["path": "photo.jpg"])
        let scaledImg = try #require(picture(scaled))
        #expect(toolText(scaled).hasPrefix("Read image photo.jpg: JPEG, 4000×3000; shown as a "))
        #expect(scaledImg.mimeType == "image/jpeg" && max(scaledImg.width, scaledImg.height) <= FileImage.maxPixelSize)
        #expect(abs(Double(scaledImg.width) / Double(scaledImg.height) - 4.0 / 3.0) < 0.01)
        #expect(scaledImg.byteCount <= FileImage.maxBytes && scaledImg.byteCount <= ToolRunner.maxImageBytes)
        try save("noise.png", Self.encoded([Self.picture(width: 2000, height: 2000, alpha: true, noise: true)], as: "public.png"))
        let noiseImg = try #require(try await picture(harness.run(.fileRead, ["path": "noise.png"])))
        #expect(noiseImg.mimeType == "image/png" && noiseImg.width < FileImage.maxPixelSize && noiseImg.byteCount <= FileImage.maxBytes)
        let frames = [(1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)].map { Self.picture(width: 16, height: 16, color: $0) }
        try save("Downloads/dragon.gif", Self.encoded(frames, as: "com.compuserve.gif"))
        let first = try await harness.run(.fileRead, ["path": "Downloads/dragon.gif"])
        #expect(toolText(first).contains("GIF, 16×16, frame 0 of 3 (frame 0 to 2 picks another)") && picture(first)?.color == .red)
        let third = try await harness.run(.fileRead, ["path": "Downloads/dragon.gif", "frame": 2])
        #expect(toolText(third).contains("frame 2 of 3") && picture(third)?.color == .blue)
        await #expect(throws: ToolArgumentError.self) { _ = try await harness.run(.fileRead, ["path": "Downloads/dragon.gif", "frame": 3]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await harness.run(.fileRead, ["path": "Downloads/dragon.gif", "frame": -1]) }
        try save("sideways.jpg", Self.encoded([Self.picture(width: 80, height: 40)], as: "public.jpeg", orientation: 6))
        let upright = try await harness.run(.fileRead, ["path": "sideways.jpg"])
        let uprightImg = try #require(picture(upright))
        #expect(toolText(upright).hasPrefix("Read image sideways.jpg: JPEG, 40×80; shown as a 40×80 JPEG.") && uprightImg.width == 40 && uprightImg.height == 80)
        let path = "Attachments/" + UUID().uuidString.lowercased()
        try save(path, Self.encoded([Self.picture(width: 30, height: 20)], as: "public.png"))
        let nameless = try await harness.run(.fileRead, ["path": .string(path)])
        #expect(toolText(nameless).hasPrefix("Read image \(path): PNG, 30×20") && picture(nameless) != nil)
    }

    @Test(.enabled(if: canEncodeHEIC))
    func `a HEIC photo is sent as JPEG`() async throws {
        defer { harness.remove() }
        try save("IMG_0001.HEIC", Self.encoded([Self.picture(width: 64, height: 48, color: (0, 1, 0))], as: "public.heic"))
        let result = try await harness.run(.fileRead, ["path": "IMG_0001.HEIC"])
        let image = try #require(picture(result))
        #expect(toolText(result).hasPrefix("Read image IMG_0001.HEIC: HEIC, 64×48") && image.mimeType == "image/jpeg" && image.color == .green)
    }

    @Test
    func `binary, oversized, broken, pixel-bomb and outside images are refused while GIF-prefixed text reads`() async throws {
        defer { harness.remove() }
        try save("tool", Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01] + [UInt8](repeating: 0, count: 64)))
        try harness.home.write("big.log", String(repeating: "a", count: ProjectFileTools.maxReadBytes + 1))
        let binary = await refusal("tool")
        #expect(binary.hasPrefix("tool is a binary file; file_read shows a PNG, JPEG, GIF") && binary.contains("for a video, extract frames as image files") && binary.hasSuffix("for an archive, unpack it with file_extract"))
        #expect(await refusal("big.log").hasPrefix("big.log is \(ProjectFileTools.maxReadBytes + 1) bytes, over the \(ProjectFileTools.maxReadBytes)-byte limit; file_read shows"))
        try harness.home.write("notes.txt", "GIF89a is the format of the banner\n")
        let txt = try await harness.run(.fileRead, ["path": "notes.txt"])
        #expect(txt.content.count == 1 && toolText(txt) == "1\tGIF89a is the format of the banner\n2\t\n")
        try save("broken.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 64)))
        #expect(await refusal("broken.png") == "broken.png begins as a PNG image does, but it could not be decoded")
        try save("bomb.png", Self.blankPNG(width: 9000, height: 8000))
        let huge = try #require(Self.encoded([Self.picture(width: 10, height: 10)], as: "public.png"))
        try save("huge.png", huge + Data(count: ProjectFileTools.maxImageFileBytes))
        #expect(await refusal("bomb.png") == "bomb.png is a 9000×8000 PNG image, over the 64-megapixel limit")
        #expect(await refusal("huge.png") == "huge.png is a PNG image of \(huge.count + ProjectFileTools.maxImageFileBytes) bytes, over the \(ProjectFileTools.maxImageFileBytes)-byte limit")
        let outside = harness.home.home.appendingPathComponent("outside.png")
        try huge.write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: harness.home.projectURL.appendingPathComponent("linked.png").path, withDestinationPath: outside.path)
        let tools = try ProjectFileTools(root: ScopedRoot(harness.home.projectURL))
        for path in ["linked.png", outside.path, "../../../../outside.png"] {
            #expect(throws: PathPolicyError.outsideRoot(path)) { try tools.readImage(["path": .string(path)]) }
        }
    }

    private func refusal(_ path: String) async -> String {
        do { _ = try await harness.run(.fileRead, ["path": .string(path)]); return "(read)" } catch { return error.localizedDescription }
    }

    private func save(_ relative: String, _ data: Data?) throws {
        let url = harness.home.projectURL.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #require(data).write(to: url)
    }

    private func picture(_ result: AgentToolResult) -> Shown? {
        for case let .image(image) in result.content {
            guard let data = Data(base64Encoded: image.data), let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            return Shown(mimeType: image.mimeType, byteCount: data.count, image: decoded)
        }
        return nil
    }

    struct Shown {
        let mimeType: String, byteCount: Int, image: CGImage
        var width: Int {
            image.width
        }

        var height: Int {
            image.height
        }

        enum Color { case red, green, blue, other }
        var color: Color {
            var px = [UInt8](repeating: 0, count: 4)
            let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            switch (px[0] > 200, px[1] > 200, px[2] > 200) {
            case (true, false, false) where px[1] < 60 && px[2] < 60: return .red
            case (false, true, false) where px[0] < 60 && px[2] < 60: return .green
            case (false, false, true) where px[0] < 60 && px[1] < 60: return .blue
            default: return .other
            }
        }
    }

    static func picture(width: Int, height: Int, alpha: Bool = false, color: (Double, Double, Double) = (1, 0, 0), noise: Bool = false) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        if noise {
            var s: UInt64 = 0x9E37_79B9_7F4A_7C15
            let words = ctx.data!.bindMemory(to: UInt64.self, capacity: width * height / 2)
            for i in 0 ..< width * height / 2 {
                s ^= s << 13; s ^= s >> 7; s ^= s << 17; words[i] = s
            }
        } else {
            ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: alpha ? 0.5 : 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return ctx.makeImage()!
    }

    static func encoded(_ images: [CGImage], as type: String, quality: Double? = nil, orientation: Int? = nil) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type as CFString, images.count, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let quality {
            props[kCGImageDestinationLossyCompressionQuality] = quality
        }
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        for image in images {
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
        }
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func blankPNG(width: Int, height: Int) throws -> Data {
        func be(_ v: UInt32) -> [UInt8] {
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }
        }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            var crc: UInt32 = 0xFFFF_FFFF
            for b in typed {
                crc ^= UInt32(b); for _ in 0 ..< 8 {
                    crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
                }
            }
            return be(UInt32(body.count)) + typed + be(~crc)
        }
        let rows = Data(count: (1 + (width + 7) / 8) * height)
        let deflated = try (rows as NSData).compressed(using: .zlib) as Data
        let adler = UInt32(rows.count % 65521) << 16 | 1
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            + chunk("IHDR", be(UInt32(width)) + be(UInt32(height)) + [1, 0, 0, 0, 0])
            + chunk("IDAT", [0x78, 0x9C] + [UInt8](deflated) + be(adler)) + chunk("IEND", []))
    }
}
