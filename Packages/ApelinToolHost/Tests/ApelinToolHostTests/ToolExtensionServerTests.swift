@testable import ApelinToolCore
import Foundation
import Testing

@Suite("ToolExtensionServer & Core")
struct ToolExtensionServerTests {
    private final class Session {
        let process = Process(), input = Pipe(), output = Pipe()
        let reader: LineReader

        init() throws {
            process.executableURL = URL(fileURLWithPath: fakeToolExecutable)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            reader = LineReader(descriptor: output.fileHandleForReading.fileDescriptor, maxLineBytes: 1 << 20)
        }

        deinit { try? input.fileHandleForWriting.close(); process.waitUntilExit() }

        func send(_ text: String) {
            input.fileHandleForWriting.write(Data((text + "\n").utf8))
        }

        func call(_ id: String, _ tool: String, _ args: String = "{}", version: Int = 1) {
            send(#"{"protocolVersion":\#(version),"type":"call","requestID":"\#(id)","tool":"\#(tool)","args":\#(args)}"#)
        }

        func receive() throws -> ToolFrame {
            guard case let .line(line) = reader.next() else { throw CocoaError(.fileReadUnknown) }
            return try ToolFrameCodec.decode(line)
        }

        func hello(_ versions: String = "[1]", version: Int = 1) throws -> ToolFrame {
            send(#"{"protocolVersion":\#(version),"type":"hello","requestID":"h","supportedVersions":\#(versions)}"#)
            return try receive()
        }
    }

    @Test func `bad frames oversized and versions`() throws {
        let s1 = try Session()
        s1.call("c0", "echo", #"{"text":"ok"}"#)
        #expect(try s1.receive().error?.code == .notNegotiated)
        #expect(try s1.hello().type == .hello)

        s1.send("not json at all")
        let bad = try s1.receive()
        #expect(bad.type == .error && bad.error?.code == .badFrame && bad.requestID == nil)

        s1.send(#"{"protocolVersion":1,"type":"nonsense","requestID":"r7"}"#)
        let salvaged = try s1.receive()
        #expect(salvaged.error?.code == .badFrame && salvaged.requestID == "r7")

        s1.call("c2", "echo", #"{"text":"ok"}"#, version: 2)
        let mismatch = try s1.receive()
        #expect(mismatch.error?.code == .protocolVersionMismatch && mismatch.requestID == "c2")

        s1.send(String(repeating: "z", count: (1 << 20) + 10))
        #expect(try s1.receive().error?.code == .frameTooLarge)

        s1.call("c3", "echo", #"{"text":"resynced"}"#)
        #expect(try s1.receive().content == [.text("resynced")])

        let noCommon = try Session().hello("[7,8]", version: 7)
        #expect(noCommon.type == .error && noCommon.error?.code == .protocolVersionMismatch)
    }

    @Test func `busy cancel and answering slot`() throws {
        let s1 = try Session()
        #expect(try s1.hello().maxConcurrentCalls == 2)
        ["s1", "s2", "s3"].forEach { s1.call($0, "sleep", #"{"seconds":0.3}"#) }
        let busy = try s1.receive()
        #expect(busy.requestID == "s3" && busy.error?.code == .busy)
        s1.send(#"{"protocolVersion":1,"type":"cancel","requestID":"s1"}"#)
        let cancelled = try s1.receive()
        #expect(cancelled.requestID == "s1" && cancelled.error?.code == .cancelled)
        #expect(try s1.receive().requestID == "s2")

        // A result blocked on stdout releases its slot immediately so a queued call can proceed.
        let s2 = try Session()
        #expect(try s2.hello().maxConcurrentCalls == 2)
        s2.call("big", "bigResult", #"{"bytes":600000}"#)
        s2.call("sl", "sleep", #"{"seconds":1}"#)
        Thread.sleep(forTimeInterval: 0.3)
        s2.call("e1", "echo", #"{"text":"ok"}"#)
        var frames: [String: ToolFrame] = [:]
        while frames["e1"] == nil {
            let f = try s2.receive(); frames[f.requestID ?? ""] = f
        }
        #expect(frames["big"]?.type == .result && frames["e1"]?.content == [.text("ok")])
    }

    @Test func `describe and core primitives`() throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: fakeToolExecutable)
        process.arguments = ["--describe"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let desc = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(desc["id"] == "wiki.qaq.apelin.agent-tools.fake" && desc["tools"]?.arrayValue?.contains { $0["name"] == "echo" } == true)

        let fds = try ToolAttachmentChannel.makePipe()
        defer { close(fds.read) }
        _ = ("one\r\n\ntwo\n" + String(repeating: "x", count: 50) + "\nthree").withCString { write(fds.write, $0, strlen($0)) }
        close(fds.write)
        let reader = LineReader(descriptor: fds.read, maxLineBytes: 10)
        #expect((0 ..< 5).map { _ in reader.next() } == [.line(Data("one".utf8)), .line(Data("two".utf8)), .oversized, .line(Data("three".utf8)), .endOfFile])

        let (mine, theirs) = try ToolAttachmentChannel.makePair()
        defer { close(theirs) }
        let channel = ToolAttachmentChannel(socket: mine, maxAttachmentBytes: 1024, maxPending: 4)
        channel.start()
        #expect(send(theirs, nil, 0, 0) == 0)
        Thread.sleep(forTimeInterval: 0.2)
        let reused = (0 ..< 16).flatMap { _ -> [Int32] in
            var pair: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            return pair
        }
        defer { reused.forEach { close($0) } }
        channel.stop()
        var polls = reused.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        #expect(poll(&polls, nfds_t(polls.count), 100) == 0)
    }

    @Test func `schema validator and int bounds`() {
        let schema: JSONValue = [
            "type": "object",
            "properties": ["binary": ["type": "string", "minLength": 1], "count": ["type": "integer", "minimum": 1, "maximum": 10], "arch": ["type": "string", "enum": ["arm64", "x86_64"]]],
            "required": ["binary"], "additionalProperties": false,
        ]
        #expect(ToolSchemaValidator.problem(with: ["binary": "/bin/ls", "count": 3], against: schema) == nil)
        let cases: [(JSONValue, String)] = [
            (["count": 3], "args.binary is required"), (["binary": "a", "count": 1.5], "args.count must be integer"),
            (["binary": "a", "count": 11], "args.count must be at most 10"), (["binary": "a", "other": 1], "args.other is not a parameter"),
        ]
        cases.forEach { #expect(ToolSchemaValidator.problem(with: $0.0, against: schema) == $0.1) }
        #expect(ToolSchemaValidator.problem(with: ["binary": "a", "arch": "mips"], against: schema) != nil)
        #expect(ToolSchemaValidator.problem(with: "not an object", against: schema) != nil)
        #expect(JSONValue.number(0x1p63).intValue == nil && JSONValue.number(-0x1p63).intValue == Int.min)
        #expect(ToolSchemaValidator.problem(with: .number(0x1p64), against: ["type": "integer", "maximum": .number(0x1p63)]) == "args must be at most 9.223372036854776e+18")
    }
}
