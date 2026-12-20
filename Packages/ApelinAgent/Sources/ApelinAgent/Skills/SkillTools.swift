import struct ApelinCore.SkillFolder
import struct ApelinCore.SkillManifest
import ApelinProtocol
import Darwin
import Foundation
import KWWKAgent
import KWWKAI

/// `apelin_skill_list`, `apelin_skill_read`, `apelin_skill_save`, and `apelin_skill_remove`.
struct SkillTools {
    static let maximumNameLength = SkillManifest.maximumNameLength
    static let maximumDescriptionLength = SkillManifest.maximumDescriptionLength
    static let defaultListLimit = 30
    static let maximumListLimit = 100
    static let maximumListDescriptionLength = 240
    static let maximumListProblems = 20

    let directory: URL

    struct Listing: Encodable {
        struct Skill: Encodable {
            var name: String
            var description: String
            var source: String
            var location: String?
        }

        struct Problem: Encodable {
            var location: String?
            var message: String
        }

        var total: Int
        var returned: Int
        var offset: Int
        var hasMore: Bool
        var skills: [Skill]
        var problems: [Problem]
        var omittedProblems: Int?
    }

    struct Saved: Encodable {
        var name: String
        var location: String
        var replaced: Bool
        var note = "Every conversation lists it from its next message; apelin_skill_read reads it."
    }

    struct Removed: Encodable {
        var name: String
        var location: String
    }

    func list(_ arguments: KWWKAI.JSONValue = .object([:])) throws -> Listing {
        let catalog = SkillCatalog.loadMetadata(userDirectory: directory)
        var filtered = catalog.skills

        if let source = arguments.argNonEmptyString("source") {
            switch source {
            case "all": break
            case "built_in": filtered = filtered.filter { !$0.isUserSkill }
            case "user": filtered = filtered.filter(\.isUserSkill)
            default: throw ToolArgumentError("source must be all, built_in, or user.")
            }
        }

        if let query = arguments.argNonEmptyString("query") {
            let terms = query
                .split(whereSeparator: \.isWhitespace)
                .map { $0.lowercased() }
            if !terms.isEmpty {
                filtered = filtered.filter { skill in
                    let haystack = (skill.name + "\n" + skill.description).lowercased()
                    return terms.allSatisfy(haystack.contains)
                }
            }
        }

        let limit = min(Self.maximumListLimit, max(1, arguments.argInt("limit") ?? Self.defaultListLimit))
        let offset = max(0, arguments.argInt("offset") ?? 0)
        let total = filtered.count
        let page = offset < total ? Array(filtered[offset ..< min(total, offset + limit)]) : []
        let hasMore = offset + page.count < total

        let problems = catalog.diagnostics.prefix(Self.maximumListProblems).map {
            Listing.Problem(location: $0.location, message: $0.message)
        }
        let omittedCount = catalog.diagnostics.count - problems.count

        return Listing(
            total: total,
            returned: page.count,
            offset: offset,
            hasMore: hasMore,
            skills: page.map { skill in
                Listing.Skill(
                    name: skill.name,
                    description: SkillCatalog.promptDescription(skill.description, limit: Self.maximumListDescriptionLength),
                    source: skill.isUserSkill ? "user" : "built_in",
                    location: skill.location,
                )
            },
            problems: problems,
            omittedProblems: omittedCount > 0 ? omittedCount : nil,
        )
    }

    func change(saving arguments: KWWKAI.JSONValue) throws -> SkillChangeApproval {
        let name = try arguments.requireString("name").trimmingCharacters(in: .whitespaces)
        if let problem = Self.nameProblem(name) {
            throw ToolArgumentError("The skill's name \(problem).")
        }
        guard !BuiltInSkills.all.contains(where: { $0.name == name }) else {
            throw ToolArgumentError("\(name) is a built-in skill's name; choose another.")
        }
        let description = try arguments.requireString("description").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, !description.contains(where: \.isNewline), !description.contains("\0"),
              description.count <= Self.maximumDescriptionLength
        else {
            throw ToolArgumentError("The description is one line of 1 to \(Self.maximumDescriptionLength) characters saying when to use the skill.")
        }
        let instructions = try arguments.requireString("instructions").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instructions.isEmpty, !instructions.contains("\0"), instructions.utf8.count <= SkillReader.maxBodyBytes else {
            throw ToolArgumentError("The instructions are 1 to \(SkillReader.maxBodyBytes) bytes of text.")
        }
        let occupied = Self.exists(directory.appendingPathComponent(name, isDirectory: true))
        if Self.exists(directory.appendingPathComponent(name + ".md")) {
            throw ToolArgumentError("\(name).md at the top of the skills folder is a skill of that name; remove it with apelin_skill_remove first, or choose another name.")
        }
        if occupied, arguments.argBool("replace") != true {
            throw ToolArgumentError("The skills folder already holds \(name); pass replace: true to replace it, or choose another name.")
        }
        return SkillChangeApproval(action: "save", name: name, location: name, replacing: occupied, text: "---\nname: \(name)\ndescription: \(description)\n---\n\n\(instructions)\n")
    }

    func change(removing arguments: KWWKAI.JSONValue) throws -> SkillChangeApproval {
        let name = try arguments.requireString("name").trimmingCharacters(in: .whitespaces)
        let skills = SkillCatalog.loadMetadata(userDirectory: directory, includeDisabled: true).skills
        guard let skill = skills.first(where: { $0.name == name }) else {
            throw ToolArgumentError("No skill is named \(name); apelin_skill_list names them.")
        }
        guard skill.isUserSkill, let location = skill.location else {
            throw ToolArgumentError("\(name) is built into Apelin and cannot be removed.")
        }
        return SkillChangeApproval(action: "remove", name: name, location: location, replacing: false, text: nil)
    }

    func save(_ change: SkillChangeApproval) throws -> Saved {
        guard change.action == "save", let text = change.text else { throw ToolDeniedError(message: "not a skill to save") }
        do {
            try SkillFolder(root: directory).write(text, named: change.location, replacing: change.replacing) { staged in
                let loaded = SkillCatalog.loadFolder(staged.deletingLastPathComponent(), loadBodies: false)
                if let diagnostic = loaded.diagnostics.first {
                    throw ToolArgumentError("The skill would not be offered: \(diagnostic.message).")
                }
                guard loaded.skills.contains(where: { $0.name == change.name }) else {
                    throw ToolArgumentError("The skill would not be offered as \(change.name).")
                }
            }
        } catch SkillFolder.Failure.exists {
            throw ToolArgumentError("The skills folder already holds \(change.name); pass replace: true to replace it.")
        }
        SkillCatalog.invalidate(userDirectory: directory)
        return Saved(name: change.name, location: change.location, replaced: change.replacing)
    }

    func remove(_ change: SkillChangeApproval) throws -> Removed {
        guard change.action == "remove" else { throw ToolDeniedError(message: "not a skill to remove") }
        try SkillFolder(root: directory).remove(change.location)
        SkillCatalog.invalidate(userDirectory: directory)
        return Removed(name: change.name, location: change.location)
    }

    static func nameProblem(_ name: String) -> String? {
        switch SkillManifest.nameProblem(name) {
        case .length?: "is 1 to \(maximumNameLength) characters"
        case .characters?: "takes lowercase letters, digits and hyphens only"
        case .hyphens?: "neither starts nor ends with a hyphen, nor has two in a row"
        case nil: nil
        }
    }

    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
}

struct SkillReader {
    static let maxBodyBytes = 64 * 1024
    static let maxFileBytes = 256 * 1024
    static let maxListedFiles = 100
    private static let maximumInlineMissingList = 25

    let userDirectory: URL

    func read(_ arguments: KWWKAI.JSONValue) throws -> String {
        let asked = try arguments.requireString("name")
        let skills = SkillCatalog.loadMetadata(userDirectory: userDirectory).skills
        let name = skills.contains { $0.name == asked } ? asked : BuiltInSkills.legacyNames[asked] ?? asked
        guard let skill = skills.first(where: { $0.name == name }) else {
            if skills.count > Self.maximumInlineMissingList {
                throw ToolArgumentError("No skill named \(name). Call apelin_skill_list with query to find available skills.")
            }
            throw ToolArgumentError("No skill named \(name). Skills: \(skills.map(\.name).joined(separator: ", ")).")
        }
        if let file = arguments.argNonEmptyString("file") {
            if let contents = skill.files[file] {
                return Self.bounded(Data(contents.utf8), Self.maxFileBytes)
            }
            guard let directory = skill.directory else {
                let files = skill.files.keys.sorted()
                throw ToolArgumentError(files.isEmpty
                    ? "\(name) has no files; leave file out to read its instructions."
                    : "\(name) has no file \(file). Its files: \(files.joined(separator: ", ")).")
            }
            return try readFile(file, in: directory)
        }
        let bodyText: String = if skill.isUserSkill, skill.body.isEmpty, let filePath = skill.filePath {
            try Self.readBody(at: filePath)
        } else {
            skill.body
        }
        var text = Self.bounded(Data(bodyText.utf8), Self.maxBodyBytes)
        let files = skill.files.keys.sorted() + (skill.directory.map(Self.files(in:)) ?? [])
        if !files.isEmpty {
            text += "\n\nFiles in this skill's folder (apelin_skill_read with file): " + files.joined(separator: ", ")
        }
        return text
    }

    private static func readBody(at filePath: String) throws -> String {
        let url = URL(fileURLWithPath: filePath)
        var info = stat()
        guard stat(filePath, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ToolArgumentError("Could not read skill file.")
        }
        if info.st_size > Int64(maxBodyBytes + 65536),
           let chunk = SkillManifest.readHeaderChunk(at: url, maxBytes: maxBodyBytes + 65536)
        {
            let body = SkillManifest(chunk.text).body
            if body.utf8.count > maxBodyBytes {
                return body
            }
        }
        do {
            let raw = try String(contentsOf: url, encoding: .utf8)
            return SkillManifest(raw).body
        } catch {
            throw ToolArgumentError("Could not read skill file.")
        }
    }

    private func readFile(_ relative: String, in directory: String) throws -> String {
        let root = try ScopedRoot(URL(fileURLWithPath: directory, isDirectory: true))
        let path = try root.resolveExisting(relative)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular, let handle = FileHandle(forReadingAtPath: path) else {
            throw ToolArgumentError("\(relative) is not a file.")
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maxFileBytes + 1) ?? Data()
        guard !data.prefix(8192).contains(0) else { throw ToolArgumentError("\(relative) is not a text file.") }
        return Self.bounded(data, Self.maxFileBytes)
    }

    static func bounded(_ data: Data, _ limit: Int) -> String {
        guard data.count > limit else { return String(decoding: data, as: UTF8.self) }
        return String(decoding: data.prefix(limit), as: UTF8.self) + "\n… (truncated)"
    }

    static func files(in directory: String) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: directory) else { return [] }
        var files: [String] = []
        while let relative = walker.nextObject() as? String {
            let name = (relative as NSString).lastPathComponent
            if name.hasPrefix(".") {
                if walker.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                    walker.skipDescendants()
                }
                continue
            }
            guard walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular, relative != "SKILL.md" else { continue }
            files.append(relative)
            if files.count == maxListedFiles {
                break
            }
        }
        return files.sorted()
    }
}

extension SkillCatalog {
    static func listing(
        userDirectory: URL,
        includeBodies: Bool = true,
        includeDisabled: Bool = true,
        named filterName: String? = nil,
    ) -> AgentSkillListResponse {
        let catalog = (includeBodies && filterName == nil)
            ? load(userDirectory: userDirectory, includeDisabled: includeDisabled)
            : loadMetadata(userDirectory: userDirectory, includeDisabled: includeDisabled)
        let matched = if let filterName {
            catalog.skills.filter { $0.name == filterName }
        } else {
            catalog.skills
        }
        return AgentSkillListResponse(
            skills: matched.map { skill in
                let resolvedBody: String = if includeBodies {
                    if !skill.body.isEmpty || skill.filePath == nil {
                        SkillReader.bounded(Data(skill.body.utf8), SkillReader.maxBodyBytes)
                    } else if let path = skill.filePath, let raw = try? String(contentsOfFile: path, encoding: .utf8) {
                        SkillReader.bounded(Data(SkillManifest(raw).body.utf8), SkillReader.maxBodyBytes)
                    } else {
                        ""
                    }
                } else {
                    ""
                }
                return AgentSkill(
                    name: skill.name,
                    description: skill.description,
                    source: skill.isUserSkill ? .user : .builtIn,
                    body: resolvedBody,
                    files: includeBodies ? (skill.files.keys.sorted() + (skill.directory.map(SkillReader.files(in:)) ?? [])) : [],
                    location: skill.location,
                    isEnabled: skill.isEnabled,
                )
            },
            problems: filterName == nil
                ? catalog.diagnostics.map { AgentSkillProblem(location: $0.location, message: $0.message) }
                : [],
        )
    }
}
