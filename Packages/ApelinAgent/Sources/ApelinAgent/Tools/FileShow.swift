import struct ApelinProtocol.AgentAttachment
import enum ApelinProtocol.AgentToolName
import Foundation
import KWWKAgent
import KWWKAI
import UniformTypeIdentifiers

/// `file_show` attachment snapshot encoding, MIME detection, and `Attachments/` persistence.
enum FileShow {
    static let maximumFiles = 8
    private static let detailsKey = "shown"

    static func attachments(of tool: String, result: AgentToolResult, isError: Bool) -> [AgentAttachment] {
        guard tool == AgentToolName.fileShow.rawValue, !isError else { return [] }
        return copies(in: result.details)
    }

    static func copies(in details: JSONValue?) -> [AgentAttachment] {
        guard case let .object(details)? = details, case let .array(items)? = details[detailsKey] else { return [] }
        return items.compactMap { item in
            guard case let .object(f) = item, case let .string(path)? = f["path"],
                  case let .string(name)? = f["name"], case let .string(mimeType)? = f["mimeType"] else { return nil }
            return AgentAttachment(path: path, name: name, mimeType: mimeType)
        }
    }

    static func details(_ copies: [AgentAttachment]) -> JSONValue {
        .object([detailsKey: .array(copies.map { .object(["path": .string($0.path), "name": .string($0.name), "mimeType": .string($0.mimeType)]) })])
    }

    static func result(_ copies: [AgentAttachment], paths: [String]) -> AgentToolResult {
        AgentToolResult(
            content: [.text(TextContent(text: "Shown to the user in this conversation: \(paths.joined(separator: ", "))."))],
            details: details(copies),
        )
    }

    static func mimeType(of name: String, data: Data) -> String {
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        if let mimeType = type?.preferredMIMEType {
            return mimeType
        }
        return (type?.conforms(to: .text) == true || !data.prefix(8192).contains(0)) ? "text/plain" : "application/octet-stream"
    }

    static func saveAttachment(_ data: Data, name: String, mimeType: String? = nil, in root: ScopedRoot) throws -> AgentAttachment {
        let trimmedName = String(name.prefix(255))
        let path = "Attachments/" + UUID().uuidString.lowercased()
        try root.resolveForWrite(path).commit(data, exclusive: true)
        return AgentAttachment(path: path, name: trimmedName, mimeType: mimeType ?? Self.mimeType(of: trimmedName, data: data))
    }

    static func removeAttachments(_ copies: [AgentAttachment], in root: ScopedRoot) {
        for copy in copies {
            unlink((root.path as NSString).appendingPathComponent(copy.path))
        }
    }
}

extension ProjectFileTools {
    func show(_ arguments: JSONValue) throws -> AgentToolResult {
        guard let paths = arguments.argStrings("paths"), !paths.isEmpty else {
            throw ToolArgumentError("paths must be a non-empty list of project-relative paths")
        }
        guard paths.count <= FileShow.maximumFiles else {
            throw ToolArgumentError("paths names \(paths.count) files; show at most \(FileShow.maximumFiles) at a time")
        }
        let limit = AgentSession.maximumAttachmentBytes
        var files: [String] = []
        for path in paths {
            let real = try root.resolveExisting(path)
            var info = stat()
            guard lstat(real, &info) == 0 else { throw PathPolicyError.notFound(path) }
            switch info.st_mode & S_IFMT {
            case S_IFREG: break
            case S_IFDIR: throw ToolArgumentError("\(path) is a folder: show the files in it")
            default: throw PathPolicyError.notAFile(path)
            }
            guard Int(info.st_size) <= limit else {
                throw ToolArgumentError("\(path) is \(info.st_size) bytes; a file shown is at most \(limit >> 20) MB")
            }
            if !files.contains(real) {
                files.append(real)
            }
        }
        var copies: [AgentAttachment] = []
        do {
            for file in files {
                let data = try readData(file, limit: limit)
                try copies.append(FileShow.saveAttachment(data, name: (file as NSString).lastPathComponent, in: root))
            }
        } catch {
            FileShow.removeAttachments(copies, in: root)
            throw error
        }
        return FileShow.result(copies, paths: files.map(root.relative))
    }
}
