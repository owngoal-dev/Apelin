import Darwin
import Foundation

public enum InstructionsScope: Hashable, Sendable {
    case allChats
    case project(String)
}

public enum SavedInstructions: Equatable, Sendable {
    case none
    case text(String)
    case unreadable

    public var text: String? {
        if case let .text(text) = self {
            return text
        }
        return nil
    }
}

public enum CustomInstructionsError: Error, Equatable {
    case changed
    case tooLong
    case invalidContent
    case invalidProject
    case unsafeFile
}

/// Standing per-user custom instructions in `Instructions/global.md` and `Instructions/Projects/<projectID>.md`.
public struct CustomInstructionsStore: Sendable {
    public static let maximumCharacters = 20_000
    public static let maximumBytes = 128 * 1024
    /// Maximum saved body size, leaving one byte for the final LF.
    public static let maximumTextBytes = maximumBytes - 1
    public static let folderName = "Instructions"
    static let globalFile = "global.md"
    static let projectsFolder = "Projects"
    static let lockFile = ".lock"
    private static let fileExtension = ".md"
    private static let maximumManifestBytes = 1 << 20

    private let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var folder: URL {
        root.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public static func isProjectKey(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, first != "-", id.utf8.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    public func read(_ scope: InstructionsScope) -> SavedInstructions {
        guard let name = Self.fileName(scope) else { return .none }
        do {
            guard let base = try SafeFile.openDirectory(atPath: root.path) else { return .none }
            defer { close(base) }
            guard let instructions = try SafeFile.openSubdirectory(Self.folderName, in: base) else { return .none }
            defer { close(instructions) }
            guard case .project = scope else { return Self.readFile(name, in: instructions) }
            guard let projects = try SafeFile.openSubdirectory(Self.projectsFolder, in: instructions) else { return .none }
            defer { close(projects) }
            return Self.readFile(name, in: projects)
        } catch {
            return .unreadable
        }
    }

    public struct Loaded: Equatable, Sendable {
        public var text: String
        public var setAside: String?

        public init(text: String, setAside: String? = nil) {
            self.text = text
            self.setAside = setAside
        }
    }

    public func load(_ scope: InstructionsScope) throws -> Loaded {
        guard let name = Self.fileName(scope) else { throw CustomInstructionsError.invalidProject }
        return try locked(making: false) { instructions in
            guard let directory = try Self.directory(for: scope, in: instructions, making: false) else {
                return Loaded(text: "")
            }
            defer {
                if directory != instructions {
                    close(directory)
                }
            }
            switch Self.readFile(name, in: directory) {
            case .none: return Loaded(text: "")
            case let .text(text): return Loaded(text: text)
            case .unreadable:
                guard let aside = UnreadableFile.setAside(name, in: directory) else { throw CustomInstructionsError.unsafeFile }
                return Loaded(text: "", setAside: aside)
            }
        } ?? Loaded(text: "")
    }

    /// The normalized draft, with the same counts and validation for the
    /// editor and for `save`.
    public struct Draft {
        public let text: String
        public let characterCount: Int
        public let byteCount: Int

        public init(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            self.text = trimmed
            characterCount = trimmed.count
            byteCount = trimmed.utf8.count
        }

        public var validationError: CustomInstructionsError? {
            if text.utf8.contains(0) { return .invalidContent }
            if characterCount > CustomInstructionsStore.maximumCharacters || byteCount > CustomInstructionsStore.maximumTextBytes {
                return .tooLong
            }
            return nil
        }
    }

    public func save(_ text: String, for scope: InstructionsScope, replacing previous: String) throws {
        guard let name = Self.fileName(scope) else { throw CustomInstructionsError.invalidProject }
        let draft = Draft(text)
        if let error = draft.validationError { throw error }
        let text = draft.text
        let expected = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try locked(making: true) { instructions in
            guard let directory = try Self.directory(for: scope, in: instructions, making: true) else {
                throw CustomInstructionsError.unsafeFile
            }
            defer {
                if directory != instructions {
                    close(directory)
                }
            }
            let current = Self.readFile(name, in: directory)
            guard current != .unreadable, (current.text ?? "") == expected else { throw CustomInstructionsError.changed }
            if text.isEmpty {
                guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else { throw SafeFile.posixError() }
                guard fsync(directory) == 0 else { throw SafeFile.posixError() }
            } else {
                try SafeFile.writeAtomic(Data((text + "\n").utf8), named: name, in: directory, prefix: ".\(name)-", syncDirectory: true)
            }
        }
    }

    public func removeProject(_ id: String) throws {
        guard let name = Self.fileName(.project(id)) else { return }
        _ = try locked(making: false) { instructions in
            guard let projects = try SafeFile.openSubdirectory(Self.projectsFolder, in: instructions) else { return }
            defer { close(projects) }
            for entry in try SafeFile.entries(in: projects) where entry == name || entry.hasPrefix(name + ".unreadable-") {
                guard unlinkat(projects, entry, 0) == 0 || errno == ENOENT else { throw SafeFile.posixError() }
            }
        }
    }

    public func projectIDs() -> Set<String>? {
        do {
            guard let base = try SafeFile.openDirectory(atPath: root.path) else { return [] }
            defer { close(base) }
            guard let instructions = try SafeFile.openSubdirectory(Self.folderName, in: base) else { return [] }
            defer { close(instructions) }
            guard let projects = try SafeFile.openSubdirectory(Self.projectsFolder, in: instructions) else { return [] }
            defer { close(projects) }
            return try Set(SafeFile.entries(in: projects).compactMap(Self.projectID(ofEntry:)))
        } catch {
            return nil
        }
    }

    @discardableResult
    public func removeGoneProjects() -> [String] {
        guard let saved = projectIDs(), !saved.isEmpty, let listed = Self.listedProjectIDs(in: root) else { return [] }
        return saved.subtracting(listed).sorted().filter { (try? removeProject($0)) != nil }
    }

    private static func fileName(_ scope: InstructionsScope) -> String? {
        switch scope {
        case .allChats: globalFile
        case let .project(id): isProjectKey(id) ? id + fileExtension : nil
        }
    }

    private static func projectID(ofEntry entry: String) -> String? {
        guard let range = entry.range(of: fileExtension) else { return nil }
        let rest = entry[range.upperBound...]
        guard rest.isEmpty || rest.hasPrefix(".unreadable-") else { return nil }
        let id = String(entry[..<range.lowerBound])
        return isProjectKey(id) ? id : nil
    }

    private static func readFile(_ name: String, in directory: Int32) -> SavedInstructions {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .none : .unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (try? SafeFile.checkOwnedRegular(fd, maxBytes: Int64(maximumBytes))) != nil else {
            return .unreadable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes,
              let text = String(data: data, encoding: .utf8), !text.utf8.contains(0)
        else {
            return info.st_size == 0 ? .none : .unreadable
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maximumCharacters else { return .unreadable }
        return trimmed.isEmpty ? .none : .text(trimmed)
    }

    private static func directory(for scope: InstructionsScope, in instructions: Int32, making: Bool) throws -> Int32? {
        guard case .project = scope else { return instructions }
        do { return try SafeFile.openSubdirectory(projectsFolder, in: instructions, making: making) }
        catch is SafeFile.Failure { throw CustomInstructionsError.unsafeFile }
    }

    private func locked<T>(making: Bool, _ operation: (Int32) throws -> T) throws -> T? {
        do {
            guard let base = try SafeFile.openDirectory(atPath: root.path) else {
                guard !making else { throw CustomInstructionsError.unsafeFile }
                return nil
            }
            defer { close(base) }
            guard let instructions = try SafeFile.openSubdirectory(Self.folderName, in: base, making: making) else { return nil }
            defer { close(instructions) }
            return try SafeFile.withLock(in: instructions, named: Self.lockFile, checkMode: false, openFailureIsUnsafe: true) {
                try operation(instructions)
            }
        } catch is SafeFile.Failure {
            throw CustomInstructionsError.unsafeFile
        }
    }

    static func listedProjectIDs(in root: URL) -> Set<String>? {
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        guard let base = CanonicalPath.resolve(root.path),
              let canonical = CanonicalPath.resolve(projects.path), canonical == base + "/Projects"
        else { return nil }
        let directory = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        guard let entries = try? SafeFile.entries(in: directory) else { return nil }
        var ids: Set<String> = []
        for entry in entries where !entry.hasPrefix(".") {
            var info = stat()
            guard fstatat(directory, entry, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            guard let id = projectID(ofFolder: entry, in: directory) else { return nil }
            ids.insert(id)
        }
        return ids
    }

    private static func projectID(ofFolder folder: String, in projects: Int32) -> String? {
        let directory = openat(projects, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let fd = openat(directory, "apelin-project.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumManifestBytes else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: maximumManifestBytes + 1),
              let document = try? JSONCoding.decode(JSONValue.self, from: data)
        else { return nil }
        return document["projectID"]?.stringValue
    }
}
