import ApelinCore
import Foundation

public struct ConsoleScript: Decodable {
    public var name: String?
    public var steps: [ConsoleStep]

    public init(from decoder: Decoder) throws {
        // Accepts either a bare step array or {"name": …, "steps": […]}.
        if let steps = try? decoder.singleValueContainer().decode([ConsoleStep].self) {
            name = nil; self.steps = steps; return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        steps = try c.decode([ConsoleStep].self, forKey: .steps)
    }

    private enum CodingKeys: String, CodingKey { case name, steps }
}

public struct ConsoleStep: Decodable {
    public var op: String
    public var request: JSONValue?
    public var label: String?
    public var follow: Bool?
    public var allowError: Bool?
    public var timeoutSeconds: Double?
}

public enum ConsoleBuiltin: String, CaseIterable { case wait, expect }

public struct ConsoleExpectation: Decodable {
    public var step: String?
    public var ok: Bool?
    public var errorCode: String?
    public var state: String?
    public var path: String?
    public var equals: JSONValue?
    public var exists: Bool?
}

struct ConsoleStepResult {
    var ok: Bool
    var response: JSONValue?
    var error: JSONValue?
    var events: [JSONValue] = []
    var state: String?

    var json: JSONValue {
        var object: [String: JSONValue] = ["ok": .bool(ok), "events": .array(events)]
        if let response {
            object["response"] = response
        }
        if let error {
            object["error"] = error
        }
        if let state {
            object["state"] = .string(state)
        }
        if let last = events.last {
            object["lastEvent"] = last
        }
        return .object(object)
    }
}

enum ConsoleSubstitution {
    /// Replaces `${label.path}` in strings; an exact reference keeps its JSON type.
    static func apply(_ value: JSONValue, results: [String: ConsoleStepResult]) throws -> JSONValue {
        switch value {
        case let .string(text): try substitute(text, results: results)
        case let .array(items): try .array(items.map { try apply($0, results: results) })
        case let .object(object): try .object(object.mapValues { try apply($0, results: results) })
        default: value
        }
    }

    static func hasReference(_ value: JSONValue) -> Bool {
        switch value {
        case let .string(text): text.contains("${")
        case let .array(items): items.contains(where: hasReference)
        case let .object(object): object.values.contains(where: hasReference)
        default: false
        }
    }

    private static func substitute(_ text: String, results: [String: ConsoleStepResult]) throws -> JSONValue {
        guard text.contains("${") else { return .string(text) }
        if text.hasPrefix("${"), text.hasSuffix("}"),
           text.dropFirst(2).firstIndex(of: "}") == text.index(before: text.endIndex)
        {
            return try lookup(String(text.dropFirst(2).dropLast()), results: results)
        }
        var output = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            output += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].firstIndex(of: "}") else {
                throw ConsoleFailure("unterminated ${ in \"\(text)\"")
            }
            let value = try lookup(String(rest[open.upperBound ..< close]), results: results)
            if case let .string(string) = value {
                output += string
            } else {
                try output += String(decoding: JSONCoding.encode(value), as: UTF8.self)
            }
            rest = rest[rest.index(after: close)...]
        }
        return .string(output + rest)
    }

    private static func lookup(_ reference: String, results: [String: ConsoleStepResult]) throws -> JSONValue {
        let parts = reference.split(separator: ".", maxSplits: 1).map(String.init)
        guard let label = parts.first, let result = results[label] else {
            throw ConsoleFailure("no step labelled \"\(parts.first ?? "")\" before ${\(reference)}")
        }
        guard parts.count == 2 else { return result.json }
        guard let value = result.json.value(at: parts[1]) else {
            throw ConsoleFailure("${\(reference)} is not in that step's result")
        }
        return value
    }
}

struct ConsoleFailure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) {
        self.description = description
    }
}
