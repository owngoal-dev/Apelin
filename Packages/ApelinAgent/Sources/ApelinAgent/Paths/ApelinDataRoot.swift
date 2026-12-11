import Foundation

/// `~/Documents/wiki.qaq.apelin` and the subdirectories `apelin-agent` uses inside it.
struct ApelinDataRoot: Sendable, Hashable {
    static let bundleIdentifier = "wiki.qaq.apelin"
    static var current: ApelinDataRoot {
        ApelinDataRoot(home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
    }

    let url: URL

    init(home: URL) {
        url = home.appendingPathComponent("Documents", isDirectory: true).appendingPathComponent(Self.bundleIdentifier, isDirectory: true)
    }

    var home: URL {
        url.deletingLastPathComponent().deletingLastPathComponent()
    }

    var projects: URL {
        url.appendingPathComponent("Projects", isDirectory: true)
    }

    var sessions: URL {
        url.appendingPathComponent("sessions", isDirectory: true)
    }

    var skills: URL {
        url.appendingPathComponent("skills", isDirectory: true)
    }

    var agentJournals: URL {
        url.appendingPathComponent("Journal", isDirectory: true).appendingPathComponent("Agent", isDirectory: true)
    }

    var temporary: URL {
        url.appendingPathComponent("Temporary")
    }

    func project(named name: ProjectName) -> URL {
        projects.appendingPathComponent(name.rawValue, isDirectory: true)
    }

    func workspace(for name: ProjectName, temporaryID: String?) -> URL {
        temporaryID.map { temporary.appendingPathComponent($0) } ?? project(named: name)
    }
}

/// Safe single path component under `Projects/` (rejects `/`, NUL, leading `.`, empty, >255 bytes).
struct ProjectName: Sendable, Hashable, Codable, CustomStringConvertible {
    let rawValue: String

    init(_ rawValue: String) throws {
        guard !rawValue.isEmpty, !rawValue.contains("/"), !rawValue.contains("\0"), !rawValue.hasPrefix("."), rawValue.utf8.count <= 255 else {
            throw PathPolicyError.invalidProjectName(rawValue)
        }
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var description: String {
        rawValue
    }
}

/// Project identity bound to a session (`apelin-project.json` id + folder name).
struct ProjectIdentity: Sendable, Hashable, Codable {
    static let temporaryIDPrefix = "temporary:"
    var id: String
    var name: ProjectName
    var isTemporary: Bool {
        id.hasPrefix(Self.temporaryIDPrefix)
    }
}
