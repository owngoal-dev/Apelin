import struct ApelinCore.SkillManifest
import Foundation
import KWWKAgent

struct SkillDocument: Sendable, Hashable {
    var name, description, body: String
    var isUserSkill = false
    var directory: String?
    var files: [String: String] = [:]
    var location: String?
}

struct SkillProblem: Sendable, Hashable, CustomStringConvertible {
    var path: String
    var location: String?
    var message: String

    var description: String {
        "\(path): \(message)"
    }
}

/// Combines built-in skills with user skills from `~/Documents/wiki.qaq.apelin/skills`.
/// Only name and description appear in the system prompt; bodies are read on demand via `apelin_skill_read`.
enum SkillCatalog {
    static func load(userDirectory: URL) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        var skills = BuiltInSkills.all
        var names = Set(skills.map(\.name))
        let loaded = loadFolder(userDirectory)
        let userRoot = userDirectory.standardizedFileURL.path
        var diagnostics = loaded.diagnostics.map { SkillProblem(path: $0.path, location: location(of: $0.path, in: userRoot), message: $0.message) }
        for skill in loaded.skills where !skill.disableModelInvocation {
            // Built-in skill names cannot be shadowed by user files.
            guard names.insert(skill.name).inserted else {
                diagnostics.append(SkillProblem(path: skill.path, location: location(of: skill.path, in: userRoot), message: "“\(skill.name)” is the name of a built-in skill. Rename this skill to use it."))
                continue
            }
            let file = URL(fileURLWithPath: skill.path).standardizedFileURL
            let folder = file.deletingLastPathComponent().path
            skills.append(SkillDocument(name: skill.name, description: skill.description, body: skill.body, isUserSkill: true, directory: file.lastPathComponent == "SKILL.md" && folder != userRoot ? folder : nil, location: location(of: skill.path, in: userRoot)))
        }
        return (skills, diagnostics)
    }

    /// Runs kwwk's `Skills.load` while shielding it from empty-frontmatter files (`SkillManifest.filesStoppingKwwk`)
    /// that trap kwwk's parser: mirrors the tree via symlinks with empty placeholders, then rewrites paths back.
    static func loadFolder(_ root: URL) -> (skills: [Skill], diagnostics: [SkillDiagnostic]) {
        let stoppers = Set(SkillManifest.filesStoppingKwwk(in: root))
        guard !stoppers.isEmpty else { return Skills.load(directories: [root.path], useIndex: false) }
        let manager = FileManager.default
        let scratch = root.appendingPathComponent(".check-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent(root.lastPathComponent, isDirectory: true)
        let folders = Set(stoppers.flatMap { place -> [String] in
            let parts = place.split(separator: "/").dropLast()
            return parts.indices.map { parts[...$0].joined(separator: "/") }
        })
        do {
            try manager.createDirectory(at: copy, withIntermediateDirectories: true)
            try link(root, into: copy, relative: "", emptied: stoppers, made: folders)
        } catch {
            return ([], stoppers.sorted().map { SkillDiagnostic(code: .invalidMetadata, message: "description is required", path: root.appendingPathComponent($0).path) })
        }
        let loaded = Skills.load(directories: [copy.path], useIndex: false)
        let own: (String) -> String = { $0.hasPrefix(copy.path + "/") ? root.path + $0.dropFirst(copy.path.count) : $0 }
        return (loaded.skills.map { var s = $0; s.path = own(s.path); return s }, loaded.diagnostics.map { var d = $0; d.path = own(d.path); return d })
    }

    private static func link(_ source: URL, into copy: URL, relative: String, emptied: Set<String>, made: Set<String>) throws {
        let manager = FileManager.default
        for entry in try manager.contentsOfDirectory(atPath: source.path) {
            guard !relative.isEmpty || !entry.hasPrefix(".check-") else { continue }
            let place = relative + entry
            let target = copy.appendingPathComponent(entry)
            if emptied.contains(place) {
                try Data().write(to: target, options: .withoutOverwriting)
            } else if made.contains(place) {
                try manager.createDirectory(at: target, withIntermediateDirectories: false)
                try link(source.appendingPathComponent(entry), into: target, relative: place + "/", emptied: emptied, made: made)
            } else {
                try manager.createSymbolicLink(at: target, withDestinationURL: source.appendingPathComponent(entry))
            }
        }
    }

    static func location(of path: String, in root: String) -> String? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let removed = file.lastPathComponent == "SKILL.md" ? file.deletingLastPathComponent() : file
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard removed.path.hasPrefix(prefix) else { return nil }
        return String(removed.path.dropFirst(prefix.count))
    }

    static func promptSection(_ skills: [SkillDocument]) -> String {
        guard !skills.isEmpty else { return "" }
        let items = skills.map { "<skill name=\"\(escape($0.name))\"\($0.isUserSkill ? " source=\"user\"" : "")>\(escape($0.description))</skill>" }
        return (["# Skills", "Skills hold detailed instructions for particular tasks. When a task matches a skill's description, call apelin_skill_read with its name before you start, and follow it.", "", "<available_skills>"] + items + ["</available_skills>"]).joined(separator: "\n")
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
