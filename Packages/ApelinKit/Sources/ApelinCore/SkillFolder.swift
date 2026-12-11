import Foundation

/// Manages `~/Documents/wiki.qaq.apelin/skills` (standalone for harness compilation).
public struct SkillFolder {
    public static let maximumBytes = 32 << 20
    public static let maximumEntries = 2000

    public enum Failure: Error, Equatable {
        case notASkill, exists(String), tooLarge, invalidLocation, emptyFrontmatter
    }

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func location(for source: URL) throws -> String {
        if Self.isType(source, .typeDirectory) {
            guard Self.isType(source.appendingPathComponent("SKILL.md"), .typeRegular) else { throw Failure.notASkill }
            return try Self.checked(source.lastPathComponent)
        }
        let stem = source.deletingPathExtension().lastPathComponent
        guard source.pathExtension.lowercased() == "md", stem.lowercased() != "skill" else { throw Failure.notASkill }
        return try Self.checked(stem)
    }

    @discardableResult
    public func add(_ source: URL, replacing: Bool) throws -> String {
        let location = try location(for: source)
        try withStaging { staging in
            if Self.isType(source, .typeDirectory) {
                var budget = (entries: Self.maximumEntries, bytes: Self.maximumBytes)
                try Self.copyContents(of: source, into: staging, budget: &budget)
            } else {
                guard Self.size(of: source) <= Self.maximumBytes else { throw Failure.tooLarge }
                try FileManager.default.copyItem(at: source, to: staging.appendingPathComponent("SKILL.md"))
            }
            guard !SkillManifest.stopsKwwkLoader(fileAt: staging.appendingPathComponent("SKILL.md")) else {
                throw Failure.emptyFrontmatter
            }
            try place(staging, at: location, replacing: replacing)
        }
        return location
    }

    @discardableResult
    public func write(_ text: String, named name: String, replacing: Bool, check: (URL) throws -> Void = { _ in }) throws -> String {
        let location = try Self.checked(name)
        guard text.utf8.count <= Self.maximumBytes else { throw Failure.tooLarge }
        try withStaging { staging in
            let folder = staging.appendingPathComponent(location, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(text.utf8).write(to: folder.appendingPathComponent("SKILL.md"), options: .withoutOverwriting)
            try check(folder)
            try place(folder, at: location, replacing: replacing)
        }
        return location
    }

    private func withStaging(_ body: (URL) throws -> Void) throws {
        let manager = FileManager.default
        try? manager.createDirectory(at: root, withIntermediateDirectories: false)
        let staging = root.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        try body(staging)
    }

    private func place(_ staged: URL, at location: String, replacing: Bool) throws {
        let manager = FileManager.default
        let destination = root.appendingPathComponent(location, isDirectory: true)
        var old: URL?
        if Self.attributes(destination) != nil {
            guard replacing else { throw Failure.exists(location) }
            let backup = root.appendingPathComponent(".removing-\(UUID().uuidString)", isDirectory: true)
            try manager.moveItem(at: destination, to: backup)
            old = backup
        }
        defer {
            if let old {
                try? manager.removeItem(at: old)
            }
        }
        try manager.moveItem(at: staged, to: destination)
    }

    public func remove(_ location: String) throws {
        let parts = location.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ (try? Self.checked($0)) != nil }) else { throw Failure.invalidLocation }
        let target = parts.reduce(root) { $0.appendingPathComponent($1) }
        let folder = root.resolvingSymlinksInPath().path
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard parent == folder || parent.hasPrefix(folder + "/"), Self.attributes(target) != nil else { throw Failure.invalidLocation }
        try FileManager.default.removeItem(at: target)
    }

    private static func copyContents(of source: URL, into destination: URL, budget: inout (entries: Int, bytes: Int)) throws {
        let manager = FileManager.default
        for name in try manager.contentsOfDirectory(atPath: source.path).sorted() where !name.hasPrefix(".") {
            let from = source.appendingPathComponent(name), to = destination.appendingPathComponent(name)
            budget.entries -= 1
            guard budget.entries >= 0 else { throw Failure.tooLarge }
            if isType(from, .typeDirectory) {
                try manager.createDirectory(at: to, withIntermediateDirectories: false)
                try copyContents(of: from, into: to, budget: &budget)
            } else if isType(from, .typeRegular) {
                budget.bytes -= size(of: from)
                guard budget.bytes >= 0 else { throw Failure.tooLarge }
                try manager.copyItem(at: from, to: to)
            }
        }
    }

    private static func checked(_ name: String) throws -> String {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else { throw Failure.invalidLocation }
        return name
    }

    private static func attributes(_ url: URL) -> [FileAttributeKey: Any]? {
        try? FileManager.default.attributesOfItem(atPath: url.path)
    }

    private static func isType(_ url: URL, _ type: FileAttributeType) -> Bool {
        attributes(url)?[.type] as? FileAttributeType == type
    }

    private static func size(of url: URL) -> Int {
        (attributes(url)?[.size] as? NSNumber)?.intValue ?? 0
    }
}
