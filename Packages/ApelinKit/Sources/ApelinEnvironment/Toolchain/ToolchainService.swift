import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation

/// Toolchain catalog, setup, transfer import, removal, and self-test.
public struct ToolchainService: Sendable {
    static let runningJobs = Locked<Set<String>>([])

    public let layout: EnvironmentLayout
    public let backend: any ToolchainBackend
    let projects: ProjectLocator
    let sdks: SDKStore
    let supplier: any SDKSupplier

    public init(layout: EnvironmentLayout, backend: any ToolchainBackend, supplier: (any SDKSupplier)? = nil) {
        self.layout = layout; self.backend = backend
        projects = ProjectLocator(layout: layout)
        sdks = SDKStore(layout: layout)
        self.supplier = supplier ?? SourceSDKSupplier(layout: layout)
    }

    /// Updates only the registry default, never any project's bound toolchain.
    public func setDefault(id: String) throws {
        var registry = ToolchainRegistry.load(layout)
        guard registry.toolchains.contains(where: { $0.id == id }) else {
            throw ApelinError(.notFound, "The toolchain is no longer registered on this device.")
        }
        guard registry.defaultID != id else { return }
        registry.defaultID = id
        try registry.save(layout)
    }

    public func status(activeTasks: [TaskHandle]) -> ToolchainStatusResponse {
        let registry = ToolchainRegistry.load(layout)
        let toolchains = registry.toolchains.map { record -> ToolchainRecord in
            var record = record
            if record.path != nil, !Self.exists(record.path) {
                record.components = record.components.map { var c = $0; c.problem = "not found at its installed path"; return c }
            }
            return record
        }
        return ToolchainStatusResponse(toolchains: toolchains, defaultID: registry.defaultID, activeTasks: activeTasks)
    }

    public func catalog() async throws -> ToolchainCatalogResponse {
        let signing = HostSigning.toolchainRefusal(installRoot: layout.installRoot)
        let products = try await backend.catalog()
            .filter { $0.reviewed != false }
            .sorted { Self.versionOrder($1.version, $0.version) }
            .map {
                ToolchainCatalogProduct(
                    productID: $0.productID, version: $0.version, size: $0.size,
                    unsupportedReason: signing ?? $0.unsupportedReason ?? $0.compatibility?.unavailableReason ?? HostCPU.toolchainRefusal,
                    newestSDK: $0.newestSDK, supportsSwift: $0.supportsSwift, swiftRequirements: $0.swiftRequirements,
                    swiftUnavailableReason: $0.swiftUnavailableReason, clangModuleCPUFeatures: $0.clangModuleCPUFeatures, compatibility: $0.compatibility,
                )
            }
        return ToolchainCatalogResponse(products: products)
    }

    public var hasSwift: Bool {
        ToolchainRegistry.load(layout).toolchains.contains { $0.components.contains { $0.kind == .swift && $0.selfCheckPassed == true } }
    }

    // MARK: Setup & Import

    public struct PreparedSetup: Sendable { public var request: ToolchainSetupRequest }

    public func prepare(_ request: ToolchainSetupRequest) throws -> PreparedSetup {
        try checkHost()
        guard case .appleCatalog = request.source else {
            throw ApelinError(.badRequest, "setting up a toolchain from a package file is not supported yet; use appleCatalog")
        }
        guard !request.components.isEmpty, request.components.contains(.c) else { throw ApelinError(.badRequest, "the C component is required") }
        try checkSDKAvailability()
        return PreparedSetup(request: request)
    }

    public func setup(_ prepared: PreparedSetup, taskID: TaskID, installer: any PackageInstaller, reporter: TaskReporter) async throws -> ToolchainRecord {
        let request = prepared.request
        reporter.stage("downloading")
        let catalog = try await backend.catalog()
        let product: ToolchainProduct
        if case let .appleCatalog(productID?) = request.source {
            guard let match = catalog.first(where: { $0.productID == productID }) else { throw ApelinError(.notFound, "Apple's catalog has no product \(productID)") }
            product = match
        } else {
            guard let newest = catalog.filter({ $0.unsupportedReason == nil }).sorted(by: { Self.versionOrder($0.version, $1.version) }).last else {
                throw ApelinError(.notFound, "Apple's catalog lists no Command Line Tools that Apelin can set up")
            }
            product = newest
        }
        try checkProduct(product, swift: request.components.contains(.swift), forImport: false)
        try reporter.checkCancelled()
        let components = Array(Set(request.components)).sorted { $0.rawValue < $1.rawValue }
        return try await installPreparedTree(product: product, components: components, imported: nil, taskID: taskID, installer: installer, reporter: reporter)
    }

    /// Installs a verified transferred toolchain tree through the same SDK, packaging, bridge, and self-test pipeline as setup.
    func importPrepared(_ tree: PreparedToolchain, taskID: TaskID, installer: any PackageInstaller, reporter: TaskReporter) async throws -> ToolchainRecord {
        try checkHost()
        try checkProduct(tree.product, swift: tree.components.contains(.swift), forImport: true)
        if ToolchainRegistry.load(layout).toolchains.contains(where: { $0.id == tree.id }) {
            throw ApelinError(.conflict, "This toolchain is already set up on this device.")
        }
        try checkSDKAvailability()
        return try await installPreparedTree(product: tree.product, components: tree.components, imported: tree, taskID: taskID, installer: installer, reporter: reporter)
    }

    private func installPreparedTree(
        product: ToolchainProduct, components: [ToolchainComponentKind], imported: PreparedToolchain?,
        taskID: TaskID, installer: any PackageInstaller, reporter: TaskReporter,
    ) async throws -> ToolchainRecord {
        let isImport = imported != nil
        let key = imported.map { "import-" + $0.id } ?? Self.jobKey(product: product, components: components)
        let busyMessage = isImport
            ? "This toolchain is already being imported. Wait for that import to finish."
            : "Command Line Tools \(product.version) is already being set up with these components. Wait for that setup to finish."
        guard Self.runningJobs.withLock({ $0.insert(key).inserted }) else { throw ApelinError(.conflict, busyMessage) }
        defer { Self.runningJobs.withLock { _ = $0.remove(key) } }

        let directory = layout.toolchainJobs.appendingPathComponent(key, isDirectory: true)
        try layout.make(directory)
        let jobURL = directory.appendingPathComponent("job.json")
        var job = ((try? JSONFile.read(ToolchainJob.self, at: jobURL)) ?? nil)
            ?? ToolchainJob(key: key, productID: product.productID, components: components, stage: isImport ? "reading" : "downloading", taskID: taskID.rawValue, updated: Date())
        if job.taskID != taskID.rawValue {
            reporter.emit("resumed", .object(["stage": .string(job.stage), "previousTask": .string(job.taskID)]))
            job.taskID = taskID.rawValue
        }
        job.failure = nil
        if let imported {
            job.toolchainID = imported.id
        }
        let journal = JobJournal(job: job, url: jobURL)
        journal.save()

        let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
        let journalFolder = directory.appendingPathComponent("journal", isDirectory: true)
        try layout.make(scratch)
        try layout.make(journalFolder)

        let throttle = ProgressThrottle()
        let progress: @Sendable (ToolchainBackendProgress) -> Void = { update in
            guard update.stage != "ready" else { return } // `ready` is emitted only after registration succeeds.
            if journal.enter(update.stage) {
                reporter.stage(update.stage)
            }
            if throttle.shouldEmit() {
                reporter.progress(update.stage, completed: update.completed, total: update.total, detail: update.detail.isEmpty ? nil : update.detail)
            }
        }

        let installs = Locked<String?>(nil)
        var previous: ToolchainRecord?, artifactPath: String?
        defer {
            if let artifactPath {
                try? FileManager.default.removeItem(atPath: artifactPath)
            }
        }

        do {
            let sdkRecord = try await resolveSDK(
                for: product, swift: components.contains(.swift),
                staging: directory.appendingPathComponent("sdk", isDirectory: true),
                journal: journal, reporter: reporter, resumeStage: isImport ? "packaging" : "downloading",
            )
            try reporter.checkCancelled()
            guard let installRoot = CanonicalPath.resolve(layout.installRoot) else {
                throw ApelinError(.unavailable, "the install root \(layout.installRoot) does not resolve")
            }
            guard let sdk = CanonicalPath.resolve(sdkRecord.path) else {
                throw ApelinError(.notFound, "The files for SDK \(sdkRecord.id) are missing. Remove the SDK and import it again.")
            }

            let tree: PreparedToolchain
            if let imported {
                tree = imported
            } else {
                let staging = directory.appendingPathComponent("staging", isDirectory: true)
                let output = directory.appendingPathComponent("output", isDirectory: true)
                try layout.make(staging)
                tree = try await backend.prepare(product: product, components: components, staging: staging, output: output, progress: progress)
                try reporter.checkCancelled()
                if let earlier = journal.toolchainID, earlier != tree.id {
                    try await releaseEarlierTree(earlier, journal: journal, installer: installer, reporter: reporter)
                }
                journal.toolchainID = tree.id
            }

            if journal.enter("packaging") {
                reporter.stage("packaging")
            }
            let artifact = try ToolchainPackager(layout: layout).package(tree)
            artifactPath = artifact.path
            reporter.emit("artifact", encoding: artifact)

            // Reuse an install only when the bridge has a record of it so removal stays possible.
            previous = ToolchainRegistry.load(layout).toolchains.first { $0.id == tree.id }
            let remembered = journal.installationID ?? previous?.installationID
            let finish: @Sendable (TaskHandle) async throws -> InstallResult = { handle in
                do {
                    let result = try await installer.finishInstall(handle, reporter: reporter)
                    journal.installationID = result.installationID
                    journal.installTaskID = nil
                    return result
                } catch let error as ApelinError where error.code == .unavailable {
                    throw error // Still running on the host; keep installTaskID for the next run.
                } catch {
                    journal.installTaskID = nil
                    throw error
                }
            }
            let install: @Sendable () async throws -> Void = {
                if journal.enter("installing") {
                    reporter.stage("installing")
                }
                // Settled so a cancel waits for irisind's answer rather than abandoning an install.
                let result = try await Self.settled {
                    if let pending = journal.installTaskID {
                        reporter.emit("installResumed", .object(["installTask": .string(pending)]))
                        do { return try await finish(TaskHandle(taskID: TaskID(pending), kind: .install)) }
                        catch let error as ApelinError where error.code == .unavailable { throw error }
                        catch { reporter.warning("the earlier install task \(pending) did not install (\(error)); installing again") }
                    }
                    let handle = try await installer.startInstall(artifact)
                    journal.installTaskID = handle.taskID.rawValue
                    return try await finish(handle)
                }
                installs.value = result.installationID
                guard result.packageID == artifact.packageID else {
                    throw ApelinError(.internal, "the bridge installed \(result.packageID), not \(artifact.packageID)")
                }
            }
            if remembered == nil || journal.installTaskID != nil {
                try await install()
            }

            let selfTests = try await backend.installAndValidate(
                tree, installRoot: URL(fileURLWithPath: installRoot, isDirectory: true),
                sdk: URL(fileURLWithPath: sdk, isDirectory: true), journal: journalFolder, scratch: scratch,
                install: { _ in
                    guard installs.value == nil else {
                        throw ApelinError(.internal, "irisind installed \(artifact.packageID), but the bytes under \(tree.installRelativePath) are not the package's")
                    }
                    try await install()
                },
                progress: progress,
            )
            try reporter.checkCancelled()

            let path = installRoot + "/" + tree.installRelativePath
            let record = try register(
                tree, artifact: artifact, path: CanonicalPath.resolve(path) ?? path,
                selfTests: selfTests, installationID: installs.value ?? remembered, selfTestSDK: sdkRecord.version,
            )
            if !isImport, journal.enter("ready") {
                reporter.stage("ready")
            }
            try? FileManager.default.removeItem(at: directory)
            return record
        } catch {
            let cancelled = reporter.isCancelled || error is CancellationError || (error as? ApelinError)?.code == .cancelled
            // Nothing installed here outlives failure unregistered.
            let clean = await rollBack(installs, previous: previous, journal: journal, installer: installer, reporter: reporter)
            if cancelled || isImport, clean, journal.installTaskID == nil {
                try? FileManager.default.removeItem(at: directory)
            } else {
                journal.fail(String(describing: error))
            }
            throw error
        }
    }

    // MARK: Removal & Self-test

    public func prepareRemoval(_ request: ToolchainRemoveRequest) throws -> ToolchainRecord {
        let record = try registered(request.id)
        let users = projects.projects(usingToolchain: record.id)
        guard users.isEmpty else {
            throw ApelinError(.conflict, "\(record.id) is used by \(users.joined(separator: ", ")). Move these projects to another toolchain first.")
        }
        guard record.installationID != nil else {
            throw ApelinError(.conflict, "Apelin has no install record for \(record.id). Remove its package with your preferred package manager.")
        }
        return record
    }

    public func remove(_ record: ToolchainRecord, installer: any PackageInstaller, reporter: TaskReporter) async throws {
        reporter.stage("removing")
        if let installationID = record.installationID {
            do {
                try await Self.settled { try await installer.remove(installationID: installationID, reporter: reporter) }
            } catch let error as ApelinError where [.conflict, .notFound].contains(error.code) && !Self.exists(record.path) {
                reporter.warning("\(record.id) was already removed outside Apelin (\(error.message)); unregistering it")
            }
        }
        var registry = ToolchainRegistry.load(layout)
        registry.toolchains.removeAll { $0.id == record.id }
        if registry.defaultID == record.id {
            registry.defaultID = registry.toolchains.last?.id
        }
        try registry.save(layout)
    }

    public func prepareSelfTest(_ request: ToolchainSelfTestRequest) throws -> ToolchainRecord {
        let record = try registered(request.id)
        guard Self.exists(record.path) else {
            throw ApelinError(.conflict, "The files for \(record.id) are missing. Remove the toolchain and set it up again.")
        }
        return record
    }

    public func selfTest(_ record: ToolchainRecord, taskID: TaskID, reporter: TaskReporter) async throws -> ToolchainRecord {
        reporter.stage("validating")
        let registered = sdks.list()
        let sdk: SDKRecord
        if let version = record.selfTestSDK, let match = registered.first(where: { $0.version == version }) {
            sdk = match
        } else {
            let productID = record.origin?.split(separator: " ").first.map(String.init)
            guard let product = try await backend.catalog().first(where: { $0.productID == productID }) else {
                throw ApelinError(.notFound, "Apple's catalog no longer lists \(productID ?? record.id) to pick an SDK for")
            }
            sdk = try Self.selfTestSDK(for: product, among: registered, swift: record.components.contains { $0.kind == .swift })
        }
        let directory = layout.staging.appendingPathComponent("selftest-" + taskID.rawValue, isDirectory: true)
        let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
        try layout.make(scratch)
        defer { try? FileManager.default.removeItem(at: directory) }

        let throttle = ProgressThrottle()
        let results = try await backend.selfTest(
            installed: URL(fileURLWithPath: record.path ?? "", isDirectory: true),
            sdk: URL(fileURLWithPath: sdk.path, isDirectory: true), scratch: scratch,
            progress: {
                if throttle.shouldEmit() {
                    reporter.progress("validating", completed: $0.completed, total: $0.total, detail: $0.detail.isEmpty ? nil : $0.detail)
                }
            },
        )
        try reporter.checkCancelled()

        var registry = ToolchainRegistry.load(layout)
        guard let index = registry.toolchains.firstIndex(where: { $0.id == record.id }) else {
            throw ApelinError(.notFound, "\(record.id) was removed while it was being tested")
        }
        registry.toolchains[index].selfTests = results
        registry.toolchains[index].selfTestSDK = sdk.version
        try registry.save(layout)
        for test in results where !test.passed {
            reporter.warning("The \(test.language) self-test failed on \(test.architecture).")
        }
        return registry.toolchains[index]
    }

    // MARK: Rollback, registration & helpers

    private func registered(_ id: String) throws -> ToolchainRecord {
        guard let record = ToolchainRegistry.load(layout).toolchains.first(where: { $0.id == id }) else {
            throw ApelinError(.notFound, "no toolchain \(id.debugDescription)")
        }
        return record
    }

    private func checkHost() throws {
        // Nothing Apelin signs runs on roothide Bootstrap, and the tools target M1 CPU features.
        if let refusal = HostSigning.toolchainRefusal(installRoot: layout.installRoot) ?? HostCPU.toolchainRefusal {
            throw ApelinError(.unavailable, refusal)
        }
    }

    private func checkSDKAvailability() throws {
        guard !sdks.list().isEmpty || supplier.hasEnabledSource else {
            throw ApelinError(.badRequest, "Import an SDK first. Apelin tests each new toolchain against an SDK.")
        }
    }

    private func checkProduct(_ product: ToolchainProduct, swift: Bool, forImport: Bool) throws {
        if let reason = product.unsupportedReason ?? product.compatibility?.unavailableReason {
            throw ApelinError(.badRequest, reason)
        }
        if swift, product.supportsSwift == false {
            let fallback = forImport
                ? "Swift from Command Line Tools \(product.version) is not available on this device."
                : "Swift is not available with Command Line Tools \(product.version). Choose a release marked for Swift, or set it up without Swift."
            throw ApelinError(.badRequest, product.swiftUnavailableReason ?? fallback)
        }
    }

    func rollBack(_ installs: Locked<String?>, previous: ToolchainRecord?, journal: JobJournal, installer: any PackageInstaller, reporter: TaskReporter) async -> Bool {
        guard let installationID = installs.value ?? journal.installationID else { return true }
        if let ownerID = previous?.id ?? journal.toolchainID, (try? handOff(installationID, to: ownerID, ignoreSaveError: true)) == true {
            journal.installationID = nil
            return true
        }
        do {
            try await Self.settled { try await installer.remove(installationID: installationID, reporter: reporter) }
            journal.installationID = nil
            return true
        } catch {
            reporter.warning("the toolchain package this setup installed could not be removed (\(error)); setting it up again picks it up")
            return false
        }
    }

    /// Releases an install left in `job.json` for a different tree ID (e.g. an earlier retarget scheme).
    func releaseEarlierTree(_ earlier: String, journal: JobJournal, installer: any PackageInstaller, reporter: TaskReporter) async throws {
        if let pending = journal.installTaskID {
            do {
                let result = try await Self.settled { try await installer.finishInstall(TaskHandle(taskID: TaskID(pending), kind: .install), reporter: reporter) }
                journal.installationID = result.installationID
            } catch let error as ApelinError where error.code == .unavailable { throw error }
            catch {}
            journal.installTaskID = nil
        }
        guard let installationID = journal.installationID else { return }
        if try !handOff(installationID, to: earlier) {
            try await Self.settled { try await installer.remove(installationID: installationID, reporter: reporter) }
        }
        journal.installationID = nil
    }

    private func handOff(_ installationID: String, to toolchainID: String, ignoreSaveError: Bool = false) throws -> Bool {
        var registry = ToolchainRegistry.load(layout)
        guard let index = registry.toolchains.firstIndex(where: { $0.id == toolchainID }) else { return false }
        registry.toolchains[index].installationID = installationID
        if ignoreSaveError {
            try? registry.save(layout)
        } else {
            try registry.save(layout)
        }
        return true
    }

    func register(
        _ tree: PreparedToolchain, artifact: LocalArtifact, path: String,
        selfTests: [ToolchainSelfTestResult], installationID: String?, selfTestSDK: String,
    ) throws -> ToolchainRecord {
        var registry = ToolchainRegistry.load(layout)
        // Language is the first word: `Swift dylib` and `Swift async` count as Swift.
        let passed = { (languages: Set<String>) -> Bool in
            let cases = selfTests.filter { languages.contains(String($0.language.lowercased().split(separator: " ").first ?? "")) }
            return !cases.isEmpty && cases.allSatisfy(\.passed)
        }
        let components = tree.components.map { kind -> ToolchainComponent in
            switch kind {
            case .c: return ToolchainComponent(kind: .c, selfCheckPassed: passed(["c", "c++", "objc", "objective-c"]))
            case .swift:
                let ok = passed(["swift"])
                return ToolchainComponent(kind: .swift, selfCheckPassed: ok, problem: ok ? nil : "Swift did not pass its self-test")
            case .auxiliary: return ToolchainComponent(kind: .auxiliary, selfCheckPassed: nil)
            }
        }
        guard components.first(where: { $0.kind == .c })?.selfCheckPassed == true else {
            throw ApelinError(.internal, "The toolchain did not pass its C self-test, so it was not added.")
        }
        guard let installationID else { throw ApelinError(.internal, "Apelin has no install record for this toolchain, so it was not added. Try again.") }
        let record = ToolchainRecord(
            id: tree.id, version: tree.product.version, components: components, path: path,
            packageID: artifact.packageID, contentDigest: Self.contentDigest(tree.files), fileCount: tree.files.count,
            selfTests: selfTests, installationID: installationID, origin: "\(tree.product.productID) \(tree.product.url)",
            newestSDK: tree.product.newestSDK, selfTestSDK: selfTestSDK, swiftRequirements: tree.product.swiftRequirements,
            clangModuleCPUFeatures: tree.product.clangModuleCPUFeatures, compatibility: tree.product.compatibility, retargetScheme: tree.retargetScheme,
        )
        registry.toolchains.removeAll { $0.id == record.id }
        registry.toolchains.append(record)
        let currentDefault = registry.toolchains.first { $0.id == registry.defaultID }
        if registry.defaultID == nil || currentDefault.map(record.supersedes) == true {
            registry.defaultID = record.id
        }
        try registry.save(layout)
        return record
    }

    static func jobKey(product: ToolchainProduct, components: [ToolchainComponentKind]) -> String {
        let text = ([product.productID, product.url] + components.map(\.rawValue)).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func settled<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task { try await body() }.value
    }

    /// True if at least one regular file exists below `path` (roothide leaves empty dirs with `.jbroot` links on removal).
    static func exists(_ path: String?) -> Bool {
        guard let path else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return false }
        guard isDirectory.boolValue else { return true }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [], errorHandler: { _, _ in true }) else { return true }
        for case let url as URL in walk where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            return true
        }
        return false
    }

    static func contentDigest(_ files: [String: String]) -> String {
        var hash = SHA256()
        for (path, digest) in files.sorted(by: { $0.key < $1.key }) {
            hash.update(data: Data("\(path) \(digest)\n".utf8))
        }
        return TransferDigest.hex(hash.finalize())
    }

    static func versionOrder(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: ".").map { Int($0) ?? 0 }, right = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0 ..< max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0, b = index < right.count ? right[index] : 0
            if a != b {
                return a < b
            }
        }
        return false
    }
}
