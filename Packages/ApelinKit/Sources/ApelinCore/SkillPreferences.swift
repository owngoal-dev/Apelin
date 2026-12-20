import Darwin
import Foundation

/// Stores per-user skill enablement outside `skills/` (`<dataRoot>/skill-settings.json`) so kwwk never scans it.
public enum SkillPreferences {
    public static let fileName = "skill-settings.json"
    private static let lockFileName = ".skill-settings.lock"
    private static let maximumFileBytes = 262_144
    private static let processLock = NSLock()

    public struct State: Codable, Equatable, Sendable {
        public var disabledUserSkills: [String]

        public init(disabledUserSkills: [String] = []) {
            self.disabledUserSkills = SkillPreferences.normalized(disabledUserSkills)
        }
    }

    public static func fileURL(in dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent(fileName)
    }

    /// Reads `<dataRoot>/skill-settings.json`, returning an empty state only when the directory or file does not exist (`ENOENT`).
    public static func loadState(in dataRoot: URL) throws -> State {
        guard let directory = try SafeFile.openDirectory(atPath: dataRoot.path, missingIsNil: true) else {
            return State()
        }
        defer { close(directory) }
        return try readState(in: directory)
    }

    public static func disabledNames(in dataRoot: URL) -> Set<String> {
        do {
            return try Set(loadState(in: dataRoot).disabledUserSkills)
        } catch {
            return []
        }
    }

    public static func isDisabled(_ name: String, in dataRoot: URL) -> Bool {
        disabledNames(in: dataRoot).contains(name)
    }

    public static func setEnabled(_ enabled: Bool, name: String, in dataRoot: URL) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try update(in: dataRoot) { disabled in
            if enabled {
                disabled.remove(trimmed)
            } else {
                disabled.insert(trimmed)
            }
        }
    }

    public static func setAllEnabled(_ enabled: Bool, names: [String], in dataRoot: URL) throws {
        let targets = normalized(names)
        guard !targets.isEmpty else { return }
        try update(in: dataRoot) { disabled in
            if enabled {
                disabled.subtract(targets)
            } else {
                disabled.formUnion(targets)
            }
        }
    }

    private static func update(in dataRoot: URL, _ mutate: (inout Set<String>) -> Void) throws {
        try processLock.withLock {
            let directory: Int32
            if let opened = try SafeFile.openDirectory(atPath: dataRoot.path, missingIsNil: true) {
                directory = opened
            } else {
                try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
                guard let opened = try SafeFile.openDirectory(atPath: dataRoot.path, missingIsNil: false) else {
                    throw SafeFile.Failure.unsafe
                }
                directory = opened
            }
            defer { close(directory) }
            try SafeFile.withLock(in: directory, named: lockFileName, checkMode: false, openFailureIsUnsafe: true) {
                var disabled = try Set(readState(in: directory).disabledUserSkills)
                mutate(&disabled)
                let state = State(disabledUserSkills: Array(disabled))
                let data = try JSONCoding.encoder(pretty: true).encode(state)
                guard data.count <= maximumFileBytes else { throw SafeFile.Failure.unsafe }
                try SafeFile.writeAtomic(
                    data,
                    named: fileName,
                    in: directory,
                    prefix: ".skill-settings-",
                    mode: 0o600,
                    syncDirectory: true,
                )
            }
        }
    }

    private static func readState(in directory: Int32) throws -> State {
        let fd = openat(directory, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT {
                return State()
            }
            throw SafeFile.posixError()
        }
        defer { close(fd) }
        try SafeFile.checkOwnedRegular(fd, checkMode: false, maxBytes: Int64(maximumFileBytes))
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maximumFileBytes + 1) ?? Data()
        guard data.count <= maximumFileBytes else { throw SafeFile.Failure.unsafe }
        let decoded = try JSONCoding.decode(State.self, from: data)
        return State(disabledUserSkills: decoded.disabledUserSkills)
    }

    private static func normalized(_ names: [String]) -> [String] {
        Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }).sorted()
    }
}
