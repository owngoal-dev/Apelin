@testable import ApelinToolchain
import Foundation
import Testing

struct SupportTests {
    @Test func `compatibility checks OS CPU runtime and legacy manifests`() throws {
        let old = try #require(CommandLineToolsSupport.release("14.2"))
        #expect(old.compatibility.refusal(hostVersion: "16.0", hasFeature: { _ in false }) != nil)
        #expect(old.compatibility.refusal(hostVersion: "16.0", hasFeature: ["FEAT_LRCPC"].contains) == nil)
        #expect(CommandLineToolsSupport.release("27.0")?.swiftSupport?.refusal(hostVersion: "26.0", hasFeature: ["FEAT_LRCPC"].contains) != nil)
        #expect(old.swiftSupport?.refusal(hostVersion: "16.0", hasFeature: { _ in true })?.contains("not been verified") == true)
        for version in ["16.4", "27.0", "27.2", "27.3"] {
            let compat = try #require(CommandLineToolsSupport.release(version)?.compatibility)
            #expect(compat.refusal(hostVersion: "16.2", hasFeature: { _ in true }, hasLibcxxSymbol: { _ in false })?.contains("C++ runtime") == true)
            #expect(compat.refusal(hostVersion: "16.2", hasFeature: { _ in true }, hasLibcxxSymbol: { _ in true }) == nil)
        }
        #expect(CommandLineToolsSupport.release("15.3")?.compatibility.refusal(hostVersion: "16.2", hasFeature: { _ in true }, hasLibcxxSymbol: { _ in false }) == nil)
        let req = try JSONDecoder().decode(SwiftToolchainSupport.self, from: Data(#"{"version":"5.7.2","minimumHost":"17.3.1","cpuFeatures":["FEAT_LRCPC"]}"#.utf8))
        #expect(req.minimumHostBasis == "verified-policy" && req.verifiedHosts.isEmpty)
    }

    @Test func `reviewed releases match static inventories packages and policies`() throws {
        struct Audit: Decodable {
            struct Product: Decodable {
                let version, sourceSHA256: String
                let selectedFeatureInstructions: [String: Int]
                let baseLibcxxSymbols: [String]
                let unsupportedInstructions: [String: [String: Int]]
            }

            let products: [String: Product]
        }
        let audit = try JSONDecoder().decode(Audit.self, from: Data(contentsOf: fixture("compatibility-audit.json")))
        #expect(CommandLineToolsSupport.releases.map(\.version) == ["27.3", "27.2", "27.0", "16.4", "15.3", "15.0", "14.2"])
        #expect(CommandLineToolsSupport.releases.filter(\.swift).map(\.version) == ["27.3", "27.2", "27.0", "15.3", "15.0", "14.2"])
        #expect(CommandLineToolsSupport.release("16.4")?.swiftUnavailable?.contains("iOS 26") == true)
        for (old, new) in CommandLineToolsSupport.swiftImportRenames {
            #expect(new.utf8.count <= old.utf8.count)
        }

        var seen = Set<String>()
        for release in CommandLineToolsSupport.releases {
            #expect(CommandLineToolsSupport.refusal(for: release.version) == nil && CommandLineToolsSupport.release(release.version) == release)
            #expect(release.reads(sdkVersion: release.recommendedSDK) && release.verifiedSDKs.contains(release.recommendedSDK) && !release.packages.isEmpty)
            #expect(CommandLineToolsSupport.refusal(for: release.version, productID: "new-product") != nil)
            let encoded = try JSONEncoder().encode(release.compatibility)
            #expect(try JSONDecoder().decode(ReleaseCompatibility.self, from: encoded) == release.compatibility)
            var features = Set<String>()
            for pkg in release.packages {
                let s = try #require(pkg.source(version: release.version))
                #expect(s.url.scheme == "https" && s.url.host?.hasSuffix(".apple.com") == true && s.url.path.hasSuffix("/CLTools_Executables.pkg") && s.url.path.contains(pkg.productID))
                #expect(s.size > 0 && pkg.sha256.count == 64 && pkg.upstreamDigest.count == 40 && s.upstreamDigestAlgorithm == "xar-toc-sha1")
                #expect(seen.insert(pkg.productID).inserted && release.sources[pkg.productID] == pkg.sha256 && CommandLineToolsSupport.refusal(for: release.version, productID: pkg.productID) == nil)
                let product = try #require(audit.products[pkg.productID])
                #expect(product.version == release.version && product.sourceSHA256 == pkg.sha256)
                #expect(Set(product.baseLibcxxSymbols) == Set(release.requiredLibcxxSymbols) && product.unsupportedInstructions["apple-a13"]?.isEmpty == true)
                features.formUnion(product.selectedFeatureInstructions.keys.map { "FEAT_" + $0.split(separator: ":")[0] })
            }
            #expect(features == Set(release.staticInstructionFeatures))
            if release.clangModuleCPUFeatures.isEmpty {
                #expect(!features.contains("FEAT_SHA3"))
            }
        }
        for (version, reason) in CommandLineToolsSupport.refused {
            let msg = try #require(CommandLineToolsSupport.refusal(for: version, productID: "072-44426"))
            #expect(CommandLineToolsSupport.release(version) == nil && msg.contains("Command Line Tools \(version) cannot be set up") && msg.contains(reason) && msg.contains("27.3, 27.2, 27.0, 16.4, 15.3, 15.0, 14.2"))
        }
        let unreviewed = try #require(CommandLineToolsSupport.refusal(for: "9.9"))
        #expect(unreviewed.contains("Command Line Tools 9.9") && unreviewed.contains("27.0"))
        #expect(CommandLineToolsSupport.refusal(for: "unknown")?.contains("does not say which version") == true)
    }

    @Test(arguments: [
        ("14.2", "17.3.1", ["FEAT_LRCPC"], true), ("14.2", "17.3.0", ["FEAT_LRCPC"], false),
        ("15.0", "17.3.1", ["FEAT_LRCPC"], true), ("15.3", "17.3.1", ["FEAT_LRCPC"], true),
        ("15.3", "17.3.0", ["FEAT_LRCPC"], false), ("15.0", "26.0.1", [], false),
        ("15.0", "17.3.1", ["FEAT_LRCPC", "FEAT_SHA3"], true),
        ("27.0", "17.3.1", ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"], false),
        ("27.0", "26.0.1", ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"], true),
        ("27.2", "17.3.1", ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"], false),
        ("27.2", "26.0.1", ["FEAT_LRCPC", "FEAT_SHA3"], false),
        ("27.2", "26.0.1", ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"], true),
        ("27.3", "17.3.1", ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"], false),
        ("27.3", "26.0.1", ["FEAT_LRCPC", "FEAT_SHA3"], false),
        ("27.3", "26.0.1", ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"], true),
    ])
    func `swift requirements follow the release`(version: String, host: String, features: [String], allowed: Bool) throws {
        let support = try #require(CommandLineToolsSupport.release(version)?.swiftSupport)
        #expect((support.refusal(hostVersion: host, hasFeature: features.contains) == nil) == allowed)
    }

    @Test(arguments: [("18.2", true), ("18.2.1", true), ("17.4", true), ("18", true), ("18.5", false), ("27.0", false)])
    func `sdk reading follows major minor`(sdk: String, expected: Bool) {
        #expect(CommandLineToolsRelease(version: "99.0", newestSDK: "18.2").reads(sdkVersion: sdk) == expected)
    }

    @Test func `catalog fallback withdrawal priority and sorting`() throws {
        func listed(_ id: String, _ ver: String) throws -> ToolchainSource {
            try ToolchainSource(productID: id, version: ver, url: #require(URL(string: "https://swcdn.apple.com/catalog/\(id)/CLTools_Executables.pkg")), size: 1)
        }
        let newer = try listed("199-00000", "27.4")
        let catalog = try CommandLineToolsSupport.catalog(adding: [listed("082-41241", "16.4"), newer])
        #expect(catalog.map(\.version) == ["27.4", "27.3", "16.4", "15.3", "15.0", "14.2"])
        let kept = try #require(catalog.first { $0.productID == "142-28105" })
        #expect(kept.url.absoluteString.hasPrefix("https://swcdn.apple.com/content/downloads/08/36/142-28105-"))
        #expect(CommandLineToolsSupport.refusal(for: kept.version, productID: kept.productID) == nil && CommandLineToolsSupport.refusal(for: newer.version, productID: newer.productID) != nil)

        let withdrawn = CommandLineToolsSupport.releases.flatMap(\.packages).filter(\.withdrawn).map(\.productID)
        #expect(withdrawn == ["142-50405", "082-83364"] && !CommandLineToolsSupport.catalog(adding: []).contains { withdrawn.contains($0.productID) })
        #expect(CommandLineToolsSupport.refusal(for: "27.2", productID: "142-50405") == nil)
        #expect(CommandLineToolsSupport.refusal(for: "27.0", productID: "082-83364") == nil)

        let moved = try listed("082-83364", "27.0")
        let movedCatalog = CommandLineToolsSupport.catalog(adding: [moved])
        #expect(movedCatalog.count(where: { $0.productID == moved.productID }) == 1 && movedCatalog.first { $0.productID == moved.productID } == moved)
        let unknown = try listed("001-00000", CommandLineToolsSupport.unknownVersion)
        #expect(CommandLineToolsSupport.catalog(adding: [unknown]).last == unknown)
    }

    @Test func `dsym with copied eh frame keeps virtual sections`() throws {
        let cmdLen = 72 + 2 * 80
        var seg = Data(count: cmdLen)
        seg.put(UInt32(0x19), at: 0); seg.put(UInt32(cmdLen), at: 4); seg.put(UInt64(32 + cmdLen), at: 40); seg.put(UInt64(8), at: 48); seg.put(UInt32(2), at: 64)
        seg.put(UInt64(0x25E8), at: 72 + 40); seg.put(UInt64(8), at: 152 + 40); seg.put(UInt32(32 + cmdLen), at: 152 + 48)
        var data = machHeader(fileType: 10, commands: [seg]) + Data(count: 8)
        _ = try MachOImage(data, allowDSYM: true)
        data.put(UInt32(2), at: 12)
        #expect(throws: (any Error).self) { try MachOImage(data) }
    }

    @Test func `chained import rename weaken and signing invariants`() throws {
        func chainedImage(_ names: [String], ordinals: [UInt32], shareSuffix: Bool = false) -> Data {
            var pool = Data([0]), offsets: [UInt32] = []
            for name in names {
                offsets.append(UInt32(pool.count)); pool.append(contentsOf: name.utf8); pool.append(0)
            }
            if shareSuffix, let last = offsets.last {
                offsets.append(last + 1)
            }
            var blob = Data(count: 28)
            blob.put(UInt32(28), at: 8); blob.put(UInt32(28 + 4 * offsets.count), at: 12); blob.put(UInt32(offsets.count), at: 16); blob.put(UInt32(1), at: 20)
            for (i, off) in offsets.enumerated() {
                var e = Data(count: 4); e.put((off << 9) | (ordinals[min(i, ordinals.count - 1)] & 0xFF), at: 0); blob.append(e)
            }
            blob.append(pool); blob.append(Data(count: (8 - blob.count % 8) % 8))
            let loads = [machNamedCmd(0xC, header: 24, "/usr/lib/libone.dylib"), machNamedCmd(0xC, header: 24, "/usr/lib/libtwo.dylib")]
            var fixups = Data(count: 16)
            fixups.put(UInt32(0x8000_0034), at: 0); fixups.put(UInt32(16), at: 4)
            fixups.put(UInt32(32 + loads.reduce(0) { $0 + $1.count } + 16), at: 8); fixups.put(UInt32(blob.count), at: 12)
            return machHeader(fileType: 6, commands: loads + [fixups]) + blob
        }
        func importNames(_ image: MachOImage) throws -> [(name: String, ordinal: UInt32, weak: Bool)] {
            let off = try #require(image.commands.first { $0.kind == 0x8000_0034 }).bytes.i32(8)
            let count = try image.bytes.i32(off + 16), pool = try off + image.bytes.i32(off + 12)
            return try (0 ..< count).map { i in
                let v = try image.bytes.u32(off + 28 + 4 * i)
                return try (image.bytes.cString(pool + Int(v >> 9) ..< image.bytes.count), v & 0xFF, v & 0x100 != 0)
            }
        }
        var img = try MachOImage(chainedImage(["_long_old_name", "_other"], ordinals: [1, 2]))
        #expect(try img.renameImports(["_long_old_name": "_short"]) == ["_long_old_name"])
        #expect(try importNames(img).map(\.name) == ["_short", "_other"] && importNames(img).map(\.ordinal) == [1, 2] && img.renameImports(["_absent": "_x"]).isEmpty)
        for (names, share, map) in [(["_a"], false, ["_a": "_longer"]), (["_name"], true, ["_name": "_n"]), (["_name"], true, ["name": "nam"])] {
            var bad = try MachOImage(chainedImage(names, ordinals: [1], shareSuffix: share))
            #expect(throws: (any Error).self) { try bad.renameImports(map) }
        }
        var weakImg = try MachOImage(chainedImage(["_from_one", "_from_two"], ordinals: [1, 2]))
        #expect(try weakImg.weakenLoads(of: ["/usr/lib/libtwo.dylib"]) == ["/usr/lib/libtwo.dylib"])
        #expect(try importNames(weakImg).map(\.weak) == [false, true] && weakImg.commands.filter { $0.kind == 0x8000_0018 }.count == 1)

        var bundle = try MachOImage(Data(contentsOf: fixture("input/FixtureBundle")))
        #expect(try bundle.weakenLoads(of: ["/usr/lib/libmissing.dylib"]).isEmpty)
        #expect(try bundle.weakenLoads(of: ["/var/jb/usr/lib/libfixturedep.dylib"]) == ["/var/jb/usr/lib/libfixturedep.dylib"])
        try bundle.retarget(minimumOS: 0x100000) { name, _ in name }
        let reread = try MachOImage(bundle.signed(identifier: "FixtureBundle"))
        let kinds = try Dictionary(uniqueKeysWithValues: reread.commands.filter { [0xC, 0x8000_0018].contains($0.kind) }.map { try (MachOImage.name($0), $0.kind) })
        #expect(kinds["/var/jb/usr/lib/libfixturedep.dylib"] == 0x8000_0018 && kinds["/usr/lib/libSystem.B.dylib"] == 0xC)
    }

    @Test func `inherited rpaths and relative symlink resolution`() throws {
        func dylib(loads: [String] = [], rpaths: [String] = []) -> Data {
            machHeader(fileType: 6, commands: loads.map { machNamedCmd(0xC, header: 24, $0) } + rpaths.map { machNamedCmd(0x8000_001C, header: 12, $0) })
        }
        try withTempDir { scratch in
            let root = try canonical(scratch)
            let files = Dictionary(uniqueKeysWithValues: DependencyClosure.entryTools.map { ("usr/bin/" + $0, dylib()) }).merging([
                "usr/bin/ld": dylib(loads: ["@rpath/libL.dylib"], rpaths: ["@loader_path/../a"]),
                "usr/bin/clang": dylib(loads: ["@rpath/libL.dylib"], rpaths: ["@loader_path/../b"]),
                "usr/lib/libL.dylib": dylib(loads: ["@rpath/libM.dylib"]),
                "usr/lib/libM.dylib": dylib(), "usr/b/libM.dylib": dylib(),
            ]) { _, new in new }
            for (rel, data) in files {
                let url = root.appendingPathComponent(rel); try directory(url.deletingLastPathComponent()); try data.write(to: url)
            }
            var closure = DependencyClosure(root: root, components: [.base])
            let selected = try closure.select()
            #expect(try closure.resolve("@rpath/libM.dylib", loader: "usr/lib/libL.dylib", rpaths: []) == "usr/b/libM.dylib" && selected["usr/b/libM.dylib"] != nil)
        }
        for (target, from, expected) in [
            ("swift-frontend", "usr/bin/swiftc", "usr/bin/swift-frontend"),
            ("../clang/21", "usr/lib/swift/clang", "usr/lib/clang/21"),
            ("/usr/bin/swift-frontend", "usr/bin/swiftc", nil),
            ("../../../../x", "usr/bin/swiftc", nil),
        ] as [(String, String, String?)] {
            #expect(resolveRelative(target, from: from) == expected)
        }
    }
}
