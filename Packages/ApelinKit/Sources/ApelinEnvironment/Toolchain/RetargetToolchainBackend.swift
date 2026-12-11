import ApelinProtocol
import ApelinToolchain
import Foundation

/// `ToolchainBackend` backed by `Packages/ApelinToolchain`.
/// `ToolchainSource` and `ToolchainComponent` are qualified to avoid collision with `ApelinProtocol`.
public struct RetargetToolchainBackend: ToolchainBackend {
    public init() {}

    public func catalog() async throws -> [ToolchainProduct] {
        try await ToolchainCatalog().list().map(Self.product)
    }

    static func product(_ source: ApelinToolchain.ToolchainSource) throws -> ToolchainProduct {
        let release = CommandLineToolsSupport.release(source.version)
        let swift = release?.swiftSupport.map {
            SwiftToolchainRequirements(version: $0.version, minimumHost: $0.minimumHost, cpuFeatures: $0.cpuFeatures, minimumHostBasis: $0.minimumHostBasis, verifiedHosts: $0.verifiedHosts)
        }
        let compatibility = try release.map { try Self.compatibility($0.compatibility) }
        return ToolchainProduct(
            productID: source.productID, version: source.version, url: source.url.absoluteString, size: source.size,
            upstreamDigest: source.upstreamDigest, upstreamDigestAlgorithm: source.upstreamDigestAlgorithm,
            unsupportedReason: CommandLineToolsSupport.refusal(for: source.version, productID: source.productID) ?? compatibility?.unavailableReason,
            newestSDK: release?.newestSDK,
            supportsSwift: swift != nil && swift?.unavailableReason == nil,
            swiftRequirements: swift,
            swiftUnavailableReason: swift?.unavailableReason ?? (release != nil && swift == nil
                ? release?.swiftUnavailable
                ?? "Swift from Command Line Tools \(source.version) has not been adapted for Apelin; CPU instruction compatibility alone does not establish runtime compatibility."
                : nil),
            clangModuleCPUFeatures: release?.clangModuleCPUFeatures,
            compatibility: compatibility,
            reviewed: release?.sourceProductIDs.contains(source.productID) == true,
        )
    }

    /// Data-only Codable snapshots with identical wire shapes across packages.
    static func compatibility(_ value: ReleaseCompatibility) throws -> ToolchainCompatibility {
        try JSONDecoder().decode(ToolchainCompatibility.self, from: JSONEncoder().encode(value))
    }

    public func prepare(product: ToolchainProduct, components: [ToolchainComponentKind], staging: URL, output: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> PreparedToolchain {
        guard let url = URL(string: product.url) else { throw ApelinError(.badRequest, "bad package URL \(product.url)") }
        let source = ApelinToolchain.ToolchainSource(
            productID: product.productID, version: product.version, url: url, size: product.size,
            upstreamDigest: product.upstreamDigest, upstreamDigestAlgorithm: product.upstreamDigestAlgorithm,
        )
        let manifest = try await ToolchainSetup().run(
            source: source, components: Self.components(components), staging: staging, output: output,
            progress: { progress(Self.progress($0)) },
        )
        return try PreparedToolchain(
            id: manifest.id, product: product, components: components, tree: output, files: manifest.files,
            installRelativePath: manifest.installRelativePath, manifest: JSONEncoder().encode(manifest), retargetScheme: manifest.retargetSchemeVersion,
        )
    }

    public func installAndValidate(
        _ prepared: PreparedToolchain, installRoot: URL, sdk: URL, journal: URL, scratch: URL,
        install: @escaping ToolchainInstallStep, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void,
    ) async throws -> [ToolchainSelfTestResult] {
        let manifest = try JSONDecoder().decode(ToolchainManifest.self, from: prepared.manifest)
        do {
            let ready = try await ToolchainSetup().installAndValidate(
                manifest: manifest, tree: prepared.tree, installRoot: installRoot, sdk: sdk, journal: journal, scratch: scratch,
                install: { _, _, _ in try await install(prepared) }, progress: { progress(Self.progress($0)) },
            )
            return ready.selfTests.map(Self.result)
        } catch {
            // Surface failed self-test details left in the journal.
            let record = journal.appendingPathComponent(manifest.id + ".json")
            if let data = FileManager.default.contents(atPath: record.path),
               let failed = try? JSONDecoder().decode(ToolchainManifest.self, from: data), !failed.selfTests.isEmpty
            {
                let cases = failed.selfTests.filter { !$0.passed }.map { "\($0.language)/\($0.architecture): \($0.detail)" }
                throw ApelinError(.internal, "\(error); failed: \(cases.joined(separator: "; "))")
            }
            throw error
        }
    }

    public func exportTree(installed: URL, into destination: URL) throws -> PreparedToolchain {
        do { return try Self.prepared(ToolchainTransfer.exportCopy(installed: installed, to: destination), tree: destination) }
        catch let error as ApelinError { throw error }
        catch { throw ApelinError(.conflict, String(describing: error)) }
    }

    public func importTree(_ tree: URL) throws -> PreparedToolchain {
        do { return try Self.prepared(ToolchainTransfer.verifyImported(tree), tree: tree) }
        catch let error as ApelinError { throw error }
        catch { throw ApelinError(.badRequest, String(describing: error)) }
    }

    public func importRefusal(_ toolchain: TransferToolchain) -> String? {
        ToolchainTransfer.refusal(
            version: toolchain.record.version, productID: toolchain.productID, sourceSHA256: toolchain.sourceSHA256,
            scheme: toolchain.retargetScheme, swift: toolchain.record.components.contains { $0.kind == .swift },
        )
    }

    static func prepared(_ manifest: ToolchainManifest, tree: URL) throws -> PreparedToolchain {
        try PreparedToolchain(
            id: manifest.id, product: product(manifest.source),
            components: manifest.components.contains(.swift) ? [.c, .swift] : [.c],
            tree: tree, files: manifest.files, installRelativePath: manifest.installRelativePath,
            manifest: JSONEncoder().encode(manifest), retargetScheme: manifest.retargetSchemeVersion,
        )
    }

    public func selfTest(installed: URL, sdk: URL, scratch: URL, progress: @escaping @Sendable (ToolchainBackendProgress) -> Void) async throws -> [ToolchainSelfTestResult] {
        try await ToolchainSelfTest().run(toolchain: installed, sdk: sdk, scratch: scratch, progress: { progress(Self.progress($0)) }).map(Self.result)
    }

    static func components(_ kinds: [ToolchainComponentKind]) -> Set<ApelinToolchain.ToolchainComponent> {
        kinds.contains(.swift) ? [.base, .swift] : [.base]
    }

    static func progress(_ p: ToolchainProgress) -> ToolchainBackendProgress {
        ToolchainBackendProgress(stage: p.stage.rawValue, completed: p.completedBytes, total: p.totalBytes, detail: p.detail)
    }

    static func result(_ t: ToolchainTestResult) -> ToolchainSelfTestResult {
        ToolchainSelfTestResult(language: t.language, architecture: t.architecture, passed: t.passed, detail: t.detail, seconds: t.seconds)
    }
}
