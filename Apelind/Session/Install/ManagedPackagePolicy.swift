import ApelinProtocol
import Foundation

struct InstalledPackage: Equatable, Sendable {
    var packageID: String
    var version: String
    var status: String
    var essential: Bool
    var priority: String?

    var isInstalled: Bool {
        status.hasSuffix(" installed")
    }
}

protocol InstalledPackageSource: Sendable {
    func installedPackages() throws -> [String: InstalledPackage]
}

struct DpkgStatusDatabase: InstalledPackageSource {
    let path: String

    init(installRoot: String) {
        path = bootstrapPath("/var/lib/dpkg/status", installRoot: installRoot)
    }

    func installedPackages() throws -> [String: InstalledPackage] {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ApelinError(.unavailable, "The list of installed packages could not be read. Try again.")
        }
        return Self.parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) -> [String: InstalledPackage] {
        var result: [String: InstalledPackage] = [:]
        for stanza in text.components(separatedBy: "\n\n") {
            let fields = DebControlPeek.parseFields(stanza)
            guard let package = fields["package"], !package.isEmpty else { continue }
            let entry = InstalledPackage(
                packageID: package,
                version: fields["version"] ?? "",
                status: fields["status"] ?? "",
                essential: fields["essential"]?.lowercased() == "yes",
                priority: fields["priority"]?.lowercased(),
            )
            if let existing = result[package], existing.isInstalled, !entry.isInstalled {
                continue
            }
            result[package] = entry
        }
        return result
    }
}

/// Enforces protected system package exclusions and managed install/removal ownership rules.
enum ManagedPackagePolicy {
    static let reservedPrefixes = ["wiki.qaq.apelin", "wiki.qaq.irisin", "gsc.", "cy+"]

    static let reservedIDs: Set<String> = [
        "apt", "apt-key", "apt7", "apt7-key", "apt7-lib", "apt1.4", "libapt", "libapt-pkg", "libapt-pkg6.0",
        "dpkg", "dpkg-dev", "base", "bash", "coreutils", "coreutils-bin", "dash", "debianutils", "diffutils",
        "findutils", "grep", "gzip", "sed", "tar", "xz-utils", "zsh", "sudo", "openssh", "openssh-server",
        "openssh-client", "launchctl", "uikittools", "ldid", "libroothide", "roothide", "rootless-compat",
        "procursus-keyring", "libiosexec1", "libxcrypt1", "libintl8", "libncursesw6", "ncurses-term",
        "firmware", "essential", "system-cmds", "shell-cmds", "file-cmds", "text-cmds", "darwintools", "profile.d",
        "libssl3", "ca-certificates", "sileo", "org.coolstar.sileo", "zebra", "xyz.willy.zebra",
        "ellekit", "com.opa334.dopamine", "com.opa334.dopamine-roothide", "com.roothide.bootstrap",
        "mobilesubstrate", "com.saurik.substrate.safemode", "libhooker", "org.coolstar.libhooker",
        "trustcache", "jbctl", "libjailbreak", "nathanlr", "palera1n", "bootstrap", "libkrw0", "libkernrw0",
        "xinamine", "serotonin",
    ]

    static let toolchainPrefix = "wiki.qaq.apelin.toolchain."

    static func isReserved(_ packageID: String, installed: InstalledPackage?, origin: InstallationRecord.Origin) -> Bool {
        let id = packageID.lowercased()
        if origin == .environment {
            return !(id.hasPrefix(toolchainPrefix) && id.count > toolchainPrefix.count)
        }
        if reservedIDs.contains(id) || reservedPrefixes.contains(where: { id.hasPrefix($0) }) {
            return true
        }
        return installed.map { $0.essential || $0.priority == "required" || $0.priority == "important" } ?? false
    }

    static func isValidPackageID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard (2 ... 256).contains(bytes.count), let first = bytes.first, isLowerAlnum(first) else { return false }
        return bytes.allSatisfy { isLowerAlnum($0) || $0 == 43 || $0 == 45 || $0 == 46 }
    }

    private static func isLowerAlnum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (97 ... 122).contains(byte)
    }

    static func checkInstall(
        packageID: String,
        origin: InstallationRecord.Origin = .build,
        installed: [String: InstalledPackage],
        records: [InstallationRecord],
    ) throws {
        guard isValidPackageID(packageID) else { throw ApelinError(.badRequest, "\(packageID) is not a valid package ID") }
        let current = installed[packageID]
        guard !isReserved(packageID, installed: current, origin: origin) else {
            throw ApelinError(
                .denied,
                origin == .environment
                    ? "a toolchain package is \(toolchainPrefix)<id>, not \(packageID)"
                    : "\(packageID) is a protected system package, so a project cannot install it.",
            )
        }
        guard let current, current.isInstalled else { return }
        let ours = records.contains { $0.packageID == packageID && $0.status == .installed && $0.version == current.version }
        guard ours else {
            throw ApelinError(.conflict, "\(packageID) \(current.version) is already installed from another source. Remove it with your preferred package manager, then try again.")
        }
    }

    static func checkRemoval(_ record: InstallationRecord?, installed: [String: InstalledPackage], records: [InstallationRecord]) throws {
        guard let record else {
            throw ApelinError(.notFound, "Apelin did not install this package. Remove it with your preferred package manager.")
        }
        guard record.status == .installed, record.receipt?.isInstalled == true else {
            throw ApelinError(.denied, "This package is not installed, or it is still being installed or removed.")
        }
        let current = installed[record.packageID]
        guard !isReserved(record.packageID, installed: current, origin: record.origin) else {
            throw ApelinError(
                .denied,
                record.origin == .environment
                    ? "\(record.packageID) is not a toolchain package, so the environment cannot remove it."
                    : "\(record.packageID) is a protected system package, so Apelin cannot remove it.",
            )
        }
        guard let current, current.isInstalled else { throw ApelinError(.conflict, "\(record.packageID) is no longer installed.") }
        guard current.version == record.version else {
            throw ApelinError(.conflict, "\(record.packageID) is now version \(current.version), not version \(record.version) that Apelin installed. Remove it with your preferred package manager.")
        }
        if let newer = records.filter({ $0.packageID == record.packageID && $0.status == .installed && $0.createdAt > record.createdAt })
            .max(by: { $0.createdAt < $1.createdAt })
        {
            throw ApelinError(.conflict, "A newer installation of \(record.packageID) exists: \(newer.installationID). Remove that installation instead.")
        }
    }

    static func removableRecord(of packageID: String, installed: [String: InstalledPackage], records: [InstallationRecord]) -> InstallationRecord? {
        let newest = records.filter { $0.packageID == packageID && $0.status == .installed }.max { $0.createdAt < $1.createdAt }
        guard let newest, (try? checkRemoval(newest, installed: installed, records: records)) != nil else { return nil }
        return newest
    }
}
