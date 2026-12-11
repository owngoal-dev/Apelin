import ApelinCore
import Darwin
import Foundation
import XPC

enum InstallServiceProblem: Equatable, Sendable {
    case notInstalled
    case unfinished(state: String)
    case tooOld(version: String)
    case missing(path: String)
    case notLoaded
    case noAnswer
    case untrustedFolder(path: String, owner: uid_t, mode: mode_t)
    case untrustedExecutable(path: String, owner: uid_t, mode: mode_t)
    case missingEntitlement(String)
    case refused
    case unknown

    var message: String {
        let minimum = InstallServiceRequirement.minimumIrisin
        let reinstallIrisin = "Reinstall Irisin, then try again."
        let reinstallApelin = "Reinstall Apelin, then try again."
        let restart = "Restart your device and jailbreak it again, then try again."
        switch self {
        case .notInstalled: return "Irisin is not installed. Install Irisin \(minimum) or later, then try again."
        case .unfinished: return "Irisin was not completely installed. \(reinstallIrisin)"
        case let .tooOld(version): return "Irisin \(version) is installed, but Apelin requires Irisin \(minimum) or later. Update Irisin, then try again."
        case let .missing(path): return "Irisin's background service is missing \(path). \(reinstallIrisin)"
        case .notLoaded: return "Irisin's background service is not loaded. Reinstall Irisin, or restart your device and jailbreak it again, then try again."
        case .noAnswer: return "Irisin's background service is not responding. \(restart)"
        case let .untrustedFolder(path, owner, mode):
            return "Irisin rejected Apelin's background service because the folder \(path) has unsafe permissions (owner \(owner), permissions \(String(mode, radix: 8))). Set its owner to root and its permissions to 755, then try again."
        case let .untrustedExecutable(path, owner, mode):
            return "Irisin rejected Apelin's background service because \(path) has invalid permissions (owner \(owner), permissions \(String(mode, radix: 8))). \(reinstallApelin)"
        case let .missingEntitlement(name):
            return "Irisin rejected Apelin's background service because it is missing the \(name) entitlement. \(reinstallApelin)"
        case .refused: return "Irisin closed the connection from Apelin's background service. \(restart)"
        case .unknown: return "Irisin is not responding. Make sure Irisin \(minimum) or later is installed, then try again."
        }
    }
}

/// Diagnoses irisind handshake failures locally using dpkg status, lstat admission checks, and own entitlements.
struct InstallServiceDiagnosis: Sendable {
    let installRoot: String
    var ownExecutable: @Sendable () -> String?
    var hasEntitlement: @Sendable (String) -> Bool
    var trustedOwners: Set<uid_t> = [0]

    static func live(installRoot: String) -> InstallServiceDiagnosis {
        InstallServiceDiagnosis(installRoot: installRoot, ownExecutable: { executablePath(pid: getpid()) }, hasEntitlement: { ownEntitlement($0) })
    }

    func problem(after failure: InstallServiceError.Code, packages: InstalledPackageSource) -> InstallServiceProblem {
        let database = try? packages.installedPackages()
        if let database {
            let irisin = database[InstallServiceRequirement.irisinPackage]
            let state = irisin.flatMap { $0.status.split(separator: " ").last.map(String.init) } ?? "not-installed"
            switch state {
            case "not-installed", "config-files": return .notInstalled
            case "half-installed", "unpacked", "half-configured": return .unfinished(state: state)
            default:
                if let version = irisin?.version, InstallServiceRequirement.meetsMinimum(version) == false {
                    return .tooOld(version: version)
                }
            }
        }
        for file in InstallServiceRequirement.daemonFiles {
            let path = bootstrapPath(file, installRoot: installRoot)
            var info = stat()
            guard let canonical = CanonicalPath.resolve(path), stat(canonical, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                return .missing(path: path)
            }
        }
        switch failure {
        case .unavailable: return .notLoaded
        case .noAnswer: return .noAnswer
        case .interrupted:
            if let refusal = admissionRefusal() {
                return refusal
            }
            if let missing = InstallServiceRequirement.clientEntitlements.first(where: { !hasEntitlement($0) }) {
                return .missingEntitlement(missing)
            }
            return database == nil ? .unknown : .refused
        default: return .unknown
        }
    }

    func admissionRefusal() -> InstallServiceProblem? {
        guard let executable = ownExecutable(), let root = CanonicalPath.resolve(installRoot) else { return nil }
        var info = stat()
        guard lstat(executable, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, trustedOwners.contains(info.st_uid),
              info.st_mode & S_IXUSR != 0, info.st_mode & (S_IWGRP | S_IWOTH) == 0
        else {
            return .untrustedExecutable(path: executable, owner: info.st_uid, mode: info.st_mode & 0o7777)
        }
        let rootParts = CanonicalPath.components(root)
        let fileParts = CanonicalPath.components(executable)
        guard fileParts.count > rootParts.count,
              zip(rootParts, fileParts).allSatisfy({ $0.utf8.elementsEqual($1.utf8) })
        else { return nil }
        var folder = root
        if let refusal = untrustedFolder(folder) {
            return refusal
        }
        for component in fileParts.dropFirst(rootParts.count).dropLast() {
            folder = folder == "/" ? "/\(component)" : "\(folder)/\(component)"
            if let refusal = untrustedFolder(folder) {
                return refusal
            }
        }
        return nil
    }

    private func untrustedFolder(_ path: String) -> InstallServiceProblem? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let owner = info.st_uid
        guard info.st_mode & S_IFMT == S_IFDIR, owner < 500 || trustedOwners.contains(owner),
              info.st_mode & (S_IWGRP | S_IWOTH) == 0
        else {
            return .untrustedFolder(path: path, owner: owner, mode: info.st_mode & 0o7777)
        }
        return nil
    }

    static func ownEntitlement(_ name: String) -> Bool {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &token) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return status == KERN_SUCCESS && tokenHasEntitlement(name, token: &token)
    }

    func lockHolders() -> [PackageDatabaseLock.Holder] {
        PackageDatabaseLock.holders(installRoot: installRoot)
    }
}

/// Inspects dpkg/apt lock holders via `F_GETLK` without acquiring locks.
enum PackageDatabaseLock {
    struct Holder: Equatable, Sendable {
        var pid: pid_t
        var name: String?
    }

    static func holders(installRoot: String) -> [Holder] {
        var folders: [String] = []
        for candidate in ["/Library/dpkg", "/var/lib/dpkg"] {
            if let folder = CanonicalPath.resolve(bootstrapPath(candidate, installRoot: installRoot)), !folders.contains(folder) {
                folders.append(folder)
            }
        }
        var found: [Holder] = []
        for folder in folders {
            for file in ["lock-frontend", "lock"] {
                guard let pid = holder(of: "\(folder)/\(file)"), !found.contains(where: { $0.pid == pid }) else { continue }
                found.append(Holder(pid: pid, name: executablePath(pid: pid).map { ($0 as NSString).lastPathComponent }))
            }
        }
        return found
    }

    static func holder(of path: String) -> pid_t? {
        guard let canonical = CanonicalPath.resolve(path) else { return nil }
        let fd = open(canonical, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &lock) == 0, lock.l_type != Int16(F_UNLCK), lock.l_pid > 0 else { return nil }
        return lock.l_pid
    }

    static func sentence(_ holders: [Holder]) -> String? {
        guard !holders.isEmpty else { return nil }
        let named = holders.map { h in h.name.map { "\($0) (process \(h.pid))" } ?? "process \(h.pid)" }
        guard let last = named.last, named.count > 1 else {
            return "The package database is in use by \(named[0]). Wait for it to finish, then try again."
        }
        return "The package database is in use by \(named.dropLast().joined(separator: ", ")) and \(last). Wait for them to finish, then try again."
    }
}
