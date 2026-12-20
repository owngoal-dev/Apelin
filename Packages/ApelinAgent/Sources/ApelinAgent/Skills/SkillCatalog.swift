import struct ApelinCore.SkillManifest
import enum ApelinCore.SkillPreferences
import enum ApelinProtocol.TokenEstimate
import Darwin
import Foundation
import KWWKAgent

struct SkillDocument: Sendable, Hashable {
    var name, description, body: String
    var isUserSkill = false
    var directory: String?
    var files: [String: String] = [:]
    var location: String?
    var filePath: String?
    var isEnabled = true

    var metadataOnly: SkillDocument {
        SkillDocument(
            name: name,
            description: description,
            body: "",
            isUserSkill: isUserSkill,
            directory: directory,
            files: [:],
            location: location,
            filePath: filePath,
            isEnabled: isEnabled,
        )
    }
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
    static let maximumPromptUserSkills = 20
    static let maximumPromptUserTokens: Double = 2500.0
    static let maximumPromptUserDescriptionLength = 160
    static let maximumVisitedDirectories = 4096

    static func load(userDirectory: URL, includeDisabled: Bool = false) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        let raw = SkillCatalogCache.shared.load(userDirectory: userDirectory, loadBodies: true) {
            buildCatalog(userDirectory: userDirectory, loadBodies: true)
        }
        return filter(raw, includeDisabled: includeDisabled)
    }

    static func loadMetadata(userDirectory: URL, includeDisabled: Bool = false) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        let raw = SkillCatalogCache.shared.load(userDirectory: userDirectory, loadBodies: false) {
            buildCatalog(userDirectory: userDirectory, loadBodies: false)
        }
        return filter(raw, includeDisabled: includeDisabled)
    }

    static func invalidate(userDirectory: URL) {
        SkillCatalogCache.shared.invalidate(userDirectory: userDirectory)
    }

    static func invalidateAll() {
        SkillCatalogCache.shared.invalidateAll()
    }

    /// Walks `root` once, honoring `.gitignore`/`.ignore`/`.fdignore` and matching kwwk's validation rules
    /// without trapping on empty frontmatter (`---\n---`) or creating temporary symlink mirrors.
    static func loadFolder(_ root: URL, loadBodies: Bool = true) -> (skills: [Skill], diagnostics: [SkillDiagnostic]) {
        let rootPath = root.path
        var info = stat()
        guard stat(rootPath, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return ([], [])
        }
        var visited: Set<DirectoryID> = [DirectoryID(dev: info.st_dev, ino: info.st_ino)]
        var remainingDirectories = maximumVisitedDirectories
        var seenNames: Set<String> = []
        var skills: [Skill] = []
        var diagnostics: [SkillDiagnostic] = []
        let ignore = SkillIgnoreMatcher()
        walkDirectory(
            rootPath,
            includeRootFiles: true,
            depth: 0,
            ignore: ignore,
            rootDir: rootPath,
            loadBodies: loadBodies,
            visited: &visited,
            remainingDirectories: &remainingDirectories,
            seenNames: &seenNames,
            skills: &skills,
            diagnostics: &diagnostics,
        )
        return (skills, diagnostics)
    }

    static func location(of path: String, in root: String) -> String? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let removed = file.lastPathComponent == "SKILL.md" ? file.deletingLastPathComponent() : file
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard removed.path.hasPrefix(prefix) else { return nil }
        return String(removed.path.dropFirst(prefix.count))
    }

    static func promptDescription(_ description: String, limit: Int = maximumPromptUserDescriptionLength) -> String {
        let singleLine = description
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        guard limit > 1 else { return "…" }
        let prefix = singleLine.prefix(limit - 1).trimmingCharacters(in: .whitespaces)
        return prefix + "…"
    }

    static func promptSection(_ skills: [SkillDocument]) -> String {
        guard !skills.isEmpty else { return "" }
        var items: [String] = []
        var includedUserSkills = 0
        var userTokens = 0.0
        var omittedUserSkills = 0
        var overflowed = false

        for skill in skills {
            if !skill.isUserSkill {
                items.append("<skill name=\"\(escape(skill.name))\">\(escape(skill.description))</skill>")
                continue
            }
            if overflowed {
                omittedUserSkills += 1
                continue
            }
            let summary = promptDescription(skill.description, limit: maximumPromptUserDescriptionLength)
            let line = "<skill name=\"\(escape(skill.name))\" source=\"user\">\(escape(summary))</skill>"
            let cost = TokenEstimate.tokens(in: line) + 0.25
            if includedUserSkills >= maximumPromptUserSkills || userTokens + cost > maximumPromptUserTokens {
                overflowed = true
                omittedUserSkills += 1
                continue
            }
            items.append(line)
            includedUserSkills += 1
            userTokens += cost
        }

        if omittedUserSkills > 0 {
            let noun = omittedUserSkills == 1 ? "skill is" : "skills are"
            items.append("<skills_overflow remaining=\"\(omittedUserSkills)\">\(omittedUserSkills) more user \(noun) available. Call apelin_skill_list with query to search them on demand before calling apelin_skill_read.</skills_overflow>")
        }

        return (["# Skills", "Skills hold detailed instructions for particular tasks. When a task matches a skill's description, call apelin_skill_read with its name before you start, and follow it.", "", "<available_skills>"] + items + ["</available_skills>"]).joined(separator: "\n")
    }

    // MARK: - Internal Scanning

    private static func buildCatalog(userDirectory: URL, loadBodies: Bool) -> SkillCatalogCache.RawCatalog {
        let userRoot = userDirectory.standardizedFileURL.path
        let dataRoot = userDirectory.standardizedFileURL.deletingLastPathComponent()
        let disabled = SkillPreferences.disabledNames(in: dataRoot)

        var skills = BuiltInSkills.all
        let builtInNames = Set(skills.map(\.name))
        let loaded = loadFolder(userDirectory, loadBodies: loadBodies)
        var diagnostics = loaded.diagnostics.map {
            SkillProblem(path: $0.path, location: location(of: $0.path, in: userRoot), message: $0.message)
        }
        for skill in loaded.skills where !skill.disableModelInvocation {
            // Built-in skill names cannot be shadowed by user files.
            guard !builtInNames.contains(skill.name) else {
                diagnostics.append(SkillProblem(
                    path: skill.path,
                    location: location(of: skill.path, in: userRoot),
                    message: "“\(skill.name)” is the name of a built-in skill. Rename this skill to use it.",
                ))
                continue
            }
            let file = URL(fileURLWithPath: skill.path).standardizedFileURL
            let folder = file.deletingLastPathComponent().path
            skills.append(SkillDocument(
                name: skill.name,
                description: skill.description,
                body: loadBodies ? skill.body : "",
                isUserSkill: true,
                directory: file.lastPathComponent == "SKILL.md" && folder != userRoot ? folder : nil,
                location: location(of: skill.path, in: userRoot),
                filePath: file.path,
                isEnabled: !disabled.contains(skill.name),
            ))
        }
        return SkillCatalogCache.RawCatalog(skills: skills, diagnostics: diagnostics)
    }

    private static func filter(
        _ raw: SkillCatalogCache.RawCatalog,
        includeDisabled: Bool,
    ) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        guard !includeDisabled else { return (raw.skills, raw.diagnostics) }
        return (raw.skills.filter { !$0.isUserSkill || $0.isEnabled }, raw.diagnostics)
    }

    private static func walkDirectory(
        _ dir: String,
        includeRootFiles: Bool,
        depth: Int,
        ignore: SkillIgnoreMatcher,
        rootDir: String,
        loadBodies: Bool,
        visited: inout Set<DirectoryID>,
        remainingDirectories: inout Int,
        seenNames: inout Set<String>,
        skills: inout [Skill],
        diagnostics: inout [SkillDiagnostic],
    ) {
        guard remainingDirectories > 0 else { return }
        remainingDirectories -= 1
        guard let entries = sortedDirectoryEntries(at: dir) else { return }
        SkillIgnoreMatcher.addIgnoreRules(into: ignore, dir: dir, rootDir: rootDir, existingEntries: entries)

        if entries.contains("SKILL.md") {
            let full = (dir as NSString).appendingPathComponent("SKILL.md")
            let rel = ignoreRelativePath(rootDir, dir) + "SKILL.md"
            if !ignore.ignores(rel) {
                let loaded = loadSkillFile(full, loadBody: loadBodies)
                if let skill = loaded.skill, seenNames.insert(skill.name).inserted {
                    skills.append(skill)
                }
                diagnostics.append(contentsOf: loaded.diagnostics)
                return
            }
        }

        for entry in entries {
            if !includeRootFiles, remainingDirectories <= 0 {
                return
            }
            if entry.hasPrefix(".") || entry == "node_modules" {
                continue
            }
            let full = (dir as NSString).appendingPathComponent(entry)
            var info = stat()
            guard stat(full, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            let isDir = kind == S_IFDIR

            let baseRel = ignoreRelativePath(rootDir, dir) + entry
            let ignorePath = isDir ? baseRel + "/" : baseRel
            if ignore.ignores(ignorePath) {
                continue
            }

            if isDir {
                guard depth + 1 <= SkillManifest.deepestWalk, remainingDirectories > 0 else { continue }
                let dirID = DirectoryID(dev: info.st_dev, ino: info.st_ino)
                guard visited.insert(dirID).inserted else { continue }
                defer { visited.remove(dirID) }
                walkDirectory(
                    full,
                    includeRootFiles: false,
                    depth: depth + 1,
                    ignore: ignore,
                    rootDir: rootDir,
                    loadBodies: loadBodies,
                    visited: &visited,
                    remainingDirectories: &remainingDirectories,
                    seenNames: &seenNames,
                    skills: &skills,
                    diagnostics: &diagnostics,
                )
            } else if includeRootFiles, kind == S_IFREG, entry.hasSuffix(".md") {
                let loaded = loadSkillFile(full, loadBody: loadBodies)
                if let skill = loaded.skill, seenNames.insert(skill.name).inserted {
                    skills.append(skill)
                }
                diagnostics.append(contentsOf: loaded.diagnostics)
            }
        }
    }

    private static func loadSkillFile(_ path: String, loadBody: Bool) -> (skill: Skill?, diagnostics: [SkillDiagnostic]) {
        let url = URL(fileURLWithPath: path)
        let manifest: SkillManifest
        if loadBody {
            guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
                return (nil, [SkillDiagnostic(code: .readFailed, message: "failed to read skill file", path: path)])
            }
            manifest = SkillManifest(raw)
        } else {
            guard let chunk = SkillManifest.readHeaderChunk(at: url, maxBytes: SkillManifest.defaultHeaderBytes) else {
                return (nil, [SkillDiagnostic(code: .readFailed, message: "failed to read skill file", path: path)])
            }
            if !chunk.reachedEOF, needsFullFrontmatterRead(chunk.text) {
                guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
                    return (nil, [SkillDiagnostic(code: .readFailed, message: "failed to read skill file", path: path)])
                }
                manifest = SkillManifest(raw)
            } else {
                manifest = SkillManifest(chunk.text)
            }
        }

        let parentDirName = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let description = manifest.description
        let name = manifest.name(inFolderNamed: parentDirName)
        var diagnostics: [SkillDiagnostic] = []
        for error in validateDescription(description) {
            diagnostics.append(SkillDiagnostic(code: .invalidMetadata, message: error, path: path))
        }
        for error in validateName(name, parentDirName: parentDirName) {
            diagnostics.append(SkillDiagnostic(code: .invalidMetadata, message: error, path: path))
        }

        guard let description else {
            return (nil, diagnostics)
        }

        let skill = Skill(
            name: name,
            description: description,
            path: path,
            body: loadBody ? manifest.body : "",
            disableModelInvocation: manifest.disablesModelInvocation,
        )
        return (skill, diagnostics)
    }

    private static func needsFullFrontmatterRead(_ text: String) -> Bool {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard normalized.hasPrefix("---") else { return false }
        return normalized.range(
            of: "\n---",
            range: normalized.index(normalized.startIndex, offsetBy: 3) ..< normalized.endIndex,
        ) == nil
    }

    private static func validateDescription(_ description: String?) -> [String] {
        guard let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ["description is required"]
        }
        if description.count > SkillManifest.maximumDescriptionLength {
            return ["description exceeds \(SkillManifest.maximumDescriptionLength) characters (\(description.count))"]
        }
        return []
    }

    private static func validateName(_ name: String, parentDirName: String) -> [String] {
        var errors: [String] = []
        if name != parentDirName {
            errors.append("name \"\(name)\" does not match parent directory \"\(parentDirName)\"")
        }
        if name.count > SkillManifest.maximumNameLength {
            errors.append("name exceeds \(SkillManifest.maximumNameLength) characters (\(name.count))")
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        if name.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            errors.append("name contains invalid characters (must be lowercase a-z, 0-9, hyphens only)")
        }
        if name.hasPrefix("-") || name.hasSuffix("-") {
            errors.append("name must not start or end with a hyphen")
        }
        if name.contains("--") {
            errors.append("name must not contain consecutive hyphens")
        }
        return errors
    }

    fileprivate static func sortedDirectoryEntries(at path: String) -> [String]? {
        guard let stream = opendir(path) else { return nil }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        names.sort()
        return names
    }

    fileprivate static func ignoreRelativePath(_ root: String, _ path: String) -> String {
        if path == root {
            return ""
        }
        let rootWithSlash = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(rootWithSlash) {
            return String(path.dropFirst(rootWithSlash.count)) + "/"
        }
        var trimmed = path
        if trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        return trimmed + "/"
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - Cache & Fingerprinting

private struct DirectoryID: Hashable, Sendable {
    var dev: dev_t
    var ino: ino_t
}

private struct FileStamp: Equatable, Sendable {
    var dev: dev_t
    var ino: ino_t
    var size: off_t
    var mtimeSec: Int
    var mtimeNsec: Int
    var ctimeSec: Int
    var ctimeNsec: Int

    init(_ info: stat) {
        dev = info.st_dev
        ino = info.st_ino
        size = info.st_size
        mtimeSec = info.st_mtimespec.tv_sec
        mtimeNsec = info.st_mtimespec.tv_nsec
        ctimeSec = info.st_ctimespec.tv_sec
        ctimeNsec = info.st_ctimespec.tv_nsec
    }
}

private struct StampEntry: Equatable, Sendable {
    var path: String
    var stamp: FileStamp
}

private struct SkillTreeFingerprint: Equatable, Sendable {
    var settings: FileStamp?
    var rootExists: Bool
    var entries: [StampEntry]

    static func capture(userDirectory: URL) -> SkillTreeFingerprint {
        let root = userDirectory.standardizedFileURL
        let settingsPath = root.deletingLastPathComponent().appendingPathComponent(SkillPreferences.fileName).path
        let settings = statRegularStamp(settingsPath)

        var rootInfo = stat()
        guard stat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else {
            return SkillTreeFingerprint(settings: settings, rootExists: false, entries: [])
        }

        var stamps: [StampEntry] = [StampEntry(path: "", stamp: FileStamp(rootInfo))]
        var visited: Set<DirectoryID> = [DirectoryID(dev: rootInfo.st_dev, ino: rootInfo.st_ino)]
        var remainingDirectories = SkillCatalog.maximumVisitedDirectories
        walk(
            dirPath: root.path,
            relative: "",
            depth: 0,
            ancestorHasIgnore: false,
            visited: &visited,
            remainingDirectories: &remainingDirectories,
            stamps: &stamps,
        )
        return SkillTreeFingerprint(settings: settings, rootExists: true, entries: stamps)
    }

    private static func walk(
        dirPath: String,
        relative: String,
        depth: Int,
        ancestorHasIgnore: Bool,
        visited: inout Set<DirectoryID>,
        remainingDirectories: inout Int,
        stamps: inout [StampEntry],
    ) {
        guard remainingDirectories > 0 else { return }
        remainingDirectories -= 1
        if depth > 0, !ancestorHasIgnore {
            var hasIgnore = false
            for ignoreName in SkillIgnoreMatcher.ignoreFileNames {
                if let stamp = statRegularStamp(dirPath + "/" + ignoreName) {
                    stamps.append(StampEntry(path: relative + ignoreName, stamp: stamp))
                    hasIgnore = true
                }
            }
            if !hasIgnore, let skillStamp = statRegularStamp(dirPath + "/SKILL.md") {
                stamps.append(StampEntry(path: relative + "SKILL.md", stamp: skillStamp))
                return
            }
        }

        guard let entries = SkillCatalog.sortedDirectoryEntries(at: dirPath) else { return }
        var hasIgnore = ancestorHasIgnore
        if depth == 0 || ancestorHasIgnore {
            for ignoreName in SkillIgnoreMatcher.ignoreFileNames where entries.contains(ignoreName) {
                if let stamp = statRegularStamp(dirPath + "/" + ignoreName) {
                    stamps.append(StampEntry(path: relative + ignoreName, stamp: stamp))
                    hasIgnore = true
                }
            }
        } else if SkillIgnoreMatcher.ignoreFileNames.contains(where: entries.contains) {
            hasIgnore = true
        }

        if entries.contains("SKILL.md"), let skillStamp = statRegularStamp(dirPath + "/SKILL.md") {
            stamps.append(StampEntry(path: relative + "SKILL.md", stamp: skillStamp))
            if !hasIgnore {
                return
            }
        }

        for entry in entries where !entry.hasPrefix(".") && entry != "node_modules" {
            if depth > 0, remainingDirectories <= 0 {
                return
            }
            let full = dirPath + "/" + entry
            var info = stat()
            guard stat(full, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR {
                guard remainingDirectories > 0 else { continue }
                let dirID = DirectoryID(dev: info.st_dev, ino: info.st_ino)
                guard visited.insert(dirID).inserted else { continue }
                stamps.append(StampEntry(path: relative + entry + "/", stamp: FileStamp(info)))
                if depth + 1 <= SkillManifest.deepestWalk {
                    walk(
                        dirPath: full,
                        relative: relative + entry + "/",
                        depth: depth + 1,
                        ancestorHasIgnore: hasIgnore,
                        visited: &visited,
                        remainingDirectories: &remainingDirectories,
                        stamps: &stamps,
                    )
                }
            } else if depth == 0, kind == S_IFREG, entry.hasSuffix(".md") {
                stamps.append(StampEntry(path: relative + entry, stamp: FileStamp(info)))
            }
        }
    }

    private static func statRegularStamp(_ path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return FileStamp(info)
    }
}

private final class SkillCatalogCache: @unchecked Sendable {
    struct RawCatalog: Sendable {
        var skills: [SkillDocument]
        var diagnostics: [SkillProblem]
    }

    private struct Entry: Sendable {
        var fingerprint: SkillTreeFingerprint
        var metadata: RawCatalog?
        var full: RawCatalog?
    }

    static let shared = SkillCatalogCache()
    private static let maximumEntries = 16

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    func load(userDirectory: URL, loadBodies: Bool, build: () -> RawCatalog) -> RawCatalog {
        let key = userDirectory.standardizedFileURL.path
        let fingerprint = SkillTreeFingerprint.capture(userDirectory: userDirectory)

        if let cached = cachedCatalog(forKey: key, fingerprint: fingerprint, loadBodies: loadBodies) {
            return cached
        }

        let built = build()
        store(built, forKey: key, fingerprint: fingerprint, loadBodies: loadBodies)
        return built
    }

    func invalidate(userDirectory: URL) {
        let key = userDirectory.standardizedFileURL.path
        lock.withLock {
            entries.removeValue(forKey: key)
            order.removeAll { $0 == key }
        }
    }

    func invalidateAll() {
        lock.withLock {
            entries.removeAll()
            order.removeAll()
        }
    }

    private func cachedCatalog(forKey key: String, fingerprint: SkillTreeFingerprint, loadBodies: Bool) -> RawCatalog? {
        lock.withLock {
            guard var entry = entries[key], entry.fingerprint == fingerprint else { return nil }
            if loadBodies {
                return entry.full
            }
            if let metadata = entry.metadata {
                return metadata
            }
            if let full = entry.full {
                let derived = RawCatalog(
                    skills: full.skills.map { $0.isUserSkill ? $0.metadataOnly : $0 },
                    diagnostics: full.diagnostics,
                )
                entry.metadata = derived
                entries[key] = entry
                return derived
            }
            return nil
        }
    }

    private func store(_ catalog: RawCatalog, forKey key: String, fingerprint: SkillTreeFingerprint, loadBodies: Bool) {
        lock.withLock {
            if var existing = entries[key], existing.fingerprint == fingerprint {
                if loadBodies {
                    existing.full = catalog
                } else {
                    existing.metadata = catalog
                }
                entries[key] = existing
                return
            }
            if entries[key] == nil {
                if order.count >= Self.maximumEntries {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
                order.append(key)
            }
            entries[key] = Entry(
                fingerprint: fingerprint,
                metadata: loadBodies ? nil : catalog,
                full: loadBodies ? catalog : nil,
            )
        }
    }
}

// MARK: - Ignore Matcher (gitignore / .ignore / .fdignore parity with kwwk)

private final class SkillIgnoreMatcher {
    static let ignoreFileNames = [".gitignore", ".ignore", ".fdignore"]

    private struct Rule {
        let regex: NSRegularExpression
        let negated: Bool
        let dirOnly: Bool
        let scope: String
    }

    private var rules: [Rule] = []

    func add(_ patterns: [String], scope: String = "") {
        for raw in patterns {
            var pattern = raw
            var negated = false
            if pattern.hasPrefix("!") {
                negated = true
                pattern.removeFirst()
            }
            var dirOnly = false
            if pattern.hasSuffix("/") {
                dirOnly = true
                pattern.removeLast()
            }
            guard !pattern.isEmpty, let regex = Self.compile(pattern) else { continue }
            rules.append(Rule(regex: regex, negated: negated, dirOnly: dirOnly, scope: scope))
        }
    }

    func ignores(_ relPath: String) -> Bool {
        guard !rules.isEmpty else { return false }
        let isDir = relPath.hasSuffix("/")
        let path = isDir ? String(relPath.dropLast()) : relPath
        var matched = false
        for rule in rules {
            if !rule.scope.isEmpty, !path.hasPrefix(rule.scope) {
                continue
            }
            let target: String
            if rule.dirOnly {
                if isDir {
                    target = path
                } else if let slash = path.lastIndex(of: "/") {
                    target = String(path[..<slash])
                } else {
                    continue
                }
            } else {
                target = path
            }
            let ns = target as NSString
            if rule.regex.firstMatch(in: target, range: NSRange(location: 0, length: ns.length)) != nil {
                matched = !rule.negated
            }
        }
        return matched
    }

    static func addIgnoreRules(into matcher: SkillIgnoreMatcher, dir: String, rootDir: String, existingEntries: [String]) {
        let present = ignoreFileNames.filter(existingEntries.contains)
        guard !present.isEmpty else { return }
        let prefix = SkillCatalog.ignoreRelativePath(rootDir, dir)
        for name in present {
            let path = (dir as NSString).appendingPathComponent(name)
            guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let normalized = raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let patterns = normalized
                .split(separator: "\n", omittingEmptySubsequences: false)
                .compactMap { prefixIgnorePattern(String($0), prefix: prefix) }
            matcher.add(patterns, scope: prefix)
        }
    }

    private static func prefixIgnorePattern(_ line: String, prefix: String) -> String? {
        var pattern = line.trimmingCharacters(in: .whitespaces)
        if pattern.isEmpty || pattern.hasPrefix("#") {
            return nil
        }
        if pattern.hasPrefix("\\#") {
            pattern.removeFirst()
        }
        var negated = false
        if pattern.hasPrefix("!") {
            negated = true
            pattern.removeFirst()
        } else if pattern.hasPrefix("\\!") {
            pattern.removeFirst()
        }
        if pattern.hasPrefix("/") {
            pattern.removeFirst()
        }
        pattern = prefix + pattern
        return negated ? "!" + pattern : pattern
    }

    private static func compile(_ pattern: String) -> NSRegularExpression? {
        var p = pattern
        let anchored = p.hasPrefix("/")
        if anchored {
            p.removeFirst()
        }
        let hasInnerSlash = p.contains("/")

        var regex = ""
        let chars = Array(p)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "*":
                if i + 1 < chars.count, chars[i + 1] == "*" {
                    if i + 2 < chars.count, chars[i + 2] == "/" {
                        regex += "(?:.*/)?"
                        i += 3
                    } else {
                        regex += ".*"
                        i += 2
                    }
                    continue
                }
                regex += "[^/]*"
                i += 1
            case "?":
                regex += "[^/]"
                i += 1
            case "[":
                if let (cls, next) = bracketClass(chars, from: i) {
                    regex += cls
                    i = next
                } else {
                    regex += "\\["
                    i += 1
                }
            case "\\" where i + 1 < chars.count:
                regex += NSRegularExpression.escapedPattern(for: String(chars[i + 1]))
                i += 2
            default:
                regex += NSRegularExpression.escapedPattern(for: String(c))
                i += 1
            }
        }

        let prefix = anchored || hasInnerSlash ? "^" : "^(?:.*/)?"
        return try? NSRegularExpression(pattern: prefix + regex + "(?:/.*)?$")
    }

    private static func bracketClass(_ chars: [Character], from start: Int) -> (String, Int)? {
        var i = start + 1
        var negated = false
        if i < chars.count, chars[i] == "!" || chars[i] == "^" {
            negated = true
            i += 1
        }
        var body = ""
        var first = true
        while i < chars.count {
            let c = chars[i]
            if c == "]", !first {
                guard !body.isEmpty else { return nil }
                return ((negated ? "[^/" : "[") + body + "]", i + 1)
            }
            first = false
            switch c {
            case "\\":
                if i + 1 < chars.count {
                    body += "\\" + String(chars[i + 1])
                    i += 2
                    continue
                }
                body += "\\\\"
            case "-":
                body += "-"
            case "[", "]", "^", "&", "~":
                body += "\\" + String(c)
            case "/":
                return nil
            default:
                body += NSRegularExpression.escapedPattern(for: String(c))
            }
            i += 1
        }
        return nil
    }
}
