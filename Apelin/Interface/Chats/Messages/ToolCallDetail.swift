import ApelinCore
import Foundation

/// A tool call formatted as named argument sections followed by its result.
struct ToolCallDetail: Equatable {
    struct Section: Equatable {
        let name: String?
        let value: String
    }

    let sections: [Section]

    init(detail: String, title: String) {
        let separator = detail.range(of: "\n\n")
        let head = separator.map { String(detail[..<$0.lowerBound]) } ?? detail
        let decoded = head.isEmpty ? JSONValue.object([:]) : try? JSONCoding.decode(JSONValue.self, from: Data(head.utf8))
        guard case let .object(values)? = decoded else {
            sections = detail.isEmpty ? [] : [Section(name: nil, value: detail)]
            return
        }
        sections = ToolCallDetail(values: values, title: title, result: separator.map { String(detail[$0.upperBound...]) }).sections
    }

    init(values: [String: JSONValue], title: String, result: String? = nil) {
        var sections = values
            .filter { name, value in !(name == "reason" && value.stringValue == title) }
            .map { name, value in Section(name: name, value: Self.text(of: value)) }
            .sorted(by: Self.precedes)
        if let result, !result.isEmpty {
            sections.append(Section(name: String(localized: "Result"), value: result))
        }
        self.sections = sections
    }

    var text: String {
        sections.map { section in section.name.map { $0 + "\n" + section.value } ?? section.value }
            .joined(separator: "\n\n")
    }

    private static func text(of value: JSONValue) -> String {
        value.stringValue ?? (try? JSONCoding.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Reason first, then single-line values, then multiline values; alphabetical within each group.
    private static func precedes(_ first: Section, _ second: Section) -> Bool {
        func rank(_ section: Section) -> Int {
            section.name == "reason" ? 0 : section.value.contains("\n") ? 2 : 1
        }
        let ranks = (rank(first), rank(second))
        return ranks.0 == ranks.1 ? (first.name ?? "") < (second.name ?? "") : ranks.0 < ranks.1
    }
}
