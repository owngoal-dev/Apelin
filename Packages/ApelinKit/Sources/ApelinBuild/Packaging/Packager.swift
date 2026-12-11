import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation

/// Persisted build artifact record at `~/Documents/wiki.qaq.apelin/Builds/artifacts/<artifactID>.json`.
struct ArtifactRecord: Codable, Sendable, Equatable {
    static let version = 1

    var version: Int = ArtifactRecord.version
    var artifactID: String
    var buildID: String
    var projectID: String
    var configuration: String
    var bootstrap: String
    var path: String
    var digest: String
    var byteCount: Int64
    var packageID: String
    var packageVersion: String
    var architecture: String
    var buildDigest: String?
    var packagingDigest: String
    var buildSystem: BuildSystemKind?
    var toolchain: ProjectDocument.Binding?
    var sdk: ProjectDocument.Binding?
    var template: ProjectDocument.TemplateSource?
    var products: [BuildProducts.Product] = []
    var dsyms: [BuildProducts.DSYM] = []
    var log: String
    var loadCheck: BuildLoadCheck?
    var createdAt: Date
    var packageFiles: [String]?

    var wireArtifact: BuildArtifact {
        BuildArtifact(artifactID: artifactID, digest: digest, packageID: packageID, version: packageVersion, dsymUUIDs: dsyms.flatMap { $0.uuids.sorted { $0.key < $1.key }.map(\.value) }, buildID: buildID, bootstrap: bootstrap, packagingDigest: packagingDigest, path: path, projectID: projectID, packageFiles: packageFiles)
    }

    /// Non-directory entries sorted shallowest first, so a capped list keeps executables before nested resources.
    static func packageFiles(of contents: DebArchiveReader.Contents) -> [String] {
        contents.entries.filter { $0.kind != .directory }.map { (depth: $0.path.split(separator: "/").count, path: $0.path) }
            .sorted { ($0.depth, $0.path) < ($1.depth, $1.path) }.prefix(BuildArtifact.maximumPackageFiles).map(\.path)
    }
}

struct ArtifactStore: Sendable {
    let directory: URL

    init(store: ProjectStore) {
        directory = store.buildsDirectory.appendingPathComponent("artifacts", isDirectory: true)
    }

    func url(of artifactID: String) -> URL {
        directory.appendingPathComponent("\(artifactID).json")
    }

    func save(_ record: ArtifactRecord) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONCoding.encoder(pretty: true).encode(record).write(to: url(of: record.artifactID), options: .atomic)
    }

    func all() -> [ArtifactRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { try? load(String($0.dropLast(5))) }
    }

    func load(_ artifactID: String) throws -> ArtifactRecord {
        guard !artifactID.contains("/"), !artifactID.hasPrefix("."), !artifactID.isEmpty else {
            throw ApelinError(.badRequest, "not an artifact ID")
        }
        var record = try JSONCoding.decode(ArtifactRecord.self, from: Data(contentsOf: url(of: artifactID)))
        // a build from before roothide renamed its root (issue #34)
        record.path = BootstrapRootPath.rebased(record.path, onto: directory.path)
        return record
    }
}

extension BuildLoadCheck {
    static func make(buildID: String, packageID: String, installRoot: String, dylibLogicalPath: String, filterLogicalPath: String, bundles: [String]?, executables: [String]?, classes: [String]?) -> BuildLoadCheck {
        let root = BuildService.rootPrefix(installRoot)
        return BuildLoadCheck(buildID: buildID, marker: marker(buildID: buildID), markerSubsystem: packageID, dylibLogicalPath: dylibLogicalPath, dylibInstalledPath: root + dylibLogicalPath, filterPlistLogicalPath: filterLogicalPath, filterPlistInstalledPath: root + filterLogicalPath, bundles: bundles ?? [], executables: executables ?? [], classes: classes ?? [])
    }
}

/// Writes a `.deb` via `DebPackageWriter`: logical layout mapped via `PackageLayout`, control file, tweak filter,
/// and maintainer scripts checked with `sh -n`.
struct Packager: Sendable {
    var inputs: BuildInputs
    var products: BuildProducts
    var shell: String?

    init(inputs: BuildInputs, products: BuildProducts, shell: String? = nil) {
        self.inputs = inputs
        self.products = products
        self.shell = shell ?? BuildService.bootstrapExecutable("sh", installRoot: inputs.installRoot, fallbackSystemBin: true)
    }

    func control() throws -> DebianControlFile {
        let package = inputs.project.package
        let description = ([package.description] + (package.longDescription ?? []).map { $0.isEmpty ? "." : $0 }).joined(separator: "\n")
        var control = DebianControlFile(package: package.id, version: package.version, architecture: inputs.bootstrap.layout.architecture, description: description)
        let fields: [(String, String?)] = [
            ("Name", package.name), ("Icon", package.icon), ("Depiction", package.depiction), ("SileoDepiction", package.sileoDepiction),
            ("Author", package.author), ("Maintainer", package.maintainer ?? package.author), ("Section", package.section),
        ]
        for (field, value) in fields {
            control[field] = value
        }
        let depends = ["firmware (>= \(inputs.project.deploymentTarget))"] + (package.depends ?? []) + (package.dependsByBootstrap?[inputs.bootstrap] ?? [])
        control["Depends"] = depends.joined(separator: ", ")
        for (field, relations) in [
            ("Recommends", package.recommends), ("Suggests", package.suggests), ("Conflicts", package.conflicts),
            ("Breaks", package.breaks), ("Replaces", package.replaces), ("Provides", package.provides),
        ] where !(relations ?? []).isEmpty {
            control[field] = (relations ?? []).joined(separator: ", ")
        }
        return control
    }

    func write() throws -> (path: String, digest: String, byteCount: Int64, loadCheck: BuildLoadCheck?) {
        let project = inputs.project
        let layout = inputs.bootstrap.layout
        var writer = try DebPackageWriter(control: control())
        writer.modificationTime = inputs.timestamp
        // the session host reads control.tar before it installs; gzip it can open
        writer.controlCompression = .gzip
        var entries: [DebEntry] = []
        var dylibLayoutPath: String?
        for entry in project.package.layout {
            let packagePath = try layout.packagePath(for: entry.path)
            if let id = entry.product {
                guard let built = products.product(id) else { throw BuildFailure("the layout installs \(id), which was not built") }
                if entry.product == project.package.tweakFilter?.dylib {
                    dylibLayoutPath = entry.path
                }
                if built.type == .app || built.type == .bundle {
                    let execPath = packagePath + "/" + (built.executable as NSString).lastPathComponent
                    entries += try DebEntry.tree(fromDirectory: built.path, at: packagePath).map { item in
                        var item = item
                        if item.path == execPath {
                            item.mode = 0o755
                        }
                        return item
                    }
                } else {
                    entries.append(.file(packagePath, copying: built.executable, mode: mode(entry.mode, default: 0o755)))
                }
            } else if let file = entry.file {
                var data = try inputs.readChecked(file)
                if entry.substitutePrefix == true {
                    guard let text = String(data: data, encoding: .utf8) else { throw BuildFailure("\(file) is not UTF-8 text; it cannot have its prefix substituted") }
                    data = Data(layout.substitutingPlaceholders(in: text).utf8)
                }
                entries.append(.file(packagePath, contents: data, mode: mode(entry.mode, default: 0o644)))
            }
        }

        var loadCheck: BuildLoadCheck?
        if let filter = project.package.tweakFilter {
            guard let dylibPath = dylibLayoutPath else { throw BuildFailure("the tweak filter's dylib is not in the layout") }
            let filterPath = (dylibPath as NSString).deletingLastPathComponent + "/" + ((dylibPath as NSString).lastPathComponent as NSString).deletingPathExtension + ".plist"
            let inner: [String: [String]] = ["Bundles": filter.bundles, "Executables": filter.executables, "Classes": filter.classes].compactMapValues { $0 }
            let plist = try PropertyListSerialization.data(fromPropertyList: ["Filter": inner], format: .xml, options: 0)
            try entries.append(.file(layout.packagePath(for: filterPath), contents: plist, mode: 0o644))
            loadCheck = BuildLoadCheck.make(buildID: inputs.buildID, packageID: project.package.id, installRoot: inputs.installRoot, dylibLogicalPath: dylibPath, filterLogicalPath: filterPath, bundles: filter.bundles, executables: filter.executables, classes: filter.classes)
        }
        writer.entries = entries

        for (name, path) in project.package.maintainerScripts?.all ?? [] {
            guard let script = MaintainerScript(rawValue: name) else { continue }
            guard let text = try String(data: inputs.readChecked(path), encoding: .utf8) else { throw BuildFailure("\(path) is not UTF-8 text") }
            let substituted = layout.substitutingPlaceholders(in: text)
            try checkShellSyntax(substituted, name: path)
            writer.maintainerScripts[script] = Data(substituted.utf8)
        }

        let destination = inputs.workDirectory.appendingPathComponent("\(project.package.id)_\(project.package.version)_\(layout.architecture).deb").path
        try writer.write(toPath: destination)
        let data = try Data(contentsOf: URL(fileURLWithPath: destination))
        return (destination, CanonicalJSON.sha256Tag(data), Int64(data.count), loadCheck)
    }

    private func mode(_ text: String?, default fallback: UInt16) -> UInt16 {
        text.flatMap { UInt16($0, radix: 8) } ?? fallback
    }

    private func checkShellSyntax(_ text: String, name: String) throws {
        guard let shell else { throw BuildFailure("cannot check the syntax of \(name): no sh was found") }
        let scratch = inputs.workDirectory.appendingPathComponent("tmp/\(UUID().uuidString).sh")
        try Data(text.utf8).write(to: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let result = try ToolRunner.run(ToolInvocation(executable: shell, arguments: ["-n", scratch.path], workingDirectory: inputs.workDirectory.path, environment: ["PATH": "/usr/bin:/bin"]), cancellation: BuildCancellation())
        guard result.status == 0 else {
            let message = result.output.replacingOccurrences(of: scratch.path, with: name)
            throw BuildFailure("\(name) does not parse: \(message)", diagnostics: [ProjectDiagnostic(code: "package.script.syntax", severity: .error, message: message, file: name)])
        }
    }
}
