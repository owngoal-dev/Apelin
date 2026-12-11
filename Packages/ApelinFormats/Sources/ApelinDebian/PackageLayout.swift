import Foundation

public enum PackageFormatError: Error, Sendable, Hashable, CustomStringConvertible {
    case invalidPath(String)
    case invalidControl(String)
    case invalidEntry(String)
    case notDebianPackage(String)
    case tooLarge(String)
    case archive(String)
    case system(errno: Int32, String)

    public var description: String {
        switch self {
        case let .invalidPath(detail): "invalid path: \(detail)"
        case let .invalidControl(detail): "invalid control file: \(detail)"
        case let .invalidEntry(detail): "invalid package entry: \(detail)"
        case let .notDebianPackage(detail): "not a Debian package: \(detail)"
        case let .tooLarge(detail): "too large: \(detail)"
        case let .archive(detail): "archive error: \(detail)"
        case let .system(code, detail): "\(detail): \(String(cString: strerror(code)))"
        }
    }
}

public enum PackagePath {
    /// Tar member path without leading `./`, `.` components, leading `/`, `..`, NUL, or newline.
    /// From Irisin (MIT, OwnGoal Studio): `PreparedPackage.relativePath`.
    public static func relative(_ original: String) throws -> String {
        guard original.utf8.first != 0x2F, !carriesForbiddenByte(original) else {
            throw PackageFormatError.invalidPath(original.debugDescription)
        }
        let components = original.utf8.split(separator: 0x2F).filter { !$0.elementsEqual(".".utf8) }
        guard !components.contains(where: { $0.elementsEqual("..".utf8) }) else {
            throw PackageFormatError.invalidPath(original.debugDescription)
        }
        return components.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/")
    }

    public static func components(ofAbsolute path: String) throws -> [String] {
        guard path.utf8.first == 0x2F, !carriesForbiddenByte(path) else {
            throw PackageFormatError.invalidPath(path.debugDescription)
        }
        if path == "/" {
            return []
        }
        let components = path.utf8.dropFirst().split(separator: 0x2F, omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }) else {
            throw PackageFormatError.invalidPath(path.debugDescription)
        }
        return components.map { String(decoding: $0, as: UTF8.self) }
    }

    public static func isValidComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2F) && !carriesForbiddenByte(name)
    }

    private static func carriesForbiddenByte(_ text: String) -> Bool {
        text.utf8.contains(0) || text.utf8.contains(0x0A)
    }
}

public enum BootstrapFlavor: String, Sendable, Hashable, CaseIterable, Codable {
    case rootless
    case roothide
}

/// Package path layout for a bootstrap flavor (mirrors `Scripts/package-deb.sh`).
/// `/var/jb` is the rootless `.deb` format prefix, never a runtime install root.
public struct PackageLayout: Sendable, Hashable {
    public let flavor: BootstrapFlavor

    public init(flavor: BootstrapFlavor) {
        self.flavor = flavor
    }

    public static let rootless = PackageLayout(flavor: .rootless)
    public static let roothide = PackageLayout(flavor: .roothide)

    public var installPrefix: String {
        flavor == .rootless ? "/var/jb" : ""
    }

    public var architecture: String {
        flavor == .rootless ? "iphoneos-arm64" : "iphoneos-arm64e"
    }

    public var rootfsPrefix: String {
        flavor == .rootless ? "" : "/rootfs"
    }

    public func packagePath(for logicalPath: String) throws -> String {
        let components = try PackagePath.components(ofAbsolute: logicalPath)
        if components.starts(with: ["var", "jb"]) || components.first == "rootfs" {
            throw PackageFormatError.invalidPath("\(logicalPath) already carries a bootstrap prefix")
        }
        return components.isEmpty ? (installPrefix.isEmpty ? "/" : installPrefix) : installPrefix + "/" + components.joined(separator: "/")
    }

    public func tweakLibrary(named name: String) throws -> String {
        try packagePath(for: "/Library/MobileSubstrate/DynamicLibraries/" + component(name, suffix: ".dylib"))
    }

    public func tweakFilter(named name: String) throws -> String {
        try packagePath(for: "/Library/MobileSubstrate/DynamicLibraries/" + component(name, suffix: ".plist"))
    }

    public func substitutingPlaceholders(in text: String) -> String {
        text.replacingOccurrences(of: "@PREFIX@", with: installPrefix)
            .replacingOccurrences(of: "@ROOTFS@", with: rootfsPrefix)
    }

    private func component(_ name: String, suffix: String) throws -> String {
        let full = name.hasSuffix(suffix) ? name : name + suffix
        guard PackagePath.isValidComponent(name), full != suffix else {
            throw PackageFormatError.invalidPath(name.debugDescription)
        }
        return full
    }
}
