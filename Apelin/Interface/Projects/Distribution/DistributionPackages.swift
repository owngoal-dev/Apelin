import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation

struct DistributionPackage {
    enum State {
        case built, shared, published

        var title: String {
            switch self {
            case .built: String(localized: "Built")
            case .shared: String(localized: "Shared")
            case .published: String(localized: "Published")
            }
        }
    }

    var artifactID: String
    var bootstrap: BuildBootstrap
    var packageID: String
    var version: String
    var file: URL
    var digest: String
    var isPublished: Bool

    var state: State {
        isPublished ? .published : (SharedPackages.contains(digest) ? .shared : .built)
    }

    var item: DistributionPublishing.Item {
        DistributionPublishing.Item(path: file.path, digest: digest, packageID: packageID, version: version, bootstrap: bootstrap)
    }
}

enum DistributionPackages {
    private struct Record: Decodable {
        var artifactID: String
        var projectID: String
        var configuration: String
        var bootstrap: String
        var path: String
        var digest: String
        var packageID: String
        var packageVersion: String
        var architecture: String
        var createdAt: Date
    }

    private static var buildsFolder: URL {
        DataFolder.app.root.appendingPathComponent("Builds", isDirectory: true)
    }

    static func newest(
        projectID: String,
        package: (id: String, version: String)?,
        isWorkspace: Bool,
        repository: DistributionRepository?,
    ) async -> [BuildBootstrap: DistributionPackage] {
        guard isWorkspace || package != nil else { return [:] }
        return await Task.detached { () -> [BuildBootstrap: DistributionPackage] in
            let releases = records().filter { record in
                record.projectID == projectID && record.configuration == "Release"
                    && (package.map { record.packageID == $0.id && record.packageVersion == $0.version } ?? true)
            }
            let debs = repository.flatMap(debsFolder(of:))
            var found: [BuildBootstrap: DistributionPackage] = [:]
            for target in BuildBootstrap.allCases {
                let ofTarget = releases.filter { $0.bootstrap == target.rawValue }.sorted { $0.createdAt > $1.createdAt }
                let ofVersion = ofTarget.filter { $0.packageVersion == ofTarget.first?.packageVersion }
                let published = ofVersion.first.flatMap { newest in debs.flatMap { publishedDigest(of: newest, in: $0) } }
                for record in ofVersion.filter({ $0.digest == published }) + ofVersion.filter({ $0.digest != published }) {
                    guard let file = try? verify(path: record.path, digest: record.digest) else { continue }
                    found[target] = DistributionPackage(
                        artifactID: record.artifactID, bootstrap: target, packageID: record.packageID,
                        version: record.packageVersion, file: file, digest: record.digest, isPublished: record.digest == published,
                    )
                    break
                }
            }
            return found
        }.value
    }

    static func verify(path: String?, digest: String) throws -> URL {
        guard let path, let canonical = CanonicalPath.resolve(path),
              let builds = CanonicalPath.resolve(buildsFolder.path),
              CanonicalPath.isCanonical(canonical, inside: builds)
        else { throw ApelinError(.notFound, String(localized: "The package is no longer available. Build it again.")) }
        guard sha256(ofFileAt: canonical) == digest else {
            throw ApelinError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting."))
        }
        return URL(fileURLWithPath: canonical)
    }

    static func fileName(package: String, version: String, architecture: String) -> String? {
        let name = "\(package)_\(version.replacingOccurrences(of: ":", with: "%3a"))_\(architecture).deb"
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-~_%")
        guard !package.isEmpty, !version.isEmpty, !architecture.isEmpty,
              !name.hasPrefix("."), name.count <= 255, name.dropLast(4).allSatisfy(allowed.contains)
        else { return nil }
        return name
    }

    private static func records() -> [Record] {
        let folder = buildsFolder.appendingPathComponent("artifacts", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  var record = try? JSONCoding.decode(Record.self, from: data)
            else { return nil }
            // Rebase paths written before roothide renamed .jbroot-<id> (issue #34).
            record.path = BootstrapRootPath.rebased(record.path, onto: folder.path)
            return record
        }
    }

    private static func debsFolder(of repository: DistributionRepository) -> String? {
        guard let root = DataFolder.app.project(named: repository.projectName),
              let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
              let clone = CanonicalPath.resolve(root.path), clone == projects + "/" + repository.projectName,
              let debs = CanonicalPath.resolve(clone + "/debs"), debs == clone + "/debs"
        else { return nil }
        return debs
    }

    private static func publishedDigest(of record: Record, in debs: String) -> String? {
        guard let name = fileName(package: record.packageID, version: record.packageVersion, architecture: record.architecture) else { return nil }
        let path = debs + "/" + name
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        return sha256(ofFileAt: path)
    }

    private static func sha256(ofFileAt path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1 << 20) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum SharedPackages {
    private static let key = "distribution.sharedPackages"
    private static let limit = 200

    static func contains(_ digest: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(digest) ?? false
    }

    static func record(_ digest: String) {
        var digests = UserDefaults.standard.stringArray(forKey: key)?.filter { $0 != digest } ?? []
        digests.append(digest)
        UserDefaults.standard.set(Array(digests.suffix(limit)), forKey: key)
    }
}

enum DistributionAdvice {
    static let versionPackaged = "distribution.version.packaged"

    private static func copy(for issue: ProjectDiagnostic) -> (title: String, advice: String?) {
        switch issue.code {
        case "distribution.package.name.template":
            (String(localized: "The package still uses the template’s name"), String(localized: "Give it the name people will see in their package manager."))
        case "distribution.package.description.template":
            (String(localized: "The package still uses the template’s description"), String(localized: "Describe what the package does."))
        case "distribution.package.author.template":
            (String(localized: "The package still uses the template’s author"), String(localized: "Add the author’s name."))
        case "distribution.package.version.template":
            (String(localized: "The package still uses the template’s initial version"), String(localized: "Give the first release its own version."))
        case "distribution.package.id.local":
            (String(localized: "The package uses a placeholder identifier"), String(localized: "Use a reverse-DNS identifier you own."))
        case "distribution.bundleID.local":
            (String(localized: "The app uses a placeholder bundle identifier"), String(localized: "Use a reverse-DNS identifier you own."))
        case "distribution.icon.missing":
            (String(localized: "The app has no icon"), String(localized: "The Home Screen and package managers show a blank icon."))
        case versionPackaged:
            (String(localized: "A build of this version exists"), String(localized: "Publish or share that build as it is. Raise the version only to ship a change, so package managers offer it as an update."))
        case "distribution.package.id.differs":
            (String(localized: "The other target’s package is different"), String(localized: "Both targets should ship the same package."))
        default:
            (issue.message, nil)
        }
    }

    static func title(of issue: ProjectDiagnostic) -> String {
        copy(for: issue).title
    }

    static func advice(for issue: ProjectDiagnostic) -> String? {
        copy(for: issue).advice
    }
}
