import Foundation

public enum ToolSchemaValidator {
    public static func problem(with value: JSONValue, against schema: JSONValue, at path: String = "args") -> String? {
        guard case let .object(rules) = schema else { return nil }
        if let type = rules["type"] {
            let names: [String] = switch type {
            case let .string(name): [name]
            case let .array(list): list.compactMap(\.stringValue)
            default: []
            }
            guard names.isEmpty || names.contains(where: { matches(value, type: $0) }) else {
                return "\(path) must be \(names.joined(separator: " or "))"
            }
        }
        if let options = rules["enum"]?.arrayValue, !options.contains(value) {
            return "\(path) must be one of \(options.compactMap { $0.stringValue ?? $0.intValue.map(String.init) }.joined(separator: ", "))"
        }
        switch value {
        case let .object(object):
            let properties = rules["properties"]?.objectValue ?? [:]
            if let missing = (rules["required"]?.arrayValue?.compactMap(\.stringValue) ?? []).first(where: { object[$0] == nil }) {
                return "\(path).\(missing) is required"
            }
            if rules["additionalProperties"] == .bool(false), let extra = object.keys.sorted().first(where: { properties[$0] == nil }) {
                return "\(path).\(extra) is not a parameter"
            }
            return object.sorted { $0.key < $1.key }.lazy.compactMap { k, v in properties[k].flatMap { problem(with: v, against: $0, at: "\(path).\(k)") } }.first
        case let .array(items):
            guard rules["maxItems"]?.intValue.map({ items.count <= $0 }) ?? true else { return "\(path) has more than \(rules["maxItems"]!.intValue!) items" }
            return rules["items"].flatMap { rule in items.enumerated().lazy.compactMap { problem(with: $1, against: rule, at: "\(path)[\($0)]") }.first }
        case let .number(number):
            if let min = rules["minimum"]?.doubleValue, number < min {
                return "\(path) must be at least \(format(min))"
            }
            if let max = rules["maximum"]?.doubleValue, number > max {
                return "\(path) must be at most \(format(max))"
            }
        case let .string(string):
            if let min = rules["minLength"]?.intValue, string.count < min {
                return "\(path) is shorter than \(min) characters"
            }
            if let max = rules["maxLength"]?.intValue, string.count > max {
                return "\(path) is longer than \(max) characters"
            }
        default: break
        }
        return nil
    }

    private static func matches(_ value: JSONValue, type: String) -> Bool {
        switch (type, value) {
        case ("null", .null), ("boolean", .bool), ("number", .number), ("string", .string), ("array", .array), ("object", .object): true
        case let ("integer", .number(number)): number.rounded() == number
        default: false
        }
    }

    private static func format(_ number: Double) -> String {
        Int64(exactly: number).map(String.init) ?? String(number)
    }
}
