import Foundation

struct DependencyClosure {
    /// Entry tools plus exec'd siblings (scheme 3: `otool` -> `otool-classic`, `ar rcs` -> `ranlib`).
    static let entryTools = ["clang", "ld", "lipo", "dsymutil", "strip", "ar", "ranlib", "libtool", "nm", "otool", "llvm-otool", "otool-classic"]
    static let swiftResources = ["usr/lib/swift/host", "usr/lib/swift/apinotes"]
    /// libSwiftScan (~170 MB) serves explicit module builds, which swiftc does not use here.
    static let swiftExcluded: Set<String> = [
        "usr/lib/swift/host/compiler/lib_InternalSwiftScan.dylib",
        "usr/lib/swift/host/lib_InternalSwiftScan.dylib",
    ]
    static let swiftLinks = ["usr/bin/swiftc", "usr/bin/swift", "usr/lib/swift/clang"]
    let root: URL
    let components: Set<ToolchainComponent>
    var inherited: [String: [String]] = [:]

    mutating func select() throws -> [String: URL] {
        var selected: [String: URL] = [:], pending = Self.entryTools.map { "usr/bin/" + $0 }
        if components.contains(.swift) {
            pending.append("usr/bin/swift-frontend")
            let helper = FileManager.default.fileExists(atPath: root.appendingPathComponent("usr/bin/swift-driver").path) ? "swift-driver" : "swift-plugin-server"
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("usr/bin/" + helper).path) {
                pending.append("usr/bin/" + helper)
            }
        }
        while let path = pending.popLast() {
            try Task.checkCancellation()
            guard selected[path] == nil else { continue }
            try autoreleasepool {
                let source = try canonical(root.appendingPathComponent(path))
                guard contained(source, in: root) else { throw ToolchainFailure("Tool dependency escapes extracted tree") }
                selected[path] = source
                let image = try MachOImage(Data(contentsOf: source, options: .mappedIfSafe))
                let passedOn = try image.rpaths.filter { !$0.hasPrefix("/") }.map { Self.expand($0, loader: path) } + (inherited[path] ?? [])
                for dependency in try image.dependencies {
                    guard !MachOImage.isMacOSOnly(dependency) else { throw ToolchainFailure("\(path) needs a macOS-only framework: \(dependency)") }
                    guard let relative = try resolve(dependency, loader: path, rpaths: image.rpaths) else { continue }
                    // Re-walk if this image just inherited new rpaths that may resolve its deps elsewhere.
                    if inherit(passedOn, by: relative) {
                        selected[relative] = nil
                    }
                    pending.append(relative)
                }
            }
        }
        for resource in ["usr/lib/clang"] + (components.contains(.swift) ? Self.swiftResources : []) {
            let url = root.appendingPathComponent(resource)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                throw ToolchainFailure("Cannot enumerate compiler resources")
            }
            for case let file as URL in enumerator {
                let canonicalFile = try canonical(file)
                guard contained(canonicalFile, in: root) else { throw ToolchainFailure("Compiler resource escapes toolchain") }
                guard try canonicalFile.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else { continue }
                let relative = try relativePath(file, under: root)
                guard !Self.swiftExcluded.contains(relative) else { continue }
                // swift-frontend dlopens host/libSwiftInProcPluginServer.dylib whose @loader_path rpath covers host/.
                if relative.hasPrefix("usr/lib/swift/host/") {
                    inherit(["usr/lib/swift/host"], by: MachOImage.flattened(relative))
                }
                if relative.contains("/lib/darwin/") {
                    let name = file.lastPathComponent
                    guard name == "libclang_rt.ios.a" || name.contains("_ios.") || name.contains("_ios_") else { continue }
                }
                selected[MachOImage.flattened(relative)] = canonicalFile
            }
        }
        return selected
    }

    @discardableResult
    private mutating func inherit(_ paths: [String], by image: String) -> Bool {
        var known = inherited[image] ?? []; let before = known.count
        for path in paths where !known.contains(path) {
            known.append(path)
        }
        inherited[image] = known
        return known.count > before
    }

    private static func expand(_ path: String, loader: String) -> String {
        path.replacingOccurrences(of: "@loader_path", with: (loader as NSString).deletingLastPathComponent)
            .replacingOccurrences(of: "@executable_path", with: "usr/bin")
    }

    func links(selected: [String: URL]) throws -> [String: String] {
        guard components.contains(.swift) else { return [:] }
        var links: [String: String] = [:]
        for path in Self.swiftLinks {
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent(path).path)
            guard let resolved = resolveRelative(target, from: path),
                  selected[resolved] != nil || selected.keys.contains(where: { $0.hasPrefix(resolved + "/") })
            else { throw ToolchainFailure("\(path) links to \(target), which is not part of the toolchain") }
            links[path] = target
        }
        return links
    }

    func resolve(_ name: String, loader: String, rpaths: [String]) throws -> String? {
        let clt = "/Library/Developer/CommandLineTools/"
        let candidates: [String]
        if name.hasPrefix(clt) {
            candidates = [String(name.dropFirst(clt.count))]
        } else if name.hasPrefix("@loader_path/") || name.hasPrefix("@executable_path/") {
            candidates = [Self.expand(name, loader: loader)]
        } else if name.hasPrefix("@rpath/") {
            let suffix = String(name.dropFirst(7))
            candidates = rpaths.map { Self.expand($0, loader: loader) + "/" + suffix }
                + (inherited[loader] ?? []).map { $0 + "/" + suffix }
                + ["usr/lib/" + suffix, "Library/PrivateFrameworks/" + suffix, "Library/Frameworks/" + suffix]
        } else if name.hasPrefix("/usr/lib/") || name.hasPrefix("/System/Library/") {
            return nil
        } else {
            throw ToolchainFailure("Unresolved dependency: \(name)")
        }
        for candidate in candidates {
            let relative = candidate.hasPrefix(clt) ? String(candidate.dropFirst(clt.count)) : candidate
            guard !relative.hasPrefix("/") else { continue }
            let file = root.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: file.path) {
                let resolved = try canonical(file)
                guard contained(resolved, in: root) else { throw ToolchainFailure("Dependency outside toolchain") }
                return try MachOImage.flattened(relativePath(resolved, under: root))
            }
            let flat = MachOImage.flattened(relative)
            guard !FileManager.default.fileExists(atPath: root.appendingPathComponent(flat).path) else { return flat }
        }
        throw ToolchainFailure("Missing dependency: \(name) required by \(loader)")
    }

    static func relativeReference(from loader: String, to destination: String) -> String {
        let from = Array(loader.split(separator: "/").dropLast()), to = destination.split(separator: "/")
        let common = zip(from, to).prefix { $0 == $1 }.count
        return "@loader_path/" + (Array(repeating: "..", count: from.count - common) + to.dropFirst(common).map(String.init)).joined(separator: "/")
    }
}
