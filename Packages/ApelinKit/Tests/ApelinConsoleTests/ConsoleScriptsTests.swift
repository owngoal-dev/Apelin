@testable import ApelinConsole
import ApelinCore
import ApelinProtocol
import Foundation
import XCTest

final class ConsoleScriptsTests: XCTestCase {
    private static let notScripted: Set<AppOperation> = [
        .agentAPIConfiguration, .gitCredentialSet, .feedbackStar, .devicePasscodeSave,
    ]

    private static func consoleFolder(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Documents/Console/\(name)", isDirectory: true)
    }

    private func scripts(in folder: URL = consoleFolder("scripts")) throws -> [(name: String, script: ConsoleScript)] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }.sorted()
        XCTAssertFalse(names.isEmpty, "no scripts in \(folder.path)")
        return try names.map { name in
            do { return try (name, JSONCoding.decode(ConsoleScript.self, from: Data(contentsOf: folder.appendingPathComponent(name)))) }
            catch { throw ConsoleFailure("\(name) does not decode: \(error)") }
        }
    }

    func testEveryScriptIsWellFormed() throws {
        for (name, script) in try scripts() + scripts(in: Self.consoleFolder("demo")) {
            XCTAssertNotNil(script.name, "\(name) has no name")
            XCTAssertFalse(script.steps.isEmpty, "\(name) has no steps")
            var labels = Set<String>()
            for (index, step) in script.steps.enumerated() {
                let place = "\(name) step \(index) (\(step.op))"
                let request = step.request ?? .object([:])
                for label in Self.referencedLabels(request) {
                    XCTAssertTrue(labels.contains(label), "\(place) refers to ${\(label)…} before any step has that label")
                }
                if let builtin = ConsoleBuiltin(rawValue: step.op) {
                    switch builtin {
                    case .wait: XCTAssertNotNil(request["seconds"]?.doubleValue, "\(place): wait takes seconds")
                    case .expect:
                        XCTAssertNoThrow(try request.decode(ConsoleExpectation.self), place)
                        if let target = request["step"]?.stringValue {
                            XCTAssertTrue(labels.contains(target), "\(place) expects unknown \(target)")
                        }
                    }
                } else if let operation = AppOperation(rawValue: step.op) {
                    if !ConsoleSubstitution.hasReference(request) {
                        XCTAssertNoThrow(try Self.decode(operation.requestType, request), "\(place): request does not decode")
                    }
                } else {
                    XCTFail("\(place): unknown op \(step.op)")
                }
                if let label = step.label {
                    XCTAssertTrue(labels.insert(label).inserted, "\(place): duplicate label \(label)")
                }
            }
        }
    }

    func testTheScriptsCallEveryOperation() throws {
        let called = try Set(scripts().flatMap { $0.script.steps.compactMap { AppOperation(rawValue: $0.op) } })
        for op in AppOperation.allCases where !Self.notScripted.contains(op) {
            XCTAssertTrue(called.contains(op), "no script calls \(op.rawValue)")
        }
        for op in Self.notScripted {
            XCTAssertFalse(called.contains(op), "\(op.rawValue) is scripted now; take it off notScripted")
        }
    }

    private static func referencedLabels(_ value: JSONValue) -> [String] {
        switch value {
        case let .string(text):
            var labels: [String] = []
            var rest = Substring(text)
            while let open = rest.range(of: "${") {
                let tail = rest[open.upperBound...]
                let end = tail.firstIndex { $0 == "." || $0 == "}" } ?? tail.endIndex
                labels.append(String(tail[..<end]))
                rest = tail[end...]
            }
            return labels
        case let .array(items): return items.flatMap(referencedLabels)
        case let .object(object): return object.values.flatMap(referencedLabels)
        default: return []
        }
    }

    private static func decode<R: OperationRequest>(_: R.Type, _ request: JSONValue) throws {
        _ = try request.decode(R.self)
    }
}
