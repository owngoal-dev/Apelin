import Foundation

/// Reads `AGENTS.md`, else `CLAUDE.md`, from a canonical project root without following links outside it.
public enum ProjectInstructionsFile {
    public static let names = ["AGENTS.md", "CLAUDE.md"]
    public static let maximumBytes = 16 * 1024
    public static let truncationNote = "\n… (truncated)"

    public static func read(projectRoot root: String) -> (file: String, text: String)? {
        for file in names {
            guard let path = CanonicalPath.resolve(root + "/" + file),
                  CanonicalPath.isCanonical(path, inside: root),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let handle = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: maximumBytes + 1)) ?? Data()
            var text = String(decoding: data.prefix(maximumBytes), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if data.count > maximumBytes {
                text += truncationNote
            }
            return (file, text)
        }
        return nil
    }
}
