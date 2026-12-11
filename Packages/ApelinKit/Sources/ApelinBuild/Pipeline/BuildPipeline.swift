import ApelinCodeSign
import ApelinCore
import ApelinMachO
import ApelinProject
import ApelinProtocol
import Foundation

/// Typed step executor: `compile`, `link`, `bundle-resources`, `lipo`, `dsym`, `strip`, `sign` and `script`,
/// running registered toolchain binaries by argv via `ToolRunner` (never a shell string).
struct BuildPipeline {
    let inputs: BuildInputs
    private let project: ProjectDocument
    private let configuration: ProjectDocument.Configuration
    private let architectures: [Architecture]
    private let reporter: BuildReporter
    private let cancellation: BuildCancellation
    private var objects: [String: [Architecture: [String]]] = [:]
    private var slices: [String: [Architecture: String]] = [:]
    private var bundles: [String: String] = [:]
    private var merged: [String: String] = [:]
    private var dsyms: [BuildProducts.DSYM] = []
    private var buildLog: BuildLog?

    init(inputs: BuildInputs, reporter: BuildReporter, cancellation: BuildCancellation) {
        self.inputs = inputs
        project = inputs.project
        configuration = inputs.project.configuration(inputs.configuration)
        architectures = inputs.project.architectures[inputs.bootstrap] ?? []
        self.reporter = reporter
        self.cancellation = cancellation
    }

    mutating func run() throws -> BuildProducts {
        let log = try BuildLog(workDirectory: inputs.workDirectory, reporter: reporter)
        buildLog = log
        defer { log.close() }
        log.write("apelin-build \(inputs.buildID): \(project.package.id) \(project.package.version), \(inputs.configuration.rawValue), \(inputs.bootstrap.rawValue) [\(architectures.map(\.rawValue).joined(separator: " "))]")
        log.write("toolchain \(inputs.toolchain.id), SDK \(inputs.sdk.id) at \(inputs.sdk.path)")
        log.formatManifest(in: inputs.projectRoot, checkedFiles: inputs.checkedFiles)

        for step in project.build.steps {
            try cancellation.checkCancelled()
            reporter.stage(step.typeName, product: step.product)
            switch step {
            case let .compile(id, flags): try compile(product(id), flags: flags)
            case let .link(id, flags): try link(product(id), flags: flags)
            case let .bundleResources(id): try bundleResources(product(id))
            case let .lipo(id): try lipo(product(id))
            case let .dsym(id): try dsym(product(id))
            case let .strip(id, style): try strip(product(id), style: style)
            case let .sign(id): try sign(product(id))
            case let .script(id, interpreter, file, arguments, _, _):
                try script(id: id, interpreter: interpreter, file: file, arguments: arguments)
            }
        }
        return try collect(logPath: log.url.path)
    }

    // MARK: Tools & flags

    private func product(_ id: String) throws -> ProjectDocument.Product {
        guard let product = project.product(id) else { throw BuildFailure("no product \(id)") }
        return product
    }

    private func mergedBinary(_ id: String, for step: String) throws -> String {
        guard let binary = merged[id] else { throw BuildFailure("\(id): \(step) before lipo") }
        return binary
    }

    private func tool(_ name: String) throws -> String {
        let path = inputs.toolchain.tool(name).path
        guard access(path, X_OK) == 0 else { throw BuildFailure("toolchain \(inputs.toolchain.id) has no runnable \(name)") }
        return path
    }

    @discardableResult
    private func execute(_ executable: String, _ arguments: [String], label: String) throws -> ToolResult {
        let bin = inputs.toolchain.tool("").deletingLastPathComponent().path
        let prefix = BuildService.rootPrefix(inputs.installRoot)
        let bootstrapBin = prefix.isEmpty ? "" : "\(prefix)/usr/bin:\(prefix)/bin:"
        let env = ["PATH": "\(bin):\(bootstrapBin)/usr/bin:/bin", "HOME": inputs.home, "TMPDIR": inputs.workDirectory.appendingPathComponent("tmp").path + "/", "LANG": "C", "LC_ALL": "C"]
        let root = inputs.projectRoot.path
        let invocation = ToolInvocation(executable: executable, arguments: arguments, workingDirectory: root, environment: env)
        return try buildLog!.execute(invocation, label: label, projectRoot: root, cancellation: cancellation)
    }

    private func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func writePlist(_ value: Any, to path: String) throws {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
    }

    private func support(for product: ProjectDocument.Product) throws -> (includes: [String], libraryDirectories: [String], rpaths: [String]) {
        var includes: [String] = [], libraryDirectories: [String] = [], rpaths: [String] = []
        let prefix = inputs.bootstrap.layout.installPrefix
        for reference in product.extensionSupport ?? [] {
            guard let found = inputs.catalog.usableExtension(reference.extension), let component = found.manifest?.support?[reference.component] else {
                throw BuildFailure("\(reference.extension) (\(reference.component)) is not installed")
            }
            includes += try (component.includeDirectories ?? []).map { try ProjectFiles.resolve($0, in: found.root) }
            if let stubs = component.linkStubDirectories?[inputs.bootstrap] {
                try libraryDirectories.append(ProjectFiles.resolve(stubs, in: found.root))
            } else if component.linkStubDirectories != nil {
                throw BuildFailure("\(reference.extension) (\(reference.component)) has no link stubs for \(inputs.bootstrap.rawValue)")
            }
            rpaths += (component.rpaths?[inputs.bootstrap] ?? []).map { $0.replacingOccurrences(of: "@PREFIX@", with: prefix) }
        }
        return (includes, libraryDirectories, rpaths)
    }

    private func targetFlags(_ arch: Architecture) -> [String] {
        ["-isysroot", inputs.sdk.path, "-arch", arch.rawValue, "-mios-version-min=\(project.deploymentTarget)"]
    }

    /// SDK Swift interfaces are cached beside builds (`Builds/.swift-module-cache/`). A retargeted toolchain has no
    /// libSwiftScan, so pass `-nonlib-dependency-scanner` to avoid repeated warnings before falling back.
    private var swiftToolFlags: [String] {
        let cache = inputs.workDirectory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".swift-module-cache/\(inputs.toolchain.id)-\(inputs.sdk.id)")
        return ["-module-cache-path", cache.path] + (inputs.toolchain.version.compare("15.0", options: .numeric) != .orderedAscending ? ["-nonlib-dependency-scanner"] : [])
    }

    private func fileName(of product: ProjectDocument.Product) -> String {
        product.type == .dylib && !product.name.hasSuffix(".dylib") ? product.name + ".dylib" : product.name
    }

    // MARK: Steps

    private mutating func compile(_ product: ProjectDocument.Product, flags: [String]) throws {
        let sources = try ProjectGlob.expand(product.sources, in: inputs.projectRoot)
        guard !sources.isEmpty else { throw BuildFailure("\(product.id): the sources match no file") }
        let support = try support(for: product)
        let root = inputs.projectRoot.path
        let bootstrapDefine = "APELIN_BOOTSTRAP_\(inputs.bootstrap.rawValue.uppercased())"
        let configurationDefine = "APELIN_CONFIGURATION_\(inputs.configuration == .debug ? "DEBUG" : "RELEASE")"
        let defines: [(String, String)] = [
            ("APELIN_BUILD_ID", "\"\(inputs.buildID)\""), ("APELIN_PACKAGE_ID", "\"\(project.package.id)\""),
            ("APELIN_VERSION", "\"\(project.package.version)\""), (bootstrapDefine, "1"), (configurationDefine, "1"),
        ] + (configuration.defines ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        let headerPaths = project.language == .swift ? [] : try (product.headerSearchPaths ?? []).map { try "-I" + ProjectFiles.resolve($0, in: inputs.projectRoot) }
        var produced: [Architecture: [String]] = [:]
        for arch in architectures {
            let directory = inputs.workDirectory.appendingPathComponent("obj/\(product.id)/\(arch.rawValue)").path
            try makeDirectory(directory)
            if project.language == .swift {
                let object = directory + "/\(product.name).o"
                let argv = ["-sdk", inputs.sdk.path, "-target", "\(arch.rawValue)-apple-ios\(project.deploymentTarget)", "-wmo", "-c", "-module-name", product.name]
                    + swiftToolFlags + (product.type == .dylib || product.type == .bundle ? ["-parse-as-library"] : [])
                    + [configuration.optimization == "0" ? "-Onone" : "-O", "-debug-prefix-map", "\(root)=."] + (configuration.debugInfo ? ["-g"] : [])
                    + ["-D", bootstrapDefine, "-D", configurationDefine] + support.includes.flatMap { ["-I", $0] }
                    + (configuration.swiftFlags ?? []) + flags + sources.map(\.relative) + ["-o", object]
                try execute(tool("swiftc"), argv, label: "swiftc")
                produced[arch] = [object]
            } else {
                let base = targetFlags(arch)
                    + ["-O\(configuration.optimization)", "-Wall", "-Wextra", "-Werror=unguarded-availability-new", "-fvisibility=hidden", "-ffile-prefix-map=\(root)=.", "-fno-color-diagnostics"]
                    + (configuration.debugInfo ? ["-g"] : []) + (product.objcARC == true ? ["-fobjc-arc"] : [])
                    + defines.map { "-D\($0.0)=\($0.1)" } + ["-DAPELIN_PRODUCT_NAME=\"\(product.name)\""]
                    + headerPaths + support.includes.map { "-I" + $0 } + (configuration.cFlags ?? []) + flags
                let clang = try tool("clang")
                produced[arch] = try sources.map { source in
                    let object = directory + "/" + source.relative.replacingOccurrences(of: "/", with: "__") + ".o"
                    try execute(clang, base + ["-c", source.relative, "-o", object], label: "clang")
                    return object
                }
            }
        }
        objects[product.id] = produced
    }

    private mutating func link(_ product: ProjectDocument.Product, flags: [String]) throws {
        guard let produced = objects[product.id] else { throw BuildFailure("\(product.id): link before compile") }
        let support = try support(for: product)
        let isSwift = project.language == .swift
        let executable = try tool(isSwift ? "swiftc" : "clang")
        let extraSearch: [String] = isSwift ? [] : try (product.librarySearchPaths ?? []).map { try "-L" + ProjectFiles.resolve($0, in: inputs.projectRoot) }
            + (product.frameworkSearchPaths ?? []).map { try "-F" + ProjectFiles.resolve($0, in: inputs.projectRoot) }
        var out: [Architecture: String] = [:]
        for arch in architectures {
            let directory = inputs.workDirectory.appendingPathComponent("link/\(product.id)/\(arch.rawValue)").path
            try makeDirectory(directory)
            let binary = directory + "/" + fileName(of: product)
            let head: [String]
            if isSwift {
                let typeFlags = product.type == .dylib ? ["-emit-library", "-Xlinker", "-install_name", "-Xlinker", product.effectiveInstallName] : product.type == .bundle ? ["-Xlinker", "-bundle"] : []
                head = ["-sdk", inputs.sdk.path, "-target", "\(arch.rawValue)-apple-ios\(project.deploymentTarget)"] + swiftToolFlags + typeFlags
                    + support.libraryDirectories.flatMap { ["-L", $0, "-F", $0] } + support.rpaths.flatMap { ["-Xlinker", "-rpath", "-Xlinker", $0] }
            } else {
                let typeFlags = product.type == .dylib ? ["-dynamiclib", "-install_name", product.effectiveInstallName] : product.type == .bundle ? ["-bundle"] : []
                head = targetFlags(arch) + typeFlags + (product.objcARC == true ? ["-fobjc-arc"] : [])
                    + support.libraryDirectories.flatMap { ["-L" + $0, "-F" + $0] } + extraSearch + support.rpaths.map { "-Wl,-rpath," + $0 }
            }
            let argv = head + (product.frameworks ?? []).flatMap { ["-framework", $0] }
                + (isSwift ? [] : (product.weakFrameworks ?? []).flatMap { ["-weak_framework", $0] })
                + (product.libraries ?? []).map { "-l" + $0 } + (configuration.linkFlags ?? []) + flags + (produced[arch] ?? []) + ["-o", binary]
            try execute(executable, argv, label: "ld")
            try checkPointerSignatures(binary, arch: arch, product: product)
            out[arch] = binary
        }
        slices[product.id] = out
    }

    /// An arm64e slice linked with plain dyld opcodes (CLT 15.0 under `-undefined dynamic_lookup` or `suppress`)
    /// binds signed pointers unsigned and crashes at runtime. Refuse at link time.
    private func checkPointerSignatures(_ binary: String, arch: Architecture, product: ProjectDocument.Product) throws {
        guard arch == .arm64e else { return }
        let image = try MachOImage(contentsOfFile: binary)
        for slice in image.slices where try image.inspect(slice).dyldInfo?.dropsPointerSignatures == true {
            throw BuildFailure("\(product.id): the linker bound the \(slice.architecture) slice without pointer authentication, so it would crash when it runs. CLT 15.0's linker does this with -undefined dynamic_lookup or suppress: name each symbol left to load time with -Wl,-U,_symbol instead, or link with another toolchain.")
        }
    }

    private mutating func bundleResources(_ product: ProjectDocument.Product) throws {
        guard let infoPlist = product.infoPlist else { throw BuildFailure("\(product.id) has no infoPlist") }
        let suffix = product.type == .app ? ".app" : ".bundle"
        let bundle = inputs.workDirectory.appendingPathComponent("products/\(product.name)\(suffix)").path
        try? FileManager.default.removeItem(atPath: bundle)
        try makeDirectory(bundle)
        guard var info = try PropertyListSerialization.propertyList(from: ProjectFiles.read(infoPlist, in: inputs.projectRoot), format: nil) as? [String: Any] else {
            throw BuildFailure("\(infoPlist) is not a dictionary property list")
        }
        info["CFBundleExecutable"] = product.name
        info["CFBundleShortVersionString"] = project.package.version
        info["CFBundleVersion"] = project.package.version
        info["MinimumOSVersion"] = project.deploymentTarget
        try writePlist(info, to: bundle + "/Info.plist")
        var names: Set<String> = ["Info.plist", product.name]
        for resource in try ProjectGlob.expand(product.resources ?? [], in: inputs.projectRoot) {
            let name = (resource.relative as NSString).lastPathComponent
            guard names.insert(name).inserted else { throw BuildFailure("two resources of \(product.id) are named \(name)") }
            let target = bundle + "/" + name
            if name.hasSuffix(".plist") {
                guard let value = try? PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: resource.path)), format: nil) else {
                    throw BuildFailure("\(resource.relative) is not a property list", diagnostics: [ProjectDiagnostic(code: "plist.invalid", severity: .error, message: "not a property list", file: resource.relative)])
                }
                try writePlist(value, to: target)
            } else {
                try FileManager.default.copyItem(atPath: resource.path, toPath: target)
            }
        }
        buildLog?.write("bundled \(product.name)\(suffix) with \(names.count - 2) resource(s)")
        bundles[product.id] = bundle
    }

    private mutating func lipo(_ product: ProjectDocument.Product) throws {
        guard let built = slices[product.id] else { throw BuildFailure("\(product.id): lipo before link") }
        let destination: String
        if let bundle = bundles[product.id] {
            destination = bundle + "/" + product.name
        } else {
            try makeDirectory(inputs.workDirectory.appendingPathComponent("products").path)
            destination = inputs.workDirectory.appendingPathComponent("products/\(fileName(of: product))").path
        }
        try? FileManager.default.removeItem(atPath: destination)
        let inputsInOrder = architectures.compactMap { built[$0] }
        if inputsInOrder.count == 1 {
            try FileManager.default.copyItem(atPath: inputsInOrder[0], toPath: destination)
            buildLog?.write("one architecture: \(fileName(of: product)) is its slice")
        } else {
            try execute(tool("lipo"), ["-create"] + inputsInOrder + ["-output", destination], label: "lipo")
        }
        merged[product.id] = destination
    }

    private mutating func dsym(_ product: ProjectDocument.Product) throws {
        let binary = try mergedBinary(product.id, for: "dsym")
        let output = inputs.workDirectory.appendingPathComponent("products/\((binary as NSString).lastPathComponent).dSYM").path
        try? FileManager.default.removeItem(atPath: output)
        let result = try execute(tool("dsymutil"), [binary, "-o", output], label: "dsymutil")
        guard !result.output.contains("warning:"), !result.output.contains("error:") else {
            throw BuildFailure("dsymutil warned; the dSYM would not symbolicate: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let dwarfDirectory = output + "/Contents/Resources/DWARF"
        guard let dwarf = try FileManager.default.contentsOfDirectory(atPath: dwarfDirectory).first.map({ dwarfDirectory + "/" + $0 }) else {
            throw BuildFailure("dsymutil made no DWARF file")
        }
        let image = try MachOImage(contentsOfFile: dwarf)
        for slice in image.slices {
            guard try image.inspect(slice).segments.contains(where: { $0.name == "__DWARF" && $0.sections.contains("__debug_info") }) else {
                throw BuildFailure("the dSYM of \(product.id) has no __debug_info for \(slice.architecture): build with debugInfo")
            }
        }
        let (productUUIDs, dsymUUIDs) = try (uuids(of: binary), uuids(of: dwarf))
        guard productUUIDs == dsymUUIDs, !productUUIDs.isEmpty else {
            throw BuildFailure("the dSYM's UUIDs \(dsymUUIDs) differ from the product's \(productUUIDs)")
        }
        buildLog?.write("dSYM \((output as NSString).lastPathComponent): " + productUUIDs.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        dsyms.append(BuildProducts.DSYM(product: product.id, path: output, uuids: dsymUUIDs))
    }

    private func strip(_ product: ProjectDocument.Product, style: ProjectDocument.StripStyle) throws {
        try execute(tool("strip"), [style == .debug ? "-S" : "-x", mergedBinary(product.id, for: "strip")], label: "strip")
    }

    private func sign(_ product: ProjectDocument.Product) throws {
        let binary = try mergedBinary(product.id, for: "sign")
        let entitlements = try product.entitlements.map { try inputs.readChecked($0) }
        let identifier = (binary as NSString).lastPathComponent
        do {
            try CodeSigner.sign(fileAt: URL(fileURLWithPath: binary), options: .init(identifier: identifier, entitlements: entitlements))
        } catch {
            throw BuildFailure("signing \(identifier) failed: \(error)")
        }
        buildLog?.write("signed \(identifier) ad hoc (SHA-256)" + (product.entitlements.map { " with \($0)" } ?? ""))
    }

    private func script(id: String, interpreter: ProjectDocument.ScriptInterpreter, file: String, arguments: [String]) throws {
        guard let executable = BuildService.bootstrapExecutable(interpreter.rawValue, installRoot: inputs.installRoot) else {
            throw BuildFailure("script \(id): no \(interpreter.rawValue) in the bootstrap")
        }
        // Check the build-digest-approved bytes right before invoking the interpreter (TOCTOU remains if replaced after).
        _ = try inputs.readChecked(file)
        try execute(executable, [file] + arguments, label: "script.\(id)")
    }

    private func uuids(of path: String) throws -> [String: String] {
        try Dictionary(MachOImage(contentsOfFile: path).slices.compactMap { slice in slice.uuid.map { (slice.architecture, $0.uuidString) } }, uniquingKeysWith: { _, last in last })
    }

    private func collect(logPath: String) throws -> BuildProducts {
        let expected = Set(architectures.map(\.rawValue))
        var products: [BuildProducts.Product] = []
        for product in project.products {
            guard let binary = merged[product.id] else { continue }
            let image = try MachOImage(contentsOfFile: binary)
            let built = Set(image.slices.map(\.architecture))
            guard built == expected else { throw BuildFailure("\(product.id) has slices \(built.sorted()), not \(expected.sorted())") }
            guard image.slices.allSatisfy(\.isCodeSigned) else { throw BuildFailure("\(product.id) is not signed") }
            try products.append(BuildProducts.Product(id: product.id, type: product.type, path: bundles[product.id] ?? binary, executable: binary, digest: CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: binary))), uuids: uuids(of: binary)))
        }
        return BuildProducts(products: products, dsyms: dsyms, log: logPath)
    }
}
