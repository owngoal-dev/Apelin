import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation

/// Distribution warnings (`distribution.*`) added for `purpose: distribution` or a workspace's release package. Never fails a build.
struct DistributionCheck: Sendable {
    var store: ProjectStore
    var catalog: ExtensionCatalog

    static let localPrefix = "local.apelin."
    static let iconKeys = ["CFBundleIcons", "CFBundleIcons~ipad", "CFBundleIconFiles", "CFBundleIconFile", "CFBundleIconName"]

    func run(projectID: String, bootstrap: Bootstrap?) -> [ProjectDiagnostic] {
        guard let (_, root) = try? store.root(of: projectID),
              let data = try? ProjectFiles.read(ProjectStore.projectFileName, in: root),
              let document = try? StrictJSON.parse(data),
              let project = try? ProjectDocument(document: document)
        else { return [] }
        var out: [ProjectDiagnostic] = []
        let warn = { (code: String, field: String, message: String, file: String) in
            out.append(ProjectDiagnostic(code: code, severity: .warning, message: message, file: file, field: field))
        }

        let package = project.package
        let template = templateDefaults(project.template)
        for (code, field, value, purpose) in [
            ("distribution.package.name.template", "/package/name", package.name, "the name people see in their package manager"),
            ("distribution.package.description.template", "/package/description", package.description, "what the package does"),
            ("distribution.package.author.template", "/package/author", package.author, "who made it"),
        ] where template.placeholders.contains(value) {
            warn(code, field, "\(field) is still the template's “\(value)”; write \(purpose)", ProjectStore.projectFileName)
        }
        if let initial = template.version, package.version == initial {
            warn("distribution.package.version.template", "/package/version", "/package/version is still the template's \(initial); give the first release its own version", ProjectStore.projectFileName)
        }
        if package.id.hasPrefix(Self.localPrefix) {
            warn("distribution.package.id.local", "/package/id", "/package/id \(package.id) is the local identifier Apelin made up; use a reverse-DNS identifier you own", ProjectStore.projectFileName)
        }

        for (index, product) in project.products.enumerated() where product.type == .app {
            guard let path = product.infoPlist,
                  let contents = try? ProjectFiles.read(path, in: root),
                  let plist = (try? PropertyListSerialization.propertyList(from: contents, format: nil)) as? [String: Any]
            else { continue }
            if let identifier = plist["CFBundleIdentifier"] as? String, identifier.hasPrefix(Self.localPrefix) {
                warn("distribution.bundleID.local", "/products/\(index)/infoPlist", "\(path) gives the app the local bundle identifier \(identifier); use a reverse-DNS identifier you own", path)
            }
            if !Self.iconKeys.contains(where: { plist[$0] != nil }) {
                warn("distribution.icon.missing", "/products/\(index)/infoPlist", "\(path) names no app icon (CFBundleIcons); the home screen and package managers show a blank one", path)
            }
        }

        let releases = Self.priorReleases(store: store, projectID: project.projectID)
        if let warning = Self.packagedWarning(in: releases, packageID: package.id, version: package.version, bootstrap: bootstrap?.rawValue, raiseTarget: "/package/version", file: ProjectStore.projectFileName, field: "/package/version") {
            out.append(warning)
        }
        return out
    }

    /// Distribution warnings read off a workspace release package (`ExternalBuild`), before `record` is saved.
    static func packageFindings(_ record: ArtifactRecord, store: ProjectStore) -> [ProjectDiagnostic] {
        var out: [ProjectDiagnostic] = []
        if record.packageID.hasPrefix(localPrefix) {
            out.append(ProjectDiagnostic(code: "distribution.package.id.local", severity: .warning, message: "the package's identifier \(record.packageID) is the local one Apelin makes up; have the build script use a reverse-DNS identifier you own"))
        }
        let releases = priorReleases(store: store, projectID: record.projectID, excluding: record.artifactID)
        if let warning = packagedWarning(in: releases, packageID: record.packageID, version: record.packageVersion, bootstrap: record.bootstrap, raiseTarget: "the version the build script writes") {
            out.append(warning)
        }
        if let other = releases.filter({ $0.bootstrap != record.bootstrap }).max(by: { $0.createdAt < $1.createdAt }), other.packageID != record.packageID {
            out.append(ProjectDiagnostic(code: "distribution.package.id.differs", severity: .warning, message: "this \(record.bootstrap) package is \(record.packageID), but the latest \(other.bootstrap) release was \(other.packageID); both targets should ship the same package"))
        }
        return out
    }

    private static func priorReleases(store: ProjectStore, projectID: String, excluding artifactID: String? = nil) -> [ArtifactRecord] {
        ArtifactStore(store: store).all().filter {
            $0.projectID == projectID && $0.configuration == ConfigurationName.release.rawValue && $0.artifactID != artifactID
        }
    }

    private static func packagedWarning(in releases: [ArtifactRecord], packageID: String, version: String, bootstrap: String?, raiseTarget: String, file: String? = nil, field: String? = nil) -> ProjectDiagnostic? {
        guard let packaged = releases.filter({ $0.packageID == packageID && $0.packageVersion == version && (bootstrap == nil || $0.bootstrap == bootstrap) }).max(by: { $0.createdAt < $1.createdAt }) else { return nil }
        let date = packaged.createdAt.formatted(.iso8601.year().month().day())
        return ProjectDiagnostic(code: "distribution.version.packaged", severity: .warning, message: "version \(version) was already packaged for \(packaged.bootstrap) on \(date): publish or share that package as it is; raise \(raiseTarget) only to ship a change, so package managers offer it as an update", file: file, field: field)
    }

    private func templateDefaults(_ source: ProjectDocument.TemplateSource) -> (placeholders: Set<String>, version: String?) {
        guard let (found, _, template) = catalog.template("\(source.extensionID)/\(source.templateID)") else { return ([], nil) }
        let placeholders = Set(template.parameters.filter { $0.type == "string" }.compactMap { $0.default?.value.stringValue })
        let file = found.root.appendingPathComponent(template.directory).appendingPathComponent(template.project)
        // The project file is not JSON until filled in; its one literal version is the package's.
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let version = text.range(of: #""version"\s*:\s*"[0-9][^"]*""#, options: .regularExpression).flatMap { text[$0].split(separator: "\"").last.map(String.init) }
        return (placeholders.subtracting([""]), version)
    }
}
