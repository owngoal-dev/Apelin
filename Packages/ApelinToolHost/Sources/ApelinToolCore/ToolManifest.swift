import Darwin
import Foundation

/// Canonicalises paths via `realpath(3)` before component comparisons; rejects embedded NUL first.
public enum CanonicalPath {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case embeddedNUL, unresolvable(String, Int32)

        public var description: String {
            switch self {
            case .embeddedNUL: "the path contains a NUL byte"
            case let .unresolvable(path, code): "\(path): \(String(cString: strerror(code)))"
            }
        }
    }

    public static func resolve(_ path: String) throws -> String {
        guard !path.utf8.contains(0) else { throw Failure.embeddedNUL }
        guard let resolved = realpath(path, nil) else { throw Failure.unresolvable(path, errno) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func isInside(_ path: String, root: String) -> Bool {
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
        let rootParts = root.split(separator: "/", omittingEmptySubsequences: true)
        return pathParts.count >= rootParts.count && zip(pathParts, rootParts).allSatisfy(==)
    }

    public static func isPlainRelative(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

public enum ToolRisk: String, Codable, Hashable, Sendable { case readOnly, writeProject, system }

public struct ToolDescriptor: Codable, Hashable, Sendable {
    public var name, description: String
    public var parameters: JSONValue
    /// Only the extension's own claim: no caller may skip an approval because of it.
    public var risk: ToolRisk
    public var timeoutSeconds: Double?

    public init(name: String, description: String, parameters: JSONValue, risk: ToolRisk, timeoutSeconds: Double? = nil) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.risk = risk
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct ToolManifest: Codable, Hashable, Sendable {
    public static let schemaVersion = 1

    public var schemaVersion: Int
    public var id, name, version, license, executable: String
    public var licenseFiles: [String]?
    public var protocolVersions: [Int]
    public var tools: [ToolDescriptor]

    public init(
        id: String, name: String, version: String, license: String, licenseFiles: [String]? = nil,
        executable: String, protocolVersions: [Int] = ToolProtocol.supportedVersions, tools: [ToolDescriptor],
    ) {
        schemaVersion = Self.schemaVersion
        self.id = id
        self.name = name
        self.version = version
        self.license = license
        self.licenseFiles = licenseFiles
        self.executable = executable
        self.protocolVersions = protocolVersions
        self.tools = tools
    }

    public func tool(named name: String) -> ToolDescriptor? {
        tools.first { $0.name == name }
    }
}

public struct ValidatedToolManifest: Hashable, Sendable {
    public let manifest: ToolManifest
    public let installRoot, executablePath: String
    public let licensePaths: [String]
}

public struct ToolManifestPolicy: Hashable, Sendable {
    public var requiredOwner: uid_t
    public var maxManifestBytes, maxTools: Int

    public init(requiredOwner: uid_t = 0, maxManifestBytes: Int = 256 * 1024, maxTools: Int = 64) {
        self.requiredOwner = requiredOwner
        self.maxManifestBytes = maxManifestBytes
        self.maxTools = maxTools
    }
}

public struct ToolManifestError: Error, Hashable, CustomStringConvertible {
    public var id, reason: String
    public var description: String {
        "\(id): \(reason)"
    }

    public init(id: String, reason: String) {
        self.id = id
        self.reason = reason
    }
}

public enum ToolManifestValidator {
    public static let relativeDirectory = "usr/share/apelin/agent-tools"

    public static func discover(installRoot: String, policy: ToolManifestPolicy = .init()) -> [Result<ValidatedToolManifest, ToolManifestError>] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: join(installRoot, relativeDirectory)) else { return [] }
        return names.filter { !$0.hasPrefix(".") }.sorted().map { name in
            Result { try validate(installRoot: installRoot, id: name, policy: policy) }
                .mapError { $0 as? ToolManifestError ?? ToolManifestError(id: name, reason: "\($0)") }
        }
    }

    public static func validate(installRoot: String, id: String, policy: ToolManifestPolicy = .init()) throws -> ValidatedToolManifest {
        let fail: (String) -> ToolManifestError = { ToolManifestError(id: id, reason: $0) }
        func step<T>(_ prefix: String, _ body: () throws -> T) throws -> T {
            do { return try body() } catch { throw fail("\(prefix): \(error)") }
        }
        guard isValidID(id) else { throw fail("not a valid extension id") }
        let root = try step("the install root cannot be resolved") { try CanonicalPath.resolve(installRoot) }
        let directory = try canonical(join(root, relativeDirectory, id), inside: root, fail)
        try checkOwnership(directory, policy: policy, directory: true, fail)
        let manifestPath = try canonical(join(directory, "manifest.json"), inside: directory, fail)
        try checkOwnership(manifestPath, policy: policy, directory: false, fail)

        let data = try step("manifest.json") {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: manifestPath))
            defer { try? handle.close() }
            return try handle.read(upToCount: policy.maxManifestBytes + 1) ?? Data()
        }
        guard data.count <= policy.maxManifestBytes else { throw fail("manifest.json is larger than \(policy.maxManifestBytes) bytes") }
        let manifest = try step("manifest.json does not parse") { try JSONDecoder().decode(ToolManifest.self, from: data) }
        try checkFields(manifest, id: id, policy: policy, fail)

        guard CanonicalPath.isPlainRelative(manifest.executable) else { throw fail("executable must be a plain path relative to the install root") }
        let executable = try canonical(join(root, manifest.executable), inside: root, fail)
        try checkOwnership(executable, policy: policy, directory: false, executable: true, fail)

        let licenses: [String] = try (manifest.licenseFiles ?? []).map { file in
            guard CanonicalPath.isPlainRelative(file) else { throw fail("license file \(file) must be relative to the manifest") }
            let path = try canonical(join(directory, file), inside: directory, fail)
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw fail("license file \(file) is not a file") }
            return path
        }
        return ValidatedToolManifest(manifest: manifest, installRoot: root, executablePath: executable, licensePaths: licenses)
    }

    public static func recheckExecutable(_ validated: ValidatedToolManifest, policy: ToolManifestPolicy = .init()) throws {
        let fail: (String) -> ToolManifestError = { ToolManifestError(id: validated.manifest.id, reason: $0) }
        let current = try canonical(join(validated.installRoot, validated.manifest.executable), inside: validated.installRoot, fail)
        guard current == validated.executablePath else { throw fail("the executable now resolves elsewhere") }
        try checkOwnership(current, policy: policy, directory: false, executable: true, fail)
    }

    public static func isValidID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        let alnum: (UInt8) -> Bool = { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }
        guard (3 ... 128).contains(bytes.count), let first = bytes.first, alnum(first) else { return false }
        return bytes.allSatisfy { alnum($0) || $0 == 0x2E || $0 == 0x2D } && !id.contains("..")
    }

    public static func isValidToolName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1 ... 64).contains(bytes.count), let first = bytes.first else { return false }
        let letter: (UInt8) -> Bool = { ($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x7A }
        return (letter(first) || first == 0x5F) && bytes.allSatisfy { letter($0) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2D }
    }

    private static func checkFields(_ manifest: ToolManifest, id: String, policy: ToolManifestPolicy, _ fail: (String) -> ToolManifestError) throws {
        guard manifest.schemaVersion == ToolManifest.schemaVersion else { throw fail("unknown schemaVersion \(manifest.schemaVersion)") }
        guard manifest.id == id else { throw fail("manifest id \(manifest.id) does not match its directory") }
        guard !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw fail("name is empty") }
        guard manifest.version.range(of: #"^[0-9A-Za-z.+~:-]{1,64}$"#, options: .regularExpression) != nil else { throw fail("version is not a package version") }
        guard !manifest.license.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw fail("license is empty") }
        guard manifest.protocolVersions.contains(where: ToolProtocol.supportedVersions.contains) else {
            throw fail("supports protocol versions \(manifest.protocolVersions), but this host supports only \(ToolProtocol.supportedVersions)")
        }
        guard !manifest.tools.isEmpty, manifest.tools.count <= policy.maxTools else { throw fail("must declare between 1 and \(policy.maxTools) tools") }
        var seen = Set<String>()
        for tool in manifest.tools {
            guard isValidToolName(tool.name) else { throw fail("tool name \(tool.name) is not valid") }
            guard seen.insert(tool.name).inserted else { throw fail("tool \(tool.name) is declared twice") }
            guard !tool.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw fail("tool \(tool.name) has no description") }
            guard tool.parameters["type"] == "object" else { throw fail("tool \(tool.name): parameters must be an object schema") }
            guard tool.timeoutSeconds.map({ $0 > 0 }) ?? true else { throw fail("tool \(tool.name): timeoutSeconds must be positive") }
        }
    }

    private static func canonical(_ path: String, inside root: String, _ fail: (String) -> ToolManifestError) throws -> String {
        let resolved: String
        do { resolved = try CanonicalPath.resolve(path) } catch { throw fail("\(error)") }
        guard CanonicalPath.isInside(resolved, root: root) else { throw fail("\(path) resolves outside \(root)") }
        return resolved
    }

    private static func checkOwnership(_ path: String, policy: ToolManifestPolicy, directory: Bool, executable: Bool = false, _ fail: (String) -> ToolManifestError) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw fail("\(path): \(String(cString: strerror(errno)))") }
        guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else { throw fail("\(path) is not a \(directory ? "directory" : "regular file")") }
        guard info.st_uid == policy.requiredOwner else { throw fail("\(path) is owned by uid \(info.st_uid), not \(policy.requiredOwner)") }
        guard info.st_mode & (S_IWGRP | S_IWOTH) == 0 else { throw fail("\(path) is writable by group or others") }
        guard !executable || info.st_mode & S_IXUSR != 0 else { throw fail("\(path) is not executable by its owner") }
    }

    private static func join(_ parts: String...) -> String {
        parts.dropFirst().reduce(parts[0]) { $0.hasSuffix("/") ? $0 + $1 : $0 + "/" + $1 }
    }
}
