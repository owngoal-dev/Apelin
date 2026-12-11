// DebianControl tests copied from Irisin (MIT, OwnGoal Studio).

import ApelinDebian
import Foundation
import Testing

struct DebianControlFileTests {
    @Test func `parses continuation and literal hash and rejects malformed`() throws {
        let fields = try DebianControl.parse("Package: aa\nDepends: bb,\n\tcc\nDescription: text # is literal\nConffiles:\n /etc/aa digest\n")
        #expect(fields["depends"] == "bb, cc")
        #expect(fields["description"] == "text # is literal")
        #expect(fields["conffiles"] == " /etc/aa digest")
        for bad in ["Package: aa\nDepends: bb\nDepends: cc", " depends on nothing", "Package: aa\ninvalid", "Package: aa\nDepends: bb\0cc"] {
            #expect(throws: (any Error).self) { try DebianControl.parse(bad) }
        }
    }

    @Test func `renders folds subscript and round trips`() throws {
        var control = DebianControlFile(
            package: "com.example.tool", version: "1.0-1", architecture: "iphoneos-arm64",
            description: "An example tool\nIt does one thing.\n\n  verbatim line",
        )
        control["Maintainer"] = "Example <example@example.com>"
        control["Depends"] = "firmware (>= 16.0)"
        control["Installed-Size"] = "12"
        let rendered = try control.rendered()
        #expect(rendered == """
        Package: com.example.tool
        Version: 1.0-1
        Architecture: iphoneos-arm64
        Description: An example tool
         It does one thing.
         .
           verbatim line
        Maintainer: Example <example@example.com>
        Depends: firmware (>= 16.0)
        Installed-Size: 12

        """)
        let roundTripped = try DebianControlFile(parsing: rendered)
        #expect(roundTripped.fields.map(\.name) == control.fields.map(\.name))
        #expect(try roundTripped.rendered() == rendered)

        control["version"] = "2"
        #expect(control["VERSION"] == "2")
        control["Conffiles"] = "\n/etc/example.conf 0123"
        let withEmptyHead = try control.rendered()
        #expect(withEmptyHead.hasSuffix("Conffiles:\n /etc/example.conf 0123\n"))
        #expect(try DebianControlFile(parsing: withEmptyHead)["Conffiles"] == "\n/etc/example.conf 0123")

        control["Architecture"] = nil
        #expect(control.architecture == nil)
        #expect(throws: PackageFormatError.self) { try control.rendered() }
    }

    @Test(arguments: [
        ("Package", "A.upper"), ("Package", "a"), ("Package", "-dash"), ("Package", "has space"),
        ("Version", "1.0-"), ("Version", ""), ("Version", "1 0"), ("Architecture", "two words"),
        ("Description", "\nno synopsis"), ("Depends", "a\rb"), ("Depends", "a\u{0}b"), ("Depends", ""),
        ("", "v"), ("#Comment", "v"), ("-Dash", "v"), ("Has:Colon", "v"), ("Has Space", "v"),
    ])
    func `refuses invalid fields`(_ field: String, _ value: String) {
        var control = DebianControlFile(package: "com.example", version: "1.0", architecture: "all", description: "x")
        control[field] = value
        #expect(throws: PackageFormatError.self) { try control.rendered() }
    }
}

struct PackageLayoutTests {
    @Test func `flavor table paths and placeholders`() throws {
        #expect(PackageLayout.rootless.installPrefix == "/var/jb" && PackageLayout.rootless.architecture == "iphoneos-arm64" && PackageLayout.rootless.rootfsPrefix == "")
        #expect(PackageLayout.roothide.installPrefix == "" && PackageLayout.roothide.architecture == "iphoneos-arm64e" && PackageLayout.roothide.rootfsPrefix == "/rootfs")
        #expect(try PackageLayout.rootless.packagePath(for: "/") == "/var/jb")
        #expect(try PackageLayout.roothide.packagePath(for: "/") == "/")
        #expect(try PackageLayout.rootless.tweakLibrary(named: "Hook") == "/var/jb/Library/MobileSubstrate/DynamicLibraries/Hook.dylib")
        #expect(try PackageLayout.rootless.tweakFilter(named: "Hook") == "/var/jb/Library/MobileSubstrate/DynamicLibraries/Hook.plist")
        #expect(try PackageLayout.roothide.tweakLibrary(named: "Hook.dylib") == "/Library/MobileSubstrate/DynamicLibraries/Hook.dylib")

        let plist = "<string>@PREFIX@/usr/libexec/apelind</string><string>@ROOTFS@/usr/lib</string>"
        #expect(PackageLayout.rootless.substitutingPlaceholders(in: plist) == "<string>/var/jb/usr/libexec/apelind</string><string>/usr/lib</string>")
        #expect(PackageLayout.roothide.substitutingPlaceholders(in: plist) == "<string>/usr/libexec/apelind</string><string>/rootfs/usr/lib</string>")

        #expect(try PackagePath.relative("./") == "" && PackagePath.relative("./usr/bin/") == "usr/bin" && PackagePath.relative("usr/./bin/x") == "usr/bin/x")
        #expect(throws: PackageFormatError.self) { try PackagePath.relative("/etc/passwd") }
        #expect(throws: PackageFormatError.self) { try PackagePath.relative("./usr/../../etc") }
    }

    @Test(arguments: ["usr/bin/x", "/usr//bin", "/usr/bin/", "/usr/./bin", "/usr/../etc", "/var/jb/usr/bin/x", "/rootfs/usr/lib", "/a\u{0}b", "/a\nb", ""])
    func `refuses non canonical logical paths`(_ path: String) {
        #expect(throws: PackageFormatError.self) { try PackageLayout.rootless.packagePath(for: path) }
        #expect(throws: PackageFormatError.self) { try PackageLayout.roothide.packagePath(for: path) }
    }

    @Test(arguments: ["", ".", "..", "a/b", ".dylib", "a\u{0}"])
    func `refuses bad tweak names`(_ name: String) {
        #expect(throws: PackageFormatError.self) { try PackageLayout.rootless.tweakLibrary(named: name) }
    }
}
