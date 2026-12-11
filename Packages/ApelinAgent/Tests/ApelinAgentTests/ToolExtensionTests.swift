@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import struct ApelinToolCore.ToolManifestPolicy
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import KWWKAgent
import KWWKAI
import Testing

struct InstalledToolExtensions {
    static let policy = ToolManifestPolicy(requiredOwner: getuid())
    let root: URL
    var path: String {
        root.path
    }

    private var folder: URL {
        root.appendingPathComponent("usr/share/apelin/agent-tools", isDirectory: true)
    }

    init(in home: TemporaryHome) throws {
        root = home.home.appendingPathComponent("install-root", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    static func shipped(_ tool: String) throws -> Data {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: repo.appendingPathComponent("Extensions/AgentTools/Disassembler/Packaging/\(tool)/manifest.json"))
    }

    static func manifest(_ id: String, name: String, tools: [(name: String, parameters: [String: Any])]) throws -> Data {
        let declared: [[String: Any]] = tools.map {
            let params: [String: Any] = $0.parameters.isEmpty ? ["type": "object"] : $0.parameters
            return ["name": $0.name, "description": "Does \($0.name).", "parameters": params, "risk": "readOnly", "timeoutSeconds": 30]
        }
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "id": id, "name": name, "version": "1.0.0", "license": "MIT",
            "executable": "usr/libexec/apelin/agent-tools/\(id)", "protocolVersions": [1], "tools": declared,
        ])
    }

    func install(_ id: String, manifest: Data) throws {
        let dir = folder.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try manifest.write(to: dir.appendingPathComponent("manifest.json"))
        let fields = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any]
        for license in fields?["licenseFiles"] as? [String] ?? [] {
            let file = dir.appendingPathComponent(license)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("License text.\n".utf8).write(to: file)
        }
        guard let executable = fields?["executable"] as? String else { return }
        let file = root.appendingPathComponent(executable)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    func installShipped() throws {
        try install("wiki.qaq.apelin.agent-tools.disassembler", manifest: Self.shipped("disassembler"))
        try install("wiki.qaq.apelin.agent-tools.assembler", manifest: Self.shipped("assembler"))
    }

    func offer() -> ToolExtensionOffer {
        ToolExtensionOffer.read(installRoot: path, policy: Self.policy)
    }
}

@Suite("Agent tool extensions")
struct ToolExtensionTests {
    private static let disassembler = "wiki.qaq.apelin.agent-tools.disassembler"

    private static func wireToolHost(_ fake: FakeHost, ended: @escaping @Sendable (String) -> Bool = { _ in false }) {
        let next = LockedBox(0)
        fake.on(.toolHostOpen) { _ in (ToolHostOpenResponse(sessionID: "tool-session-\(next.withValue { $0 += 1; return $0 })"), []) }
        fake.on(.toolHostCall) { req in
            let r = try req.decode(ToolHostCallRequest.self)
            if ended(r.sessionID) {
                throw ApelinError(.notFound, "ended")
            }
            return (ToolHostCallResponse(text: "\(r.tool) ran"), [])
        }
        fake.on(.toolHostClose, reply: Acknowledged())
    }

    private static func shippedHarness(mode: ApprovalMode = .relaxed, fake: FakeHost = .standard()) throws -> (ToolHarness, InstalledToolExtensions, ToolExtensionOffer) {
        let h = try ToolHarness(mode: mode, fake: fake)
        let installed = try InstalledToolExtensions(in: h.home)
        try installed.installShipped()
        return (h, installed, installed.offer())
    }

    private static func tool(_ name: String, of runner: ToolRunner, offer: ToolExtensionOffer) throws -> AgentTool {
        try #require(runner.agentTools(extensions: offer.extensions).first { $0.name == name })
    }

    @Test
    func `shipped extensions are offered under their own names, by id and then manifest`() throws {
        let (h, _, offer) = try Self.shippedHarness()
        defer { h.remove() }
        #expect(offer.leftOut.isEmpty, "\(offer.leftOut)")
        #expect(offer.extensions.map(\.id) == ["wiki.qaq.apelin.agent-tools.assembler", Self.disassembler])
        #expect(offer.tools.map(\.name) == ["assemble", "disassemble", "symbols"])
        #expect(offer.tools.map(\.timeoutSeconds) == [30, 30, 30] && offer.tools[1].required == ["binary", "address"])
        let tools = h.runner.agentTools(extensions: offer.extensions)
        #expect(tools.map(\.name) == h.runner.agentTools().map(\.name) + ["assemble", "disassemble", "symbols"])
        let symbols = try #require(tools.last)
        #expect(symbols.description.hasPrefix("List the symbol table (LC_SYMTAB)"))
        #expect(symbols.description.hasSuffix("From Disassembler 1.1.0, an agent tool extension: it runs in its own process as mobile, outside the project, so give it absolute paths."))
        #expect(symbols.parameters["properties"]?["reason"] != nil && symbols.parameters["required"] == ["binary", "reason"])
        #expect(symbols.parameters["properties"]?["limit"]?["maximum"] == .int(5000) && symbols.omitsBlankOptionalArguments)
    }

    @Test
    func `reserved, invalid, reason-taking, duplicate, broken, misnamed and non-root manifests are left out`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let installed = try InstalledToolExtensions(in: home)
        let reason: [String: Any] = ["type": "object", "properties": ["reason": ["type": "string"]]]
        try installed.install("example.first", manifest: InstalledToolExtensions.manifest("example.first", name: "First", tools: [
            ("shell_run", [:]), ("build", [:]), ("Upper", [:]), ("two__parts", [:]), ("trailing_", [:]), ("with-dash", [:]), ("kept", [:]), ("shared", [:]),
        ]))
        try installed.install("example.second", manifest: InstalledToolExtensions.manifest("example.second", name: "Second", tools: [("shared", [:]), ("explains", reason)]))
        let offer = installed.offer()
        #expect(offer.extensions.map(\.id) == ["example.first"] && offer.tools.map(\.name) == ["kept"])
        let leftOut = offer.leftOut.joined(separator: "\n")
        for line in [
            "example.first: tool shell_run is the name of one of Apelin's own tools",
            "example.first: tool build is the name of one of Apelin's own tools",
            "example.first: tool Upper is not a name", "example.first: tool two__parts is not a name",
            "example.first: tool trailing_ is not a name", "example.first: tool with-dash is not a name",
            "example.first: tool shared is declared by example.second as well",
            "example.second: tool shared is declared by example.first as well",
            "example.second: tool explains takes an argument named reason",
        ] {
            #expect(leftOut.contains(line), "no \(line) in \(leftOut)")
        }

        let home2 = try TemporaryHome()
        defer { home2.remove() }
        let inst2 = try InstalledToolExtensions(in: home2)
        try inst2.installShipped()
        try inst2.install("example.broken", manifest: Data("{\"schemaVersion\": 1".utf8))
        try inst2.install("example.misnamed", manifest: InstalledToolExtensions.manifest("example.other", name: "Other", tools: [("other", [:])]))
        let offer2 = inst2.offer()
        #expect(offer2.tools.map(\.name) == ["assemble", "disassemble", "symbols"] && offer2.leftOut.count == 2)
        #expect(offer2.leftOut.contains { $0.hasPrefix("example.broken: manifest.json does not parse") })
        #expect(offer2.leftOut.contains("example.misnamed: manifest id example.other does not match its directory"))
        let device = ToolExtensionOffer.read(installRoot: inst2.path, policy: ToolManifestPolicy())
        #expect(device.extensions.isEmpty && device.leftOut.count == 4 && device.leftOut.allSatisfy { $0.contains("is owned by uid \(getuid()), not 0") })
        #expect(ToolExtensionOffer.read(installRoot: nil, policy: InstalledToolExtensions.policy) == .none)
    }

    @Test
    func `environment prompt lists offered extensions and approval policy gates Strict calls`() throws {
        let (h, installed, offer) = try Self.shippedHarness()
        defer { h.remove() }
        let config = AgentSessionConfiguration(
            project: h.home.project, provider: .githubCopilot(model: "m"), approval: ApprovalPolicy(mode: .confirm),
            dataRoot: h.home.dataRoot, installRoot: installed.path, toolExtensionPolicy: InstalledToolExtensions.policy,
        )
        let root = try ScopedRoot(h.home.projectURL)
        let section = EnvironmentPrompt.section(EnvironmentPrompt.inputs(config, root: root, device: .current, toolExtensions: offer.extensions))
        #expect(section.contains("\n- Agent tool extensions, packages the user installs and removes with their package manager, whose tools are among yours. Each runs in its own process as mobile, outside the project, so give it absolute paths; their tools ask in Strict mode:\n  - Assembler 1.0.0 (wiki.qaq.apelin.agent-tools.assembler): assemble.\n  - Disassembler 1.1.0 (wiki.qaq.apelin.agent-tools.disassembler): disassemble, symbols."))
        #expect(!EnvironmentPrompt.section(EnvironmentPrompt.inputs(config, root: root, device: .current)).contains("Agent tool extensions"))
        #expect(PromptState.read(config, root: root, skills: []).environment == section)

        let symbols = try #require(offer.tools.first { $0.name == "symbols" })
        let facts = InvocationFacts(tool: .toolExtension(symbols))
        #expect(ApprovalPolicy(mode: .relaxed).evaluate(facts, root: root) == .allow(.relaxed))
        #expect(ApprovalPolicy(mode: .full).evaluate(facts, root: root) == .allow(.relaxed))
        #expect(ApprovalPolicy(mode: .confirm).evaluate(facts, root: root) == .ask(
            reason: "symbols is a tool of Disassembler 1.1.0, an agent tool extension that runs in its own process. Review it before running.", detail: .none,
        ))
        #expect(ToolRunner.allowsSessionScope(.toolExtension(symbols), detail: .none))
    }

    @Test(.timeLimit(.minutes(1)))
    func `under Strict a call waits, session grant covers repeats, and version upgrade re-asks`() async throws {
        let fake = FakeHost.standard()
        Self.wireToolHost(fake)
        let (h, _, offer) = try Self.shippedHarness(mode: .confirm, fake: fake)
        defer { h.remove() }
        let assemble = try Self.tool("assemble", of: h.runner, offer: offer)
        let arguments: KWWKAI.JSONValue = ["reason": "Encode a return", "arch": "arm64", "source": "ret"]
        func waitAsked(_ count: Int) async -> [ApprovalRequest] {
            while h.asked.count < count {
                await Task.yield()
            }; return h.asked
        }

        let first = Task { try await assemble.execute("call-1", arguments, nil, nil) }
        let request = try #require(await waitAsked(1).first)
        #expect(request.tool == "assemble" && request.allowsSessionScope && request.arguments == #"{"arch":"arm64","source":"ret"}"#)
        #expect(fake.requests(ToolHostCallRequest.self).isEmpty)
        try await h.gate.resolve(request.id, decision: .approve(.session))
        _ = try await first.value
        _ = try await assemble.execute("call-2", arguments, nil, nil)
        #expect(fake.requests(ToolHostCallRequest.self).count == 2 && h.asked.count == 1)

        var upgraded = offer
        upgraded.extensions[0].version = "1.0.1"
        let third = Task { try await Self.tool("assemble", of: h.runner, offer: upgraded).execute("call-3", arguments, nil, nil) }
        let again = try #require(await waitAsked(2).last)
        #expect(again.reason.contains("Assembler 1.0.1"))
        try await h.gate.resolve(again.id, decision: .approve(.once))
        _ = try await third.value
        #expect(fake.requests(ToolHostCallRequest.self).count == 3)
    }

    @Test
    func `extension sessions open lazily, reuse, reopen once on exit, format errors, and close cleanly`() async throws {
        let fake = FakeHost.standard(), ended = LockedBox(Set<String>())
        Self.wireToolHost(fake) { id in ended.withValue { $0.contains(id) } }
        let (h, _, offer) = try Self.shippedHarness(fake: fake)
        defer { h.remove() }
        #expect(fake.requests(ToolHostOpenRequest.self).isEmpty)
        let symbols = try Self.tool("symbols", of: h.runner, offer: offer)
        let disassemble = try Self.tool("disassemble", of: h.runner, offer: offer)
        let assemble = try Self.tool("assemble", of: h.runner, offer: offer)

        #expect(try await toolText(symbols.execute("call-1", ["reason": "List", "binary": "/usr/lib/dyld", "filter": "", "arch": .null, "kind": "defined"], nil, nil)) == "symbols ran")
        _ = try await disassemble.execute("call-2", ["reason": "Look", "binary": "", "address": "_main"], nil, nil)
        #expect(fake.requests(ToolHostOpenRequest.self).map(\.id) == [Self.disassembler])
        let calls = fake.requests(ToolHostCallRequest.self)
        #expect(calls.map(\.sessionID) == ["tool-session-1", "tool-session-1"] && calls.map(\.tool) == ["symbols", "disassemble"])
        #expect(calls[0].arguments == .object(["binary": .string("/usr/lib/dyld"), "kind": .string("defined")]))
        #expect(calls[1].arguments == .object(["binary": .string(""), "address": .string("_main")]) && calls.allSatisfy { $0.timeoutSeconds == 30 })

        ended.withValue { _ = $0.insert("tool-session-1") }
        _ = try await symbols.execute("call-3", ["reason": "Again", "binary": "/usr/lib/dyld"], nil, nil)
        #expect(fake.requests(ToolHostOpenRequest.self).map(\.id) == [Self.disassembler, Self.disassembler])
        #expect(fake.requests(ToolHostCallRequest.self).suffix(2).map(\.sessionID) == ["tool-session-1", "tool-session-2"])
        _ = try await assemble.execute("call-4", ["reason": "Encode", "arch": "arm64", "source": "nop"], nil, nil)

        fake.on(.toolHostCall, reply: ToolHostCallResponse(text: "", error: .object(["code": .string("invalidArguments"), "message": .string("count must be at most 1000")])))
        do {
            _ = try await disassemble.execute("call-err", ["reason": "Look", "binary": "/usr/lib/dyld", "address": "0x1000", "count": 5000], nil, nil)
            Issue.record("the call succeeded")
        } catch { #expect(error.localizedDescription == "Disassembler answered invalidArguments: count must be at most 1000") }

        await h.runner.closeToolExtensions()
        #expect(fake.requests(ToolHostCloseRequest.self).map(\.sessionID) == ["tool-session-3", "tool-session-2"])
        await #expect(throws: ConversationClosingError.self) { try await symbols.execute("call-5", ["reason": "Late", "binary": "/usr/lib/dyld"], nil, nil) }
        #expect(fake.requests(ToolHostOpenRequest.self).count == 3)
    }

    @Test
    func `returned files save under Attachments, images show to model, and empty answers report cleanly`() async throws {
        let fake = FakeHost.standard()
        Self.wireToolHost(fake)
        let (h, _, offer) = try Self.shippedHarness(fake: fake)
        defer { h.remove() }
        let listing = Data("0000000100003f50 T _main\n".utf8)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                         space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let png = NSMutableData(), dest = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        try CGImageDestinationAddImage(dest, #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))
        let image = png as Data

        fake.on(.toolHostCall) { _ in
            (ToolHostCallResponse(text: "1 symbol", attachments: [
                ToolHostAttachment(descriptor: DescriptorSlot(index: 0), name: "symbols.txt", mimeType: "text/plain", byteCount: listing.count, sha256: "0"),
                ToolHostAttachment(descriptor: DescriptorSlot(index: 1), name: "graph.png", mimeType: nil, byteCount: image.count, sha256: "0"),
            ]), [descriptor(holding: listing), descriptor(holding: image)])
        }
        let symbols = try Self.tool("symbols", of: h.runner, offer: offer)
        let result = try await symbols.execute("call-1", ["reason": "List them", "binary": "/usr/lib/dyld", "output": "file"], nil, nil)
        let copies = FileShow.copies(in: result.details)
        #expect(copies.map(\.name) == ["symbols.txt", "graph.png"] && copies.map(\.mimeType) == ["text/plain", "image/png"])
        #expect(copies.allSatisfy { $0.path.hasPrefix("Attachments/") })
        #expect(try copies.map { try Data(contentsOf: h.home.projectURL.appendingPathComponent($0.path)) } == [listing, image])
        #expect(toolText(result) == "1 symbol\n\nFiles it returned, shown to the user in this conversation and saved for file_read:\n- \(copies[0].path): symbols.txt, text/plain, \(listing.count) bytes\n- \(copies[1].path): graph.png, image/png, \(image.count) bytes")
        #expect(result.content.filter {
            if case .image = $0 {
                true
            } else {
                false
            }
        }.count == 1)

        fake.on(.toolHostCall) { _ in (ToolHostCallResponse(text: "", attachments: [ToolHostAttachment(descriptor: DescriptorSlot(index: 0), name: "symbols.txt", mimeType: "text/plain", byteCount: listing.count, sha256: "0")]), [descriptor(holding: listing)]) }
        #expect(try await toolText(symbols.execute("call-2", ["reason": "List them", "binary": "/usr/lib/dyld", "output": "file"], nil, nil)).hasPrefix("Files it returned, shown to the user"))
        fake.on(.toolHostCall, reply: ToolHostCallResponse(text: ""))
        let nothing = try await symbols.execute("call-3", ["reason": "List them", "binary": "/usr/lib/dyld"], nil, nil)
        #expect(toolText(nothing) == "symbols answered with nothing." && FileShow.copies(in: nothing.details).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `an extension installed mid-chat is callable on the next message and its file is shown`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let installed = try InstalledToolExtensions(in: home)
        let provider = await registerFauxProvider()
        defer { provider.unregister() }
        let sentBox = LockedBox<[(systemPrompt: String?, tools: [Tool]?, messages: [Message])]>([])
        func reply(_ m: AssistantMessage) -> FauxResponseStep {
            .factory { c, _, _, _ in sentBox.withValue { $0.append((c.systemPrompt, c.tools, c.messages)) }; return m }
        }
        provider.setResponses([
            reply(fauxAssistantMessage("Nothing to disassemble with.")),
            reply(fauxAssistantMessage(blocks: [fauxToolCall(name: "symbols", arguments: ["reason": "List", "binary": "/usr/lib/dyld", "output": "file"], id: "call-1")], stopReason: .toolUse)),
            reply(fauxAssistantMessage("Listed.")),
        ])
        let fake = FakeHost.standard()
        Self.wireToolHost(fake)
        fake.on(.toolHostCall) { _ in (ToolHostCallResponse(text: "1 symbol", attachments: [ToolHostAttachment(descriptor: DescriptorSlot(index: 0), name: "symbols.txt", mimeType: "text/plain", byteCount: 8, sha256: "0")]), [descriptor(holding: Data("T _main\n".utf8))]) }
        let session = try await home.session(provider: .registered(provider.getModel()), mode: .relaxed, installRoot: installed.path, toolExtensionPolicy: InstalledToolExtensions.policy, fake: fake)
        try await session.prompt("Disassemble dyld.", messageID: UUID()); await session.waitForIdle()
        try installed.installShipped()
        try await session.prompt("I installed the Disassembler.", messageID: UUID()); await session.waitForIdle()
        let log = try await session.log.records(afterSeq: 0)
        await session.close()

        let sent = sentBox.withValue { $0 }
        try #require(sent.count == 3)
        #expect(sent[0].tools?.contains { $0.name == "symbols" } == false)
        #expect(sent[1].tools?.map(\.name).suffix(3) == ["assemble", "disassemble", "symbols"])
        #expect(sent[1].tools == sent[2].tools && sent[1].systemPrompt == sent[0].systemPrompt)
        func lastUser(_ messages: [Message]) -> String {
            guard case let .user(u)? = messages.last(where: {
                if case .user = $0 {
                    true
                } else {
                    false
                }
            }) else { return "" }
            return u.content.compactMap {
                if case let .text(c) = $0 {
                    c.text
                } else {
                    nil
                }
            }.joined()
        }
        #expect(lastUser(sent[1].messages).contains("- now: Disassembler 1.1.0 (wiki.qaq.apelin.agent-tools.disassembler): disassemble, symbols."))
        #expect(!lastUser(sent[0].messages).contains("Agent tool extensions"))
        #expect(fake.requests(ToolHostOpenRequest.self).map(\.id) == [Self.disassembler])
        #expect(fake.requests(ToolHostCloseRequest.self).map(\.sessionID) == ["tool-session-1"])
        let shown = try #require(log.compactMap {
            if case let .toolCallFinished(r) = $0.event {
                r
            } else {
                nil
            }
        }.first?.attachments)
        #expect(try shown.map(\.name) == ["symbols.txt"] && Data(contentsOf: home.projectURL.appendingPathComponent(shown[0].path)) == Data("T _main\n".utf8))
    }
}
