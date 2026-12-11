import ApelinCore
import ApelinProtocol
import Foundation

/// Summary of the newest tool call shown under a running activity header.
struct ToolCallBanner: Hashable {
    var reason: String
    var file: String?
    var change: LineChange?

    struct LineChange: Hashable {
        let added: Int
        let removed: Int
    }

    static let fileTools: Set<AgentToolName> = [.fileWrite, .fileCreate, .fileEdit]
}

extension ToolCallBanner {
    init(tool: String, arguments: String?, title: String) {
        let values = arguments.flatMap { try? JSONCoding.decode(JSONValue.self, from: Data($0.utf8)) }
        let reason = values?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = values?["path"]?.stringValue ?? ""
        let isFileTool = AgentToolName.canonical(tool).map(Self.fileTools.contains) ?? false
        self.init(
            reason: reason.isEmpty ? title : reason,
            file: isFileTool && !path.isEmpty ? (path as NSString).lastPathComponent : nil,
        )
    }

    /// Parses trailing `(+a -b)` counts from the first line of a file-tool result.
    static func lineChange(in output: String) -> LineChange? {
        let firstLine = output.prefix { $0 != "\n" }
        guard firstLine.hasSuffix(")"), let open = firstLine.lastIndex(of: "(") else { return nil }
        let figures = firstLine[firstLine.index(after: open) ..< firstLine.index(before: firstLine.endIndex)]
            .components(separatedBy: ", ").last?.split(separator: " ") ?? []
        guard figures.count == 2, figures[0].hasPrefix("+"), figures[1].hasPrefix("-"),
              let added = Int(figures[0].dropFirst()), let removed = Int(figures[1].dropFirst()) else { return nil }
        return LineChange(added: added, removed: removed)
    }
}
