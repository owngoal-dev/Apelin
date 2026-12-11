import Darwin
import Foundation

public struct ToolchainSetup: Sendable {
    /// Scheme 3 adds exec'd siblings (otool-classic, ranlib); scheme 2 added libclang_rt.ios.a and Swift.
    public static let schemeVersion = 3
    public static let readableSchemes = 2 ... schemeVersion
    public static let defaultMinimumOS = "16.0"
    public let minimumOS: String
    public let limits: ToolchainArchiveLimits
    public init(minimumOS: String = Self.defaultMinimumOS, limits: ToolchainArchiveLimits = .init()) {
        self.minimumOS = minimumOS; self.limits = limits
    }

    public func run(
        source: ToolchainSource, components: Set<ToolchainComponent> = [.base],
        staging: URL, output: URL, progress: @escaping ToolchainProgressHandler = { _ in },
    ) async throws -> ToolchainManifest {
        if let reason = CommandLineToolsSupport.refusal(for: source.version, productID: source.productID) {
            throw ToolchainFailure(reason)
        }
        let release = CommandLineToolsSupport.release(source.version)!
        if let reason = release.compatibility.hostRefusal {
            throw ToolchainFailure(reason)
        }
        guard components.contains(.base) else { throw ToolchainFailure("The base component is required. Add it to the selected components.") }
        if components.contains(.swift) {
            guard release.swift else {
                throw ToolchainFailure(release.swiftUnavailable ??
                    "Swift is not available with Command Line Tools \(source.version) yet: only "
                    + CommandLineToolsSupport.releases.filter(\.swift).map(\.version).joined(separator: ", ")
                    + " passed the Swift self-test. Set this one up without Swift, or pick that release.")
            }
            if let reason = release.swiftSupport?.hostRefusal {
                throw ToolchainFailure(reason)
            }
        }
        let version = try Self.encodedVersion(minimumOS)
        try directory(staging)
        let staging = try canonical(staging)
        let lock = open(staging.appendingPathComponent("task.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw ToolchainFailure("Unable to start the toolchain setup. Try again.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ToolchainFailure("This toolchain setup is already running. Wait for it to finish.") }

        let request = Request(source: source, components: components, minimumOS: minimumOS, scheme: Self.schemeVersion)
        let identity = staging.appendingPathComponent("request.json")
        if FileManager.default.fileExists(atPath: identity.path) {
            var staged = try JSONDecoder().decode(Request.self, from: Data(contentsOf: identity))
            let same = staged == request
            // Keep a verified download staged under an earlier scheme; extraction/adaptation re-run below.
            guard same || (staged.scheme < request.scheme && { staged.scheme = request.scheme; return staged == request }()) else {
                throw ToolchainFailure("The staging folder belongs to another setup request.")
            }
            if !same {
                try writeJSON(request, to: identity)
            }
        } else {
            try writeJSON(request, to: identity)
        }

        func stage(_ value: ToolchainStage) throws {
            try Task.checkCancellation()
            try writeJSON(value, to: staging.appendingPathComponent("stage.json"))
            progress(.init(stage: value, completedBytes: 0, totalBytes: nil, detail: value.rawValue))
        }

        try stage(.downloading)
        let package = try await ResumableDownload.run(source, in: staging, progress: progress)
        let digest = try digestFile(package)
        guard release.sources[source.productID] == digest else {
            throw ToolchainFailure("The downloaded Apple package differs from the reviewed source for Command Line Tools \(source.version).")
        }
        let id = Self.identity(sourceSHA256: digest, minimumOS: minimumOS, components: components)
        if let old = try? JSONDecoder().decode(ToolchainManifest.self, from: Data(contentsOf: output.appendingPathComponent("manifest.json"))) {
            guard old.id != id else { try Self.verify(old, at: output); return old }
            if old.retargetSchemeVersion < Self.schemeVersion, old.sourceSHA256 == digest, old.minimumOS == minimumOS, old.components == components {
                try FileManager.default.removeItem(at: output)
            }
        }
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw ToolchainFailure("The output folder already exists and does not match this toolchain.")
        }
        let extracted = staging.appendingPathComponent("extracted"), adapted = staging.appendingPathComponent("adapted")
        for path in [extracted, adapted] where FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        do {
            try stage(.extracting)
            try PackageArchive(limits: limits).extract(package, to: extracted)
            let clt = try Self.findCLT(extracted)
            try stage(.adapting)
            var closure = DependencyClosure(root: clt, components: components)
            let files = try closure.select(), links = try closure.links(selected: files)
            let renames = components.contains(.swift) ? release.swiftImportRenames : [:]
            try directory(adapted)
            for (relative, sourceFile) in files.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                try autoreleasepool {
                    let target = adapted.appendingPathComponent(relative)
                    try directory(target.deletingLastPathComponent())
                    let data = try Data(contentsOf: sourceFile, options: .mappedIfSafe)
                    let magic = data.count >= 4 ? try data.u32(0) : 0
                    if !relative.hasPrefix("usr/lib/clang/"), magic == 0xFEED_FACF || magic == 0xBEBA_FECA {
                        var image = try MachOImage(data)
                        let rpaths = try image.rpaths
                        _ = try image.weakenLoads(of: release.weakSystemLibraries)
                        _ = try image.renameImports(renames)
                        try image.retarget(minimumOS: version) { name, kind in
                            switch kind {
                            case 0xD: return "@rpath/" + (relative as NSString).lastPathComponent
                            case 0x8000_001C: return "@loader_path"
                            default:
                                guard let dep = try closure.resolve(name, loader: relative, rpaths: rpaths) else { return MachOImage.flattened(name) }
                                guard files[dep] != nil else { throw ToolchainFailure("The toolchain is missing a required file: \(dep).") }
                                return DependencyClosure.relativeReference(from: relative, to: dep)
                            }
                        }
                        try image.signed(identifier: target.lastPathComponent).write(to: target, options: .atomic)
                        try setMode(0o755, at: target)
                    } else {
                        try FileManager.default.copyItem(at: sourceFile, to: target)
                    }
                    progress(.init(stage: .adapting, completedBytes: 0, totalBytes: nil, detail: relative))
                }
            }
            try writeLinks(links, in: adapted)
            // swiftc passes `-L usr/lib/swift/iphoneos` to ld; keep an empty folder so ld does not warn.
            if components.contains(.swift) {
                try directory(adapted.appendingPathComponent("usr/lib/swift/iphoneos"))
            }
            try stage(.packaging)
            // Ensure mobile can traverse the root-owned installed tree.
            try setMode(0o755, at: adapted)
            let dirs = FileManager.default.enumerator(at: adapted, includingPropertiesForKeys: [.isDirectoryKey])
            while let path = dirs?.nextObject() as? URL {
                if try path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    try setMode(0o755, at: path)
                }
            }
            let relatives = Array(files.keys)
            let digests = try Dictionary(uniqueKeysWithValues: zip(relatives, concurrentMap(relatives) { try digestFile(adapted.appendingPathComponent($0)) }))
            let manifest = ToolchainManifest(
                id: id, sourceSHA256: digest, minimumOS: minimumOS, source: source, retargetSchemeVersion: Self.schemeVersion,
                components: components, files: digests, links: links.isEmpty ? nil : links,
                stage: .packaging, selfTests: [], newestSDK: release.newestSDK, swiftSupport: release.swiftSupport,
                clangModuleCPUFeatures: release.clangModuleCPUFeatures, compatibility: release.compatibility,
            )
            try writeJSON(manifest, to: adapted.appendingPathComponent("manifest.json"))
            let parent = try canonical(output.deletingLastPathComponent())
            guard !contained(parent, in: extracted), !contained(parent, in: adapted) else { throw ToolchainFailure("Output is inside an intermediate tree") }
            try FileManager.default.moveItem(at: adapted, to: parent.appendingPathComponent(output.lastPathComponent))
            try FileManager.default.removeItem(at: extracted)
            return manifest
        } catch {
            try? writeJSON(String(describing: error), to: staging.appendingPathComponent("failure.json"))
            throw error
        }
    }

    public static func verify(_ manifest: ToolchainManifest, at root: URL) throws {
        try validateIdentity(manifest)
        let root = try canonical(root), files = manifest.files.sorted { $0.key < $1.key }
        for (relative, _) in files {
            try checkPlainPath(relative)
        }
        _ = try concurrentMap(files) { relative, digest in
            let file = try canonical(root.appendingPathComponent(relative))
            guard contained(file, in: root), try matchesToolchainDigest(file, expected: digest) else {
                throw ToolchainFailure("The toolchain file failed its integrity check: \(relative). Set up the toolchain again.")
            }
        }
        for (relative, target) in manifest.links ?? [:] {
            guard resolveRelative(target, from: relative) != nil, (try? checkPlainPath(relative)) != nil else {
                throw ToolchainFailure("The toolchain manifest lists an invalid link. Set up the toolchain again.")
            }
            let link = root.appendingPathComponent(relative)
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == target, try contained(canonical(link), in: root) else {
                throw ToolchainFailure("The toolchain link has changed: \(relative). Set up the toolchain again.")
            }
        }
    }

    /// Revalidates against the supplied SDK on every call; checks cancellation only after install settles.
    public func installAndValidate(
        manifest: ToolchainManifest, tree: URL, installRoot: URL, sdk: URL, journal: URL, scratch: URL,
        install: @Sendable (URL, ToolchainManifest, URL) async throws -> Void,
        progress: @escaping ToolchainProgressHandler = { _ in },
    ) async throws -> ToolchainManifest {
        try Self.validateIdentity(manifest)
        let destination = try canonical(installRoot).appendingPathComponent(manifest.installRelativePath)
        try directory(journal)
        let record = journal.appendingPathComponent(manifest.id + ".json")
        var result = manifest
        result.stage = .installing; try writeJSON(result, to: record)
        progress(.init(stage: .installing, completedBytes: 0, totalBytes: nil, detail: manifest.id))
        if (try? Self.verify(manifest, at: destination)) == nil {
            try Self.verify(manifest, at: tree)
            try await install(tree, manifest, destination)
        }
        try Task.checkCancellation()
        try Self.verify(manifest, at: destination)
        result.stage = .validating; try writeJSON(result, to: record)
        result.selfTests = try await ToolchainSelfTest().run(toolchain: destination, sdk: sdk, scratch: scratch, progress: progress)
        guard !result.selfTests.isEmpty, result.selfTests.allSatisfy(\.passed) else {
            try writeJSON(result, to: record)
            throw ToolchainFailure("The installed toolchain failed its self-test. The test results are saved with this task.")
        }
        result.stage = .ready; try writeJSON(result, to: record)
        progress(.init(stage: .ready, completedBytes: 0, totalBytes: nil, detail: manifest.id))
        return result
    }

    static func identity(sourceSHA256: String, scheme: Int = schemeVersion, minimumOS: String, components: Set<ToolchainComponent>) -> String {
        let componentKey = components.contains(.swift) ? "base+swift" : "base"
        return String(sha256(Data("\(sourceSHA256):\(scheme):\(minimumOS):\(componentKey)".utf8)).prefix(24))
    }

    static func validateIdentity(_ manifest: ToolchainManifest) throws {
        guard manifest.id.count == 24, manifest.id.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              manifest.sourceSHA256.count == 64, !manifest.files.isEmpty,
              manifest.components.contains(.base), readableSchemes.contains(manifest.retargetSchemeVersion)
        else { throw ToolchainFailure("The toolchain manifest is invalid or from another version of Apelin. Set up the toolchain again.") }
    }

    static func encodedVersion(_ version: String) throws -> UInt32 {
        let raw = version.split(separator: "."), parts = raw.compactMap { UInt32($0) }
        guard (1 ... 3).contains(parts.count), parts.count == raw.count, parts[0] <= 0xFFFF, parts.dropFirst().allSatisfy({ $0 <= 255 }) else {
            throw ToolchainFailure("Invalid target OS version")
        }
        return (parts[0] << 16) | ((parts.count > 1 ? parts[1] : 0) << 8) | (parts.count > 2 ? parts[2] : 0)
    }

    private static func findCLT(_ root: URL) throws -> URL {
        for path in ["Library/Developer/CommandLineTools", "CommandLineTools", ""] {
            let candidate = root.appendingPathComponent(path)
            guard !FileManager.default.fileExists(atPath: candidate.appendingPathComponent("usr/bin/clang").path) else { return try canonical(candidate) }
        }
        throw ToolchainFailure("The package does not contain Command Line Tools.")
    }

    struct Request: Codable, Equatable {
        let source: ToolchainSource; let components: Set<ToolchainComponent>; let minimumOS: String; var scheme: Int
    }
}
