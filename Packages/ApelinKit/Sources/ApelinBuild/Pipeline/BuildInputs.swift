import ApelinCore
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation

extension Bootstrap {
    init(_ bootstrap: BuildBootstrap) {
        self = bootstrap == .roothide ? .roothide : .rootless
    }

    static func resolve(installRoot: String, home: String) -> Bootstrap {
        Bootstrap(BuildBootstrap.resolve(installRoot: installRoot, home: home))
    }

    var layout: PackageLayout {
        self == .rootless ? .rootless : .roothide
    }
}

extension ProjectStore {
    func workDirectory(projectID: String, buildID: String) -> URL {
        buildsDirectory.appendingPathComponent(projectID, isDirectory: true).appendingPathComponent(buildID, isDirectory: true)
    }
}

/// Everything one build needs, resolved before the first tool runs.
struct BuildInputs: Sendable {
    var buildID: String
    var projectRoot: URL
    var project: ProjectDocument
    var configuration: ConfigurationName
    var bootstrap: Bootstrap
    var toolchain: RegisteredToolchain
    var sdk: RegisteredSDK
    var catalog: ExtensionCatalog
    var workDirectory: URL
    var installRoot: String
    var home: String
    var timestamp: Int64 = .init(Date().timeIntervalSince1970)
    /// `sha256:` of each file the checked descriptions name; nil before check. Re-reads must match these bytes.
    var checkedFiles: [String: String]?
    /// Build digest approved under Confirm; the check must match it before any step runs.
    var approvedBuildDigest: String?

    func readChecked(_ path: String) throws -> Data {
        let data = try ProjectFiles.read(path, in: projectRoot)
        guard checkedFiles == nil || checkedFiles?[path] == CanonicalJSON.sha256Tag(data) else {
            throw BuildFailure("\(path) changed after the project check; build again")
        }
        return data
    }

    static func resolve(buildID: String, projectID: String, configuration: ConfigurationName, store: ProjectStore, catalog: ExtensionCatalog, registry: EnvironmentRegistry, installRoot: String, home: String, bootstrap: Bootstrap? = nil) throws -> BuildInputs {
        let located = try store.locate(projectID)
        let project = located.project
        func require<T>(_ found: T?, kind: String, binding: ProjectDocument.Binding, digest: (T) -> String) throws -> T {
            guard let found else { throw ApelinError(.notFound, "\(kind) \(binding.id) is not registered") }
            guard digest(found) == binding.digest else { throw ApelinError(.conflict, "\(kind) \(binding.id) was registered again with other contents; rebind the project") }
            return found
        }
        let toolchain = try require(registry.toolchain(project.environment.toolchain.id), kind: "toolchain", binding: project.environment.toolchain, digest: \.digest)
        let sdk = try require(registry.sdk(project.environment.sdk.id), kind: "SDK", binding: project.environment.sdk, digest: \.digest)
        let target = bootstrap ?? .resolve(installRoot: installRoot, home: home)
        guard project.architectures[target] != nil else {
            throw ApelinError(.badRequest, "the project does not build for \(target.rawValue), which was requested; add \(target.rawValue) to the project's architectures")
        }
        return BuildInputs(buildID: buildID, projectRoot: located.root, project: project, configuration: configuration, bootstrap: target, toolchain: toolchain, sdk: sdk, catalog: catalog, workDirectory: store.workDirectory(projectID: projectID, buildID: buildID), installRoot: installRoot, home: home)
    }
}

protocol BuildReporter: Sendable {
    func stage(_ name: String, product: String?)
    func log(_ line: String)
    func diagnostic(_ diagnostic: ProjectDiagnostic)
}

struct BuildProducts: Codable, Sendable, Equatable {
    struct Product: Codable, Sendable, Equatable {
        var id: String
        var type: ProductType
        var path: String
        var executable: String
        var digest: String
        var uuids: [String: String]
    }

    struct DSYM: Codable, Sendable, Equatable {
        var product: String
        var path: String
        var uuids: [String: String]
    }

    var products: [Product]
    var dsyms: [DSYM]
    var log: String

    func product(_ id: String) -> Product? {
        products.first { $0.id == id }
    }
}

struct BuildFailure: Error, CustomStringConvertible, Sendable {
    var description: String
    var diagnostics: [ProjectDiagnostic]

    init(_ description: String, diagnostics: [ProjectDiagnostic] = []) {
        self.description = description
        self.diagnostics = diagnostics
    }
}
