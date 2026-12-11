import ApelinProtocol
import Darwin
import Foundation

protocol PackageFileLists: Sendable {
    func files(of packageID: String) throws -> [String]
    func written(of packageID: String) -> Date?
}

struct DpkgFileLists: PackageFileLists {
    static let maximumBytes = 4 << 20
    let directory: String

    init(installRoot: String) {
        directory = bootstrapPath("/var/lib/dpkg/info", installRoot: installRoot)
    }

    func files(of packageID: String) throws -> [String] {
        let name = packageID.lowercased()
        guard ManagedPackagePolicy.isValidPackageID(name) else { return [] }
        let fd = open(directory + "/" + name + ".list", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                return []
            }
            throw ApelinError(.unavailable, "\(name).list: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= Self.maximumBytes else {
            throw ApelinError(.unavailable, "\(name).list is not a file list")
        }
        let data = try readBounded(
            descriptor: fd,
            maxBytes: Self.maximumBytes,
            error: "\(name).list",
            limitError: "\(name).list is not a file list",
            code: .unavailable,
        )
        return Self.parse(String(decoding: data, as: UTF8.self))
    }

    func written(of packageID: String) -> Date? {
        let name = packageID.lowercased()
        guard ManagedPackagePolicy.isValidPackageID(name) else { return nil }
        var metadata = stat()
        guard lstat(directory + "/" + name + ".list", &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        let m = metadata.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(m.tv_sec) + TimeInterval(m.tv_nsec) / 1_000_000_000)
    }

    static func parse(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("/") && $0 != "/." }
    }
}

/// Identifies installed packages blocking a refused install (file overlap, Conflicts, Breaks).
enum InstallConflicts {
    static func find(
        packageID: String,
        packageFiles: [String],
        control: DebControlPeek.Control?,
        installed: [String: InstalledPackage],
        lists: PackageFileLists,
        records: [InstallationRecord],
    ) -> [InstallConflict] {
        func conflict(_ relation: InstallConflict.Relation, _ other: InstalledPackage, file: String? = nil) -> InstallConflict {
            let record = ManagedPackagePolicy.removableRecord(of: other.packageID, installed: installed, records: records)
            return InstallConflict(
                relation: relation, file: file, packageID: other.packageID, version: other.version,
                installationID: record?.installationID, projectID: record?.projectID,
            )
        }
        let others = installed.values.filter { $0.isInstalled && $0.packageID != packageID }.sorted { $0.packageID < $1.packageID }
        var found: [InstallConflict] = []
        if !packageFiles.isEmpty {
            let replaced = Set((control?.replaces ?? []).map(\.package))
            for other in others where !replaced.contains(other.packageID) {
                guard let listed = try? Set(lists.files(of: other.packageID)),
                      let file = packageFiles.first(where: listed.contains)
                else { continue }
                found.append(conflict(.file, other, file: file))
            }
        }
        for (relation, named) in [
            (InstallConflict.Relation.conflicts, control?.conflicts ?? []),
            (.breaks, control?.breaks ?? []),
        ] {
            let names = Set(named.filter { $0.constraint == nil }.map(\.package))
            for other in others where names.contains(other.packageID) {
                found.append(conflict(relation, other))
            }
        }
        return found
    }

    static func explanation(_ conflicts: [InstallConflict], installed: [String: InstalledPackage]) -> String? {
        var named = Set<String>()
        let packages = conflicts.filter { named.insert($0.packageID).inserted }
        guard !packages.isEmpty else { return nil }
        var sentences = packages.prefix(3).map {
            sentence($0, protected: ManagedPackagePolicy.isReserved($0.packageID, installed: installed[$0.packageID], origin: .build))
        }
        if packages.count > 3 {
            sentences.append("\(packages.count - 3) more installed packages are in the way too.")
        }
        return sentences.joined(separator: " ")
    }

    static func sentence(_ conflict: InstallConflict, protected: Bool) -> String {
        let package = "\(conflict.packageID) \(conflict.version)"
        let field = conflict.relation == .breaks ? "Breaks" : "Conflicts"
        let subject = conflict.relation == .file
            ? "\(conflict.file ?? "A file") already belongs to \(package)"
            : "This package's \(field) names \(package)"
        switch (conflict.relation, conflict.installationID) {
        case (.file, _) where protected:
            return "\(subject), a protected system package. Leave that file out of this package, then install again."
        case let (.file, id?):
            return "\(subject), which Apelin installed (installation \(id)). Remove that installation first, then install again."
        case (.file, nil):
            return "\(subject), which Apelin did not install. Remove it with your preferred package manager first, then install again. Add \(conflict.packageID) to this package's Replaces only if this package is meant to take over its files."
        case _ where protected:
            return "\(subject), a protected system package. Take it out of \(field), then install again."
        case let (_, id?):
            return "\(subject), which Apelin installed (installation \(id)). The installer does not remove it: remove that installation first, then install again."
        case (_, nil):
            return "\(subject), which is installed. The installer does not remove it: remove it with your preferred package manager first, then install again."
        }
    }
}
