@testable import ApelinDebArchive
import ApelinDebian
import Foundation
import Testing

private final class Scratch {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ApelinDebArchiveTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.path
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    @discardableResult
    func file(_ name: String, _ contents: String, mode: Int = 0o644) throws -> String {
        let target = path + "/" + name
        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: URL(fileURLWithPath: target))
        chmod(target, mode_t(mode))
        return target
    }
}

private func samplePackage(_ layout: PackageLayout, compression: DebCompression = .zstd) throws -> DebPackageWriter {
    var control = DebianControlFile(package: "com.example.sample", version: "1.2.3-4", architecture: layout.architecture, description: "A sample package\nWritten by the tests.")
    control["Maintainer"] = "Example <example@example.com>"
    control["Depends"] = "firmware (>= 16.0)"
    var writer = DebPackageWriter(control: control)
    writer.compression = compression
    writer.modificationTime = 1_760_000_000
    let longName = String(repeating: "deep-directory-name/", count: 8) + "file.txt"
    writer.entries = try [
        .file(layout.tweakLibrary(named: "Sample"), contents: Data(repeating: 0xCF, count: 3000), mode: 0o755),
        .file(layout.tweakFilter(named: "Sample"), contents: Data("{ Filter = { Bundles = ( \"com.apple.springboard\" ); }; }\n".utf8)),
        .file(layout.packagePath(for: "/usr/bin/sample"), contents: Data("#!/bin/sh\necho sample\n".utf8), mode: 0o755),
        .symbolicLink(layout.packagePath(for: "/usr/bin/sample-link"), target: "sample"),
        .symbolicLink(layout.packagePath(for: "/usr/share/long-link"), target: "/" + longName),
        .file(layout.packagePath(for: "/usr/share/" + longName), contents: Data("long\n".utf8)),
        .file(layout.packagePath(for: "/etc/sample.conf"), contents: Data("key=value\n".utf8)),
        .directory(layout.packagePath(for: "/var/mobile/Empty"), mode: 0o700),
    ]
    writer.maintainerScripts[.postinst] = Data(layout.substitutingPlaceholders(in: "#!/bin/sh\n[ -d @PREFIX@/usr ] || exit 1\nexit 0\n").utf8)
    writer.maintainerScripts[.prerm] = Data("#!/bin/sh\nexit 0\n".utf8)
    writer.controlFiles["conffiles"] = try Data(layout.packagePath(for: "/etc/sample.conf").appending("\n").utf8)
    return writer
}

struct DebPackageWriterTests {
    @Test(arguments: [PackageLayout.rootless, .roothide], DebCompression.allCases)
    func `round trips through the reader`(_ layout: PackageLayout, _ compression: DebCompression) throws {
        let writer = try samplePackage(layout, compression: compression)
        let contents = try DebArchiveReader.contents(of: .data(writer.data()), contentsLimit: 1 << 20)
        #expect(contents.members == ["debian-binary", "control.tar" + compression.memberSuffix, "data.tar" + compression.memberSuffix])
        let control = try contents.control()
        #expect(control.package == "com.example.sample" && control.version == "1.2.3-4" && control.architecture == layout.architecture)
        #expect(try control["Installed-Size"] == String(writer.installedSize()))
        #expect(Set(contents.controlFiles.keys) == ["control", "postinst", "prerm", "conffiles"])
        #expect(contents.controlFiles["postinst"].map { String(decoding: $0, as: UTF8.self) }?.contains("[ -d \(layout.installPrefix)/usr ]") == true)

        let byPath = Dictionary(uniqueKeysWithValues: contents.entries.map { ($0.path, $0) })
        for entry in writer.entries {
            let read = try #require(byPath[entry.path])
            switch entry.kind {
            case .directory: #expect(read.kind == .directory && read.mode == entry.mode)
            case let .file(.data(data)): #expect(read.kind == .file && read.contents == data && read.size == Int64(data.count) && read.mode == entry.mode)
            case let .symbolicLink(target): #expect(read.kind == .symbolicLink(target: target))
            case .file(.file): Issue.record("unexpected on-disk entry")
            }
        }
        var seen = Set<String>()
        for entry in contents.entries {
            let parent = (entry.path as NSString).deletingLastPathComponent
            #expect(parent == "/" || seen.contains(parent))
            seen.insert(entry.path)
            #expect(entry.userID == 0 && entry.groupID == 0 && entry.userName == "root" && entry.groupName == "wheel" && entry.modificationTime == 1_760_000_000)
        }
        if layout == .rootless {
            #expect(contents.directories.prefix(2) == ["/var", "/var/jb"])
            #expect(contents.entries.allSatisfy { $0.path == "/var" || $0.path.hasPrefix("/var/jb") })
        } else {
            #expect(!contents.entries.contains { $0.path.hasPrefix("/var/jb") })
        }
    }

    @Test(arguments: DebCompression.allCases)
    func `is deterministic`(_ compression: DebCompression) throws {
        let first = try samplePackage(.rootless, compression: compression).data()
        var shuffled = try samplePackage(.rootless, compression: compression)
        shuffled.entries.reverse()
        #expect(try shuffled.data() == first && samplePackage(.rootless, compression: compression).data() == first)
        if compression == .gzip {
            for (_, member) in try DebArchiveReaderTests.members(of: first).dropFirst() {
                #expect(member.prefix(2) == Data([0x1F, 0x8B]) && member.subdata(in: member.startIndex + 4 ..< member.startIndex + 8) == Data(count: 4))
            }
        }
    }

    @Test func `installed size disk trees atomic write and tar header`() throws {
        var sized = DebPackageWriter(control: DebianControlFile(package: "aa", version: "1", architecture: "all", description: "x"))
        sized.entries = [.file("/a/one", contents: Data(count: 1)), .file("/a/exact", contents: Data(count: 2048)), .file("/a/over", contents: Data(count: 2049)), .file("/a/empty", contents: Data()), .symbolicLink("/a/link", target: "one")]
        #expect(try sized.installedSize() == 8)

        let scratch = try Scratch()
        let bundle = scratch.path + "/Sample.app"
        try scratch.file("Sample.app/Sample", "binary", mode: 0o755)
        try scratch.file("Sample.app/Info.plist", "plist")
        try scratch.file("Sample.app/Resources/en.lproj/Strings", "strings", mode: 0o600)
        try FileManager.default.createSymbolicLink(atPath: bundle + "/Current", withDestinationPath: "Resources")
        var writer = DebPackageWriter(control: DebianControlFile(package: "com.example.app", version: "1.0", architecture: "iphoneos-arm64", description: "x"))
        writer.entries = try DebEntry.tree(fromDirectory: bundle, at: PackageLayout.rootless.packagePath(for: "/Applications/Sample.app"))
        let output = scratch.path + "/out.deb"
        try writer.write(toPath: output)
        let byPath = try Dictionary(uniqueKeysWithValues: DebArchiveReader.contents(of: .path(output), contentsLimit: 1024).entries.map { ($0.path, $0) })
        let app = "/var/jb/Applications/Sample.app"
        #expect(byPath[app + "/Sample"]?.contents == Data("binary".utf8) && byPath[app + "/Sample"]?.mode == 0o755)
        #expect(byPath[app + "/Resources/en.lproj/Strings"]?.mode == 0o600 && byPath[app + "/Current"]?.kind == .symbolicLink(target: "Resources"))
        #expect(try DebArchiveReader.control(of: .path(output)).contains("Package: com.example.app"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted() == ["Sample.app", "out.deb"])
        var status = stat()
        #expect(lstat(output, &status) == 0 && status.st_mode & 0o777 == 0o644)

        var failing = DebPackageWriter(control: DebianControlFile(package: "aa", version: "1", architecture: "all", description: "x"))
        failing.entries = [.file("/missing", copying: scratch.path + "/does-not-exist")]
        let kept = scratch.path + "/kept.deb"
        try Data("previous".utf8).write(to: URL(fileURLWithPath: kept))
        #expect(throws: PackageFormatError.self) { try failing.write(toPath: kept) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == Data("previous".utf8))

        let header = TarWriter.header(name: Array("./usr/bin/x".utf8), mode: 0o755, size: 10, modificationTime: 0o17, typeflag: UInt8(ascii: "0"), linkName: [])
        #expect(header.count == 512 && String(decoding: header[100 ..< 107], as: UTF8.self) == "0000755" && String(decoding: header[124 ..< 135], as: UTF8.self) == "00000000012" && String(decoding: header[257 ..< 265], as: UTF8.self) == "ustar  \0")
        var summed = header; summed.replaceSubrange(148 ..< 156, with: [UInt8](repeating: 0x20, count: 8))
        #expect(Int(String(decoding: header[148 ..< 154], as: UTF8.self), radix: 8) == summed.reduce(0) { $0 + Int($1) })
    }

    @Test func `refuses invalid descriptions`() {
        let control = DebianControlFile(package: "aa", version: "1", architecture: "all", description: "x")
        let invalid: [[DebEntry]] = [
            [.file("/a", contents: Data()), .file("/a", contents: Data())], [.file("relative", contents: Data())],
            [.file("/a/../b", contents: Data())], [.file("/a", contents: Data()), .file("/a/b", contents: Data())],
            [.symbolicLink("/a", target: "")], [DebEntry(path: "/a", kind: .directory, mode: 0o40755)], [.file("/", contents: Data())],
        ]
        for entries in invalid {
            var writer = DebPackageWriter(control: control); writer.entries = entries
            #expect(throws: PackageFormatError.self) { try writer.data() }
        }
        var writer = DebPackageWriter(control: control)
        for bad in ["postinst", "bad/name"] {
            writer.controlFiles = [bad: Data()]
            #expect(throws: PackageFormatError.self) { try writer.data() }
        }
    }
}

struct DebArchiveReaderTests {
    static func ar(_ members: [(String, Data)]) -> Data {
        var data = Data("!<arch>\n".utf8)
        for (name, contents) in members {
            func field(_ text: String, _ width: Int) -> String {
                text + String(repeating: " ", count: width - text.count)
            }
            data.append(Data((field(name, 16) + field("0", 12) + field("0", 6) + field("0", 6) + field("100644", 8) + field(String(contents.count), 10) + "`\n").utf8))
            data.append(contents)
            if contents.count % 2 == 1 {
                data.append(0x0A)
            }
        }
        return data
    }

    static func members(of package: Data) throws -> [(String, Data)] {
        var out: [(String, Data)] = []
        var offset = 8
        while offset + 60 <= package.count {
            let header = String(decoding: package[offset ..< offset + 60], as: UTF8.self)
            let name = String(header.prefix(16)).trimmingCharacters(in: .whitespaces)
            let size = try #require(Int(header.dropFirst(48).prefix(10).trimmingCharacters(in: .whitespaces)))
            out.append((name, package.subdata(in: offset + 60 ..< offset + 60 + size)))
            offset += 60 + size + size % 2
        }
        return out
    }

    @Test func `refuses invalid archives and enforces entry limit`() throws {
        let package = try samplePackage(.roothide, compression: .gzip).data()
        let m = try Self.members(of: package)
        #expect(m.map(\.0) == ["debian-binary", "control.tar.gz", "data.tar.gz"])
        for data in [
            Data("not an archive".utf8), Self.ar([m[1], m[0], m[2]]), Self.ar([("debian-binary", Data("3.0\n".utf8)), m[1], m[2]]),
            Self.ar([m[0], m[2], m[1]]), Self.ar([m[0], m[1]]), Self.ar([m[0], m[1], m[1], m[2]]),
            Self.ar([m[0], m[1], ("data.tar.gz", m[2].1.prefix(40))]),
        ] {
            #expect(throws: PackageFormatError.self) { try DebArchiveReader.contents(of: .data(data)) }
        }
        #expect(try DebArchiveReader.contents(of: .data(Self.ar(m + [("_extra", Data("x".utf8))]))).members.last == "_extra")
        #expect(throws: PackageFormatError.self) { try DebArchiveReader.contents(of: .data(samplePackage(.rootless).data()), maximumEntryCount: 3) }
    }

    @Test(arguments: [DebCompression.none, .zstd])
    func `corrupted bytes never trap`(_ compression: DebCompression) throws {
        let original = try samplePackage(.rootless, compression: compression).data()
        var state: UInt64 = 0x5EED
        func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return state >> 33
        }
        for _ in 0 ..< 600 {
            var data = original
            for _ in 0 ..< 1 + Int(next() % 4) {
                data[Int(next() % UInt64(data.count))] = UInt8(truncatingIfNeeded: next())
            }
            _ = try? DebArchiveReader.contents(of: .data(data), contentsLimit: 4096)
            _ = try? DebArchiveReader.control(of: .data(data))
        }
    }
}

struct DpkgDebTests {
    static let dpkgDeb: String? = ["/opt/homebrew/bin/dpkg-deb", "/usr/local/bin/dpkg-deb", "/usr/bin/dpkg-deb"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @discardableResult
    static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = try URL(fileURLWithPath: #require(dpkgDeb))
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out; process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "dpkg-deb \(arguments.joined(separator: " ")): \(errText)")
        return String(decoding: data, as: UTF8.self)
    }

    @Test(.enabled(if: dpkgDeb != nil), arguments: [PackageLayout.rootless, .roothide], DebCompression.allCases)
    func `dpkg deb accepts what we write`(_ layout: PackageLayout, _ compression: DebCompression) throws {
        let scratch = try Scratch()
        let writer = try samplePackage(layout, compression: compression)
        let deb = scratch.path + "/sample.deb"
        try writer.write(toPath: deb)
        let info = try Self.run(["-I", deb])
        #expect(info.contains("new Debian package, version 2.0.") && info.contains(" Package: com.example.sample") && info.contains(" Architecture: \(layout.architecture)"))
        #expect(try info.contains(" Installed-Size: \(writer.installedSize())") && info.contains("postinst") && Self.run(["-f", deb, "Version"]) == "1.2.3-4\n")
        let listing = try Self.run(["-c", deb])
        let lines = listing.split(separator: "\n")
        let prefix = "." + layout.installPrefix
        #expect(lines.allSatisfy { $0.contains(" root/wheel ") } && lines.first?.hasSuffix(" ./") == true)
        #expect(lines.contains { $0.hasPrefix("-rwxr-xr-x root/wheel ") && $0.contains(" 3000 ") && $0.hasSuffix("\(prefix)/Library/MobileSubstrate/DynamicLibraries/Sample.dylib") })
        #expect(listing.contains("\(prefix)/usr/bin/sample-link -> sample") && listing.contains("drwx------ root/wheel"))

        let root = scratch.path + "/root", control = scratch.path + "/control"
        try Self.run(["-x", deb, root])
        try Self.run(["-e", deb, control])
        #expect(try String(contentsOfFile: root + layout.packagePath(for: "/usr/bin/sample"), encoding: .utf8) == "#!/bin/sh\necho sample\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root + layout.packagePath(for: "/usr/bin/sample-link")) == "sample")
        var status = stat()
        #expect(try lstat(root + layout.tweakLibrary(named: "Sample"), &status) == 0 && status.st_mode & 0o7777 == 0o755)
        #expect(try String(contentsOfFile: root + layout.packagePath(for: "/usr/share/" + String(repeating: "deep-directory-name/", count: 8) + "file.txt"), encoding: .utf8) == "long\n")
        #expect(lstat(control + "/postinst", &status) == 0 && status.st_mode & 0o777 == 0o755)
        #expect(try String(contentsOfFile: control + "/conffiles", encoding: .utf8) == layout.packagePath(for: "/etc/sample.conf") + "\n")
    }

    @Test(.enabled(if: dpkgDeb != nil), arguments: DebCompression.allCases)
    func `reader reads what dpkg deb writes`(_ compression: DebCompression) throws {
        let scratch = try Scratch()
        let tree = scratch.path + "/tree", deb = scratch.path + "/dpkg.deb"
        try scratch.file("tree/DEBIAN/control", "Package: com.example.dpkg\nVersion: 2:0.9~beta1\nArchitecture: iphoneos-arm64\nMaintainer: Example <example@example.com>\nDescription: Built by dpkg-deb\n\n")
        try scratch.file("tree/DEBIAN/postinst", "#!/bin/sh\nexit 0\n", mode: 0o755)
        try scratch.file("tree/var/jb/usr/bin/tool", "tool\n", mode: 0o755)
        try FileManager.default.createSymbolicLink(atPath: tree + "/var/jb/usr/bin/alias", withDestinationPath: "tool")
        try Self.run(["--root-owner-group", "-Z\(compression.rawValue)", "-b", tree, deb])
        let contents = try DebArchiveReader.contents(of: .path(deb), contentsLimit: 64)
        let control = try contents.control()
        #expect(control.package == "com.example.dpkg" && control.version.flatMap(DebianVersion.canonical) == "2:0.9~beta1")
        #expect(Set(contents.controlFiles.keys) == ["control", "postinst"])
        let byPath = Dictionary(uniqueKeysWithValues: contents.entries.map { ($0.path, $0) })
        #expect(byPath["/var/jb/usr/bin/tool"]?.contents == Data("tool\n".utf8) && byPath["/var/jb/usr/bin/tool"]?.mode == 0o755)
        #expect(byPath["/var/jb/usr/bin/alias"]?.kind == .symbolicLink(target: "tool") && byPath["/var/jb/usr/bin"]?.kind == .directory)
        #expect(contents.entries.allSatisfy { $0.userID == 0 && $0.groupID == 0 })
    }
}
