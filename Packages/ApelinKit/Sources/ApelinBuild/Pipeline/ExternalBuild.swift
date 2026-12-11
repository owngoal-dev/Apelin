import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation

/// A workspace's own build (`ExternalBuildDeclaration`, owner 2026-10-23): runs the declared script as mobile with
/// `APELIN_*` variables, verifies the single `.deb` in `APELIN_PACKAGE_DIR`, and registers it as an artifact.
/// Release builds also report `DistributionCheck.packageFindings`.
enum ExternalBuild {
    struct Inputs: Sendable {
        var buildID: String
        var projectID: String
        var projectRoot: URL
        var declaration: ExternalBuildDeclaration
        var configuration: ConfigurationName
        var bootstrap: Bootstrap
        var workDirectory: URL
        var installRoot: String
        var home: String
        var timestamp: Int64 = .init(Date().timeIntervalSince1970)
        var timeout: TimeInterval = ExternalBuild.defaultTimeout
    }

    static let defaultTimeout: TimeInterval = 30 * 60
    static let filterPlistLimit: Int64 = 64 * 1024

    static func run(inputs: Inputs, store: ProjectStore, reporter: BuildReporter, cancellation: BuildCancellation) throws -> ArtifactRecord {
        let buildLog = try BuildLog(workDirectory: inputs.workDirectory, reporter: reporter, extraDirectories: ["package"])
        defer { buildLog.close() }
        let packages = inputs.workDirectory.appendingPathComponent("package", isDirectory: true)
        buildLog.formatManifest(in: inputs.projectRoot)

        reporter.stage("script", product: nil)
        let declaration = inputs.declaration
        let interpreter = declaration.interpreter.rawValue
        guard let executable = BuildService.bootstrapExecutable(interpreter, installRoot: inputs.installRoot) else {
            throw BuildFailure("there is no \(interpreter) in the bootstrap to run \(declaration.script)")
        }
        let root = CanonicalPath.resolve(inputs.projectRoot.path) ?? inputs.projectRoot.path
        let invocation = ToolInvocation(executable: executable, arguments: [declaration.script] + declaration.arguments, workingDirectory: root, environment: environment(inputs, projectRoot: root, packages: packages, temporary: buildLog.tmpDirectory))
        let limit = inputs.timeout >= 120 ? "\(Int(inputs.timeout / 60)) minutes" : "\(Int(inputs.timeout)) seconds"
        try buildLog.execute(invocation, label: "script", failureName: declaration.script, projectRoot: inputs.projectRoot.path, cancellation: cancellation, timeout: (inputs.timeout, BuildFailure("\(declaration.script) ran past \(limit) and was stopped")))

        reporter.stage("verify", product: nil)
        let deb = try onePackage(in: packages)
        let contents: DebArchiveReader.Contents
        let control: DebianControlFile
        do {
            contents = try DebArchiveReader.contents(of: .path(deb.path), contentsLimit: filterPlistLimit)
            control = try contents.control()
        } catch {
            throw BuildFailure("\(deb.lastPathComponent) is not a package Apelin can read: \(error)")
        }
        let expected = inputs.bootstrap.layout.architecture
        guard let packageID = control.package, let version = control.version else {
            throw BuildFailure("\(deb.lastPathComponent) names no Package or Version in its control file")
        }
        guard control.architecture == expected else {
            throw BuildFailure("\(deb.lastPathComponent) is for \(control.architecture ?? "no architecture"), not \(expected), the \(inputs.bootstrap.rawValue) package architecture (APELIN_ARCHITECTURE)")
        }
        let bytes = try Data(contentsOf: deb)
        try cancellation.checkCancelled()

        let record = ArtifactRecord(
            artifactID: inputs.buildID, buildID: inputs.buildID, projectID: inputs.projectID, configuration: inputs.configuration.rawValue, bootstrap: inputs.bootstrap.rawValue,
            path: deb.path, digest: CanonicalJSON.sha256Tag(bytes), byteCount: Int64(bytes.count), packageID: packageID, packageVersion: version, architecture: expected,
            packagingDigest: packagingDigest(control: control, contents: contents), buildSystem: .external, log: buildLog.url.path, loadCheck: loadCheck(contents, packageID: packageID, inputs: inputs),
            createdAt: Date(timeIntervalSince1970: TimeInterval(inputs.timestamp)), packageFiles: ArtifactRecord.packageFiles(of: contents),
        )
        buildLog.write("packaged \(packageID) \(version) (\(expected)), \(record.digest)")
        if inputs.configuration == .release {
            DistributionCheck.packageFindings(record, store: store).forEach(reporter.diagnostic)
        }
        try ArtifactStore(store: store).save(record)
        return record
    }

    static func environment(_ inputs: Inputs, projectRoot: String, packages: URL, temporary: URL) -> [String: String] {
        let layout = inputs.bootstrap.layout
        return DevelopmentEnvironment.prepared(home: inputs.home, projectDirectory: projectRoot)
            .variables(basePath: DevelopmentEnvironment.searchPath(installRoot: inputs.installRoot))
            .merging([
                "HOME": inputs.home, "TMPDIR": temporary.path + "/", "LANG": "en_US.UTF-8", "TERM": "dumb",
                "APELIN_BUILD_ID": inputs.buildID, "APELIN_BOOTSTRAP": inputs.bootstrap.rawValue, "APELIN_ARCHITECTURE": layout.architecture,
                "APELIN_PREFIX": layout.installPrefix, "APELIN_CONFIGURATION": inputs.configuration == .debug ? "debug" : "release",
                "APELIN_PROJECT_ROOT": projectRoot, "APELIN_PACKAGE_DIR": packages.path,
            ]) { _, new in new }
    }

    private static func onePackage(in folder: URL) throws -> URL {
        let debs = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".deb") }.sorted()
        guard debs.count == 1 else {
            throw BuildFailure(debs.isEmpty
                ? "the build script wrote no package: write one .deb into APELIN_PACKAGE_DIR"
                : "the build script wrote \(debs.count) packages into APELIN_PACKAGE_DIR (\(debs.joined(separator: ", "))): write exactly one")
        }
        let url = folder.appendingPathComponent(debs[0])
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw BuildFailure("\(debs[0]) in APELIN_PACKAGE_DIR is not a regular file")
        }
        return url
    }

    /// Install approval digest: control fields minus `Version`, extra control members by hash, and data paths/kinds/modes.
    static func packagingDigest(control: DebianControlFile, contents: DebArchiveReader.Contents) -> String {
        let fields: [JSONDocument] = control.fields.filter { $0.name.caseInsensitiveCompare("Version") != .orderedSame }.map { .array([.string($0.name), .string($0.value)]) }
        let members: [(key: String, value: JSONDocument)] = contents.controlFiles.filter { $0.key != "control" }.sorted { $0.key < $1.key }.map { (key: $0.key, value: .string(CanonicalJSON.sha256Tag($0.value))) }
        let files: [JSONDocument] = contents.entries.map { .array([.string($0.path), .string(kindName($0.kind)), .integer(Int64($0.mode))]) }
        return CanonicalJSON.digest(.object(JSONObject([
            (key: "description", value: .string("apelin.external-packaging")), (key: "version", value: .integer(1)),
            (key: "control", value: .array(fields)), (key: "members", value: .object(JSONObject(members))), (key: "files", value: .array(files)),
        ])))
    }

    private static func kindName(_ kind: DebArchiveReader.EntryKind) -> String {
        switch kind {
        case .file: "file"
        case .directory: "directory"
        case let .symbolicLink(target): "link " + target
        case let .hardLink(target): "hardlink " + target
        case let .other(type): "other \(type)"
        }
    }

    /// Populates `BuildLoadCheck` when the package installs exactly one MobileSubstrate dylib with its sibling filter plist.
    static func loadCheck(_ contents: DebArchiveReader.Contents, packageID: String, inputs: Inputs) -> BuildLoadCheck? {
        let prefix = inputs.bootstrap.layout.installPrefix
        let folder = prefix + "/Library/MobileSubstrate/DynamicLibraries/"
        let dylibs = contents.entries.filter { $0.kind == .file && $0.path.hasPrefix(folder) && $0.path.hasSuffix(".dylib") }
        guard dylibs.count == 1 else { return nil }
        let dylib = dylibs[0].path
        let plistPath = String(dylib.dropLast(".dylib".count)) + ".plist"
        guard let plist = contents.entries.first(where: { $0.path == plistPath })?.contents,
              let filter = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any],
              let rules = filter["Filter"] as? [String: Any]
        else { return nil }
        return BuildLoadCheck.make(buildID: inputs.buildID, packageID: packageID, installRoot: inputs.installRoot, dylibLogicalPath: String(dylib.dropFirst(prefix.count)), filterLogicalPath: String(plistPath.dropFirst(prefix.count)), bundles: rules["Bundles"] as? [String], executables: rules["Executables"] as? [String], classes: rules["Classes"] as? [String])
    }
}
