import ApelinCodeSign
import ApelinMachO
import Foundation
import Testing

struct CodeSignerTests {
    private func fixture(_ path: String) throws -> URL {
        try #require(Bundle.module.resourceURL?.appendingPathComponent(path))
    }

    @Test(arguments: [
        ("Fixture.dylib", false), ("Thin.dylib", false), ("Unsigned.dylib", false), ("FixtureBundle", false),
        ("fixture-tool", false), ("fixture-tool-entitled", true), ("FixtureApp", true),
    ])
    func `matches ldid byte for byte`(_ name: String, _ entitled: Bool) throws {
        let input = try Data(contentsOf: fixture("input/\(name)"))
        let expected = try Data(contentsOf: fixture("expected/\(name)"))
        let entitlements = entitled ? try Data(contentsOf: fixture("entitlements.plist")) : nil
        let signed = try CodeSigner.sign(input, options: .init(identifier: name, entitlements: entitlements))
        #expect(signed.count == expected.count, "\(name)")
        #expect(zip(signed, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset == nil, "\(name)")
    }

    @Test func `reads back idempotent and refuses invalid inputs`() throws {
        let entitlements = try Data(contentsOf: fixture("entitlements.plist"))
        let signed = try CodeSigner.sign(Data(contentsOf: fixture("input/FixtureApp")), options: .init(identifier: "FixtureApp", entitlements: entitlements))
        let image = try MachOImage(data: signed)
        #expect(image.slices.count == 2)
        for slice in image.slices {
            #expect(try image.entitlementsDictionary(of: slice)?["get-task-allow"] as? Bool == true)
        }

        let dylib = try Data(contentsOf: fixture("input/Fixture.dylib"))
        let once = try CodeSigner.sign(dylib, options: .init(identifier: "Fixture.dylib"))
        #expect(try CodeSigner.sign(once, options: .init(identifier: "Fixture.dylib")) == once)

        #expect(throws: CodeSignFailure.notCode) { try CodeSigner.sign(Data("not a binary".utf8), options: .init(identifier: "x")) }
        var object = try Data(contentsOf: fixture("input/Thin.dylib"))
        object[12] = 1 // MH_OBJECT
        #expect(throws: CodeSignFailure.notCode) { try CodeSigner.sign(object, options: .init(identifier: "x")) }
        #expect(throws: (any Error).self) { try CodeSigner.sign(object.prefix(40), options: .init(identifier: "x")) }

        let real = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>x</key><real>1.5</real></dict></plist>".utf8)
        #expect(throws: CodeSignFailure.unsupportedEntitlements) {
            try CodeSigner.sign(Data(contentsOf: fixture("input/fixture-tool")), options: .init(identifier: "t", entitlements: real))
        }
    }

    @Test func `codesign and ldid read the signature`() throws {
        let ldid = ["/opt/homebrew/bin/ldid", "/usr/local/bin/ldid"].first { FileManager.default.isExecutableFile(atPath: $0) }
        let signed = try CodeSigner.sign(Data(contentsOf: fixture("input/fixture-tool")), options: .init(identifier: "fixture-tool", entitlements: Data(contentsOf: fixture("entitlements.plist"))))
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("apelin-codesign-\(UUID().uuidString.prefix(8))")
        try signed.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        func run(_ tool: String, _ args: [String]) throws -> String {
            let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        let codesign = try run("/usr/bin/codesign", ["-dv", "--verbose=4", url.path])
        #expect(codesign.contains("Identifier=fixture-tool") && codesign.contains("Hash type=sha256") && codesign.contains("CodeDirectory v=20400") && codesign.contains("Internal requirements count=1"))
        if let ldid {
            #expect(try run(ldid, ["-e", url.path]).contains("<key>get-task-allow</key>"))
        }
    }
}
