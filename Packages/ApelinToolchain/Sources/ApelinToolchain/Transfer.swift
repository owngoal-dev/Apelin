import Darwin
import Foundation

public enum ToolchainTransfer {
    public static let manifestLimit = 64 << 20

    public static func exportCopy(installed: URL, to destination: URL, progress: (String) -> Void = { _ in }) throws -> ToolchainManifest {
        let root = try canonical(installed), manifestData = try readManifest(at: root)
        let manifest = try JSONDecoder().decode(ToolchainManifest.self, from: manifestData)
        try ToolchainSetup.validateIdentity(manifest)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw ToolchainFailure("The export folder already exists.") }
        try directory(destination, mode: 0o755)

        // Copy directory structure first so empty folders (e.g. usr/lib/swift/iphoneos) travel too.
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        while let item = walker?.nextObject() as? URL {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            try directory(destination.appendingPathComponent(relativePath(item, under: root)), mode: 0o755)
        }

        for (relative, digest) in manifest.files.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation(); try checkPlainPath(relative)
            let source = root.appendingPathComponent(relative), target = destination.appendingPathComponent(relative)
            var metadata = stat()
            guard lstat(source.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw ToolchainFailure("The installed toolchain is missing \(relative).")
            }
            try directory(target.deletingLastPathComponent())
            try autoreleasepool {
                if try digestFile(source) == digest {
                    try FileManager.default.copyItem(at: source, to: target)
                } else {
                    let data = try Data(contentsOf: source, options: .mappedIfSafe)
                    guard let original = try? removingRuntimeBrand(from: data), sha256(original) == digest else {
                        throw ToolchainFailure("The installed toolchain's \(relative) no longer matches what setup installed.")
                    }
                    try original.write(to: target)
                }
            }
            try setMode(metadata.st_mode & 0o111 != 0 ? 0o755 : 0o644, at: target)
            progress(relative)
        }
        try writeLinks(manifest.links ?? [:], in: destination, validate: true)
        let manifestCopy = destination.appendingPathComponent("manifest.json")
        try manifestData.write(to: manifestCopy); try setMode(0o644, at: manifestCopy)
        try ToolchainSetup.verify(manifest, at: destination)
        return manifest
    }

    public static func verifyImported(_ tree: URL) throws -> ToolchainManifest {
        let root = try canonical(tree)
        let manifest = try JSONDecoder().decode(ToolchainManifest.self, from: readManifest(at: root))
        try ToolchainSetup.validateIdentity(manifest)
        if let reason = refusal(
            version: manifest.source.version, productID: manifest.source.productID,
            sourceSHA256: manifest.sourceSHA256, scheme: manifest.retargetSchemeVersion,
            swift: manifest.components.contains(.swift),
        ) {
            throw ToolchainFailure(reason)
        }
        let expected = ToolchainSetup.identity(
            sourceSHA256: manifest.sourceSHA256, scheme: manifest.retargetSchemeVersion,
            minimumOS: manifest.minimumOS, components: manifest.components,
        )
        guard manifest.id == expected else { throw ToolchainFailure("The toolchain's identity does not match its source and components. Import another copy.") }
        guard (try? ToolchainSetup.encodedVersion(manifest.minimumOS)) != nil else { throw ToolchainFailure("The toolchain names an unusable minimum iOS version.") }

        // Reject any extra file or unreadable directory: every file installed as root must be manifest-verified.
        let links = manifest.links ?? [:]
        var unreadable = false
        let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
            errorHandler: { _, _ in unreadable = true; return false },
        )
        while let item = walker?.nextObject() as? URL {
            let relative = try relativePath(item, under: root)
            var metadata = stat()
            guard lstat(item.path, &metadata) == 0 else { throw ToolchainFailure("Cannot read \(relative).") }
            switch metadata.st_mode & S_IFMT {
            case S_IFDIR: continue
            case S_IFREG:
                guard relative == "manifest.json" || manifest.files[relative] != nil else {
                    throw ToolchainFailure("The toolchain carries \(relative), which its manifest does not list.")
                }
                guard metadata.st_mode & 0o7000 == 0 else { throw ToolchainFailure("The toolchain file \(relative) has unsafe permissions. Import another copy.") }
            case S_IFLNK:
                guard links[relative] != nil else { throw ToolchainFailure("The toolchain carries the link \(relative), which its manifest does not list.") }
                walker?.skipDescendants()
            default: throw ToolchainFailure("The toolchain contains an unsupported item: \(relative). Import another copy.")
            }
        }
        guard walker != nil, !unreadable else { throw ToolchainFailure("The toolchain could not be read completely. Import another copy.") }
        try ToolchainSetup.verify(manifest, at: root)
        return manifest
    }

    public static func refusal(version: String, productID: String, sourceSHA256: String, scheme: Int, swift: Bool) -> String? {
        guard ToolchainSetup.readableSchemes.contains(scheme) else {
            return "This toolchain was prepared by a different version of Apelin. Set it up again on this device."
        }
        if let reason = CommandLineToolsSupport.refusal(for: version, productID: productID) {
            return reason
        }
        let release = CommandLineToolsSupport.release(version)!
        guard release.sources[productID] == sourceSHA256 else {
            return "This toolchain was not adapted from the Apple package Apelin reviewed for Command Line Tools \(version)."
        }
        if let reason = release.compatibility.hostRefusal {
            return reason
        }
        guard swift else { return nil }
        guard let support = release.swiftSupport else { return "This version of Apelin does not support Swift from Command Line Tools \(version)." }
        return support.hostRefusal
    }

    private static func readManifest(at root: URL) throws -> Data {
        let url = root.appendingPathComponent("manifest.json")
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw ToolchainFailure("The toolchain is incomplete: its manifest is missing.")
        }
        guard metadata.st_size <= manifestLimit else { throw ToolchainFailure("The toolchain manifest exceeds the size limit.") }
        return try Data(contentsOf: url)
    }
}
