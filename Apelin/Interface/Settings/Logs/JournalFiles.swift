import Foundation

struct JournalFile: Hashable, Sendable {
    let url: URL
    let started: Date?
    let size: Int
    var sessionID: String?
    var modified: Date?

    var name: String {
        url.lastPathComponent
    }

    var previous: URL? {
        guard let sessionID else { return nil }
        let url = url.deletingLastPathComponent().appendingPathComponent(sessionID + ".old.log")
        return JournalFiles.isRegularFile(url) ? url : nil
    }

    var shareName: String {
        sessionID.map { "apelin-agent-\($0).log" } ?? "apelin-" + name.dropFirst(4)
    }
}

enum JournalFiles {
    static func list(in directory: URL) -> [JournalFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("Dog_") && $0.hasSuffix(".log") }.compactMap { name -> JournalFile? in
            let url = directory.appendingPathComponent(name)
            guard let metadata = regularFile(at: url) else { return nil }
            return JournalFile(url: url, started: started(fromName: name), size: Int(metadata.st_size))
        }.sorted { a, b in
            switch (a.started, b.started) {
            case let (first?, second?) where first != second: first > second
            case (_?, nil): true
            case (nil, _?): false
            default: a.name > b.name
            }
        }
    }

    static func conversations(in directory: URL) -> [JournalFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> JournalFile? in
            guard name.hasSuffix(".log") else { return nil }
            let session = String(name.dropLast(4))
            guard UUID(uuidString: session) != nil else { return nil }
            let url = directory.appendingPathComponent(name)
            guard let metadata = regularFile(at: url) else { return nil }
            let modified = metadata.st_mtimespec
            return JournalFile(
                url: url, started: nil, size: Int(metadata.st_size), sessionID: session,
                modified: Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9),
            )
        }.sorted { a, b in
            a.modified != b.modified ? (a.modified ?? .distantPast) > (b.modified ?? .distantPast) : a.name > b.name
        }
    }

    static func started(fromName name: String) -> Date? {
        guard name.count == 36, name.hasPrefix("Dog_"), name.hasSuffix(".log") else { return nil }
        return formatter.date(from: String(name.dropFirst(4).prefix(19)))
    }

    static func removeConversation(_ session: String, in directory: URL) {
        guard UUID(uuidString: session) != nil else { return }
        // Unlink directly so symlinks are removed, never followed.
        for name in [session + ".log", session + ".old.log"] {
            unlink(directory.appendingPathComponent(name).path)
        }
    }

    static func isRegularFile(_ url: URL) -> Bool {
        regularFile(at: url) != nil
    }

    private static func regularFile(at url: URL) -> stat? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        return metadata
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter
    }()
}
