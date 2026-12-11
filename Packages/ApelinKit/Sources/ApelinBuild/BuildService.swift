import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation

/// One build from start to artifact: project check, build steps, deb packaging, verification and registration.
enum BuildService {
    static func rootPrefix(_ installRoot: String) -> String {
        installRoot == "/" ? "" : installRoot
    }

    static func bootstrapExecutable(_ name: String, installRoot: String, fallbackSystemBin: Bool = false) -> String? {
        let base = rootPrefix(installRoot)
        let candidates = fallbackSystemBin
            ? ["\(base)/bin/\(name)", "\(base)/usr/bin/\(name)", "/bin/\(name)"]
            : ["\(base)/usr/bin/\(name)", "\(base)/bin/\(name)"]
        return candidates.first { access($0, X_OK) == 0 }
    }

    static func build(inputs: BuildInputs, store: ProjectStore, reporter: BuildReporter, cancellation: BuildCancellation) throws -> (record: ArtifactRecord, products: BuildProducts) {
        reporter.stage("check", product: nil)
        let check = ProjectCheck(store: store, catalog: inputs.catalog, registry: StaticEnvironmentRegistry(toolchains: [inputs.toolchain], sdks: [inputs.sdk]), installRoot: inputs.installRoot).run(root: inputs.projectRoot)
        check.diagnostics.filter { $0.severity != .note }.forEach(reporter.diagnostic)
        guard check.passed, let digests = check.digests else {
            throw BuildFailure("the project check failed", diagnostics: check.diagnostics.filter { $0.severity == .error })
        }
        // The check read apelin-project.json again: digests describe this build only if the document matches (display name aside).
        guard check.project.map(described) == described(inputs.project) else {
            throw BuildFailure("apelin-project.json changed while the build was starting; build again")
        }
        guard inputs.approvedBuildDigest == nil || inputs.approvedBuildDigest == digests.build.digest else {
            throw BuildFailure("the build description changed after it was approved; build again to review it")
        }
        var inputs = inputs
        // A file both descriptions name and the check read differently matches nothing.
        inputs.checkedFiles = digests.build.files.merging(digests.packaging.files) { $0 == $1 ? $0 : "" }

        var pipeline = BuildPipeline(inputs: inputs, reporter: reporter, cancellation: cancellation)
        let products = try pipeline.run()
        try cancellation.checkCancelled()

        reporter.stage("package", product: nil)
        let output = try Packager(inputs: inputs, products: products).write()
        try cancellation.checkCancelled()

        reporter.stage("verify", product: nil)
        let contents = try DebArchiveReader.contents(of: .path(output.path))
        let control = try contents.control()
        let architecture = inputs.bootstrap.layout.architecture
        guard control.package == inputs.project.package.id, control.version == inputs.project.package.version, control.architecture == architecture,
              try CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: output.path))) == output.digest
        else { throw BuildFailure("the packaged artifact does not match its build") }
        try cancellation.checkCancelled()

        let record = ArtifactRecord(
            artifactID: inputs.buildID, buildID: inputs.buildID, projectID: inputs.project.projectID, configuration: inputs.configuration.rawValue, bootstrap: inputs.bootstrap.rawValue,
            path: output.path, digest: output.digest, byteCount: output.byteCount, packageID: inputs.project.package.id, packageVersion: inputs.project.package.version, architecture: architecture,
            buildDigest: digests.build.digest, packagingDigest: digests.packaging.digest, toolchain: inputs.project.environment.toolchain, sdk: inputs.project.environment.sdk, template: inputs.project.template,
            products: products.products, dsyms: products.dsyms, log: products.log, loadCheck: output.loadCheck,
            createdAt: Date(timeIntervalSince1970: TimeInterval(inputs.timestamp)), packageFiles: ArtifactRecord.packageFiles(of: contents),
        )
        try ArtifactStore(store: store).save(record)
        return (record, products)
    }

    private static func described(_ project: ProjectDocument) -> ProjectDocument {
        var project = project
        project.displayName = nil
        project.autoName = nil
        return project
    }
}

/// Resets a build's work directory, prepares `tmp/` (and any extra folders), tees lines to `reporter` and `build.log`,
/// and runs tools with diagnostic parsing.
struct BuildLog {
    let url: URL
    let tmpDirectory: URL
    private let handle: FileHandle
    private let reporter: BuildReporter

    init(workDirectory: URL, reporter: BuildReporter, extraDirectories: [String] = []) throws {
        try? FileManager.default.removeItem(at: workDirectory)
        tmpDirectory = workDirectory.appendingPathComponent("tmp", isDirectory: true)
        for dir in [tmpDirectory] + extraDirectories.map({ workDirectory.appendingPathComponent($0, isDirectory: true) }) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        url = workDirectory.appendingPathComponent("build.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        self.reporter = reporter
    }

    func write(_ line: String) {
        reporter.log(line)
        handle.write(Data((line + "\n").utf8))
    }

    @discardableResult
    func execute(_ invocation: ToolInvocation, label: String, failureName: String? = nil, projectRoot: String, cancellation: BuildCancellation, timeout: (TimeInterval, Error)? = nil) throws -> ToolResult {
        write("$ " + invocation.displayLine)
        let result: ToolResult = if let (seconds, failure) = timeout {
            try cancellation.withTimeout(seconds, failure: failure) {
                try ToolRunner.run(invocation, cancellation: cancellation, onLine: write)
            }
        } else {
            try ToolRunner.run(invocation, cancellation: cancellation, onLine: write)
        }
        let diagnostics = ToolDiagnostics.parse(result.output, tool: label, projectRoot: projectRoot)
        diagnostics.forEach(reporter.diagnostic)
        guard result.status == 0 else {
            throw BuildFailure("\(failureName ?? label) failed with status \(result.status)", diagnostics: diagnostics)
        }
        return result
    }

    func formatManifest(in projectRoot: URL, checkedFiles: [String: String]? = nil) {
        if let line = ManifestFormatting.run(projectRoot: projectRoot, checkedFiles: checkedFiles) {
            write(line)
        }
    }

    func close() {
        try? handle.close()
    }
}

/// Puts `apelin-project.json` into its written form before a build's first step; skipped when digested as a build/package file (`checkedFiles`).
enum ManifestFormatting {
    static func run(projectRoot: URL, checkedFiles: [String: String]? = nil) -> String? {
        if let checkedFiles, let canonical = CanonicalPath.resolve(projectRoot.appendingPathComponent(ProjectStore.projectFileName).path),
           checkedFiles.keys.contains(where: { CanonicalPath.resolve(projectRoot.appendingPathComponent($0).path) == canonical })
        {
            return "apelin-project.json was left as it is: the build or the package takes it as a file"
        }
        do {
            guard try ProjectManifestFormat.formatFile(in: projectRoot) else { return nil }
            return "formatted apelin-project.json: two spaces a level, one member a line; no value changed"
        } catch {
            return "apelin-project.json was left as it is: \((error as? ApelinError)?.message ?? error.localizedDescription)"
        }
    }
}
