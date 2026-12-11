@_spi(Testing) import ApelinToolExtension
import Darwin
import Foundation

let env = ProcessInfo.processInfo.environment
let versions = env["FAKE_PROTOCOL_VERSIONS"].map { $0.split(separator: ",").compactMap { Int($0) } } ?? ToolProtocol.supportedVersions
let identity = env["FAKE_EXTENSION_ID"] ?? "wiki.qaq.apelin.agent-tools.fake"

func tool(
    _ name: String, _ props: [String: JSONValue] = [:], required: [String] = [],
    _ run: @escaping @Sendable (ToolCallContext) async throws -> ToolOutput,
) -> ToolHandler {
    let schema: JSONValue = ["type": "object", "properties": .object(props), "required": .array(required.map { .string($0) }), "additionalProperties": false]
    return ToolHandler(ToolDescriptor(name: name, description: name, parameters: schema, risk: .readOnly), run: run)
}

var server: ToolExtensionServer!

let tools: [ToolHandler] = [
    tool("echo", ["text": ["type": "string"]], required: ["text"]) { .text($0.arguments["text"]?.stringValue ?? "") },
    tool("sleep", ["seconds": ["type": "number", "minimum": 0]], required: ["seconds"]) { call in
        let seconds = call.arguments["seconds"]?.doubleValue ?? 0
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            try call.checkCancellation()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return .text("slept \(seconds)")
    },
    tool("hang") { _ in sleep(600); return .text("woke") },
    tool("crash") { _ in FileHandle.standardError.write(Data("about to crash\n".utf8)); abort() },
    tool("garbage") { _ in
        server.writeRawForTesting(Data("this is not json\n".utf8))
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return .text("unreachable")
    },
    tool("huge", ["bytes": ["type": "integer"]], required: ["bytes"]) { call in
        server.writeRawForTesting(Data(repeating: 0x78, count: call.arguments["bytes"]?.intValue ?? 0) + Data([0x0A]))
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return .text("unreachable")
    },
    tool("bigResult", ["bytes": ["type": "integer"]], required: ["bytes"]) { .text(String(repeating: "y", count: $0.arguments["bytes"]?.intValue ?? 0)) },
    tool("print") { _ in print("stray stdout line"); fflush(stdout); return .text("printed") },
    tool("inspect", ["file": ["type": "string"]]) { call in
        guard let file = try call.attachment(forArgument: "file") else { throw ToolFailure.invalidArguments("no attachment for file") }
        let data = try file.readAll()
        let path = NSTemporaryDirectory() + "fake-tool-\(getpid())-\(call.requestID)"
        FileManager.default.createFile(atPath: path, contents: Data(data.reversed()))
        let copy = try ToolOutgoingAttachment(path: path, mimeType: "application/octet-stream", name: "reversed")
        unlink(path)
        var byte: UInt8 = 0
        let writable = pwrite(file.descriptor, &byte, 1, 0) >= 0 ? "writable" : "read-only"
        return ToolOutput([.text("received \(data.count) bytes, descriptor \(file.descriptor), \(writable)"), .file(copy)])
    },
    tool("missingFile") { call in
        let frame = ToolFrame(type: .result, requestID: call.requestID, content: [.attachment(ToolAttachmentReference(id: "never-sent"))])
        try server.writeRawForTesting(ToolFrameCodec.encode(frame))
        sleep(3)
        return .text("unreachable")
    },
    tool("fail") { _ in throw ToolFailure("deliberate failure") },
]

server = ToolExtensionServer(peer: ToolPeer(name: identity, version: "1.0"), tools: tools, limits: ToolProtocolLimits(maxConcurrentCalls: 2), supportedVersions: versions)
server.run()
