// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ApelinFormats",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ApelinMachO", targets: ["ApelinMachO"]),
        .library(name: "ApelinDebian", targets: ["ApelinDebian"]),
        .library(name: "ApelinDebArchive", targets: ["ApelinDebArchive"]),
        .library(name: "ApelinCodeSign", targets: ["ApelinCodeSign"]),
    ],
    dependencies: [
        // Shared with icli/Irisin so ArchiveKit resolves to one libarchive static binary.
        .package(url: "https://github.com/Lakr233/libarchive.xcframework.git", from: "1.0.0"),
    ],
    targets: [
        .target(name: "ApelinMachO"),
        .target(name: "ApelinDebian"),
        .target(name: "ApelinCodeSign", exclude: ["LICENSE"]),
        .target(name: "ApelinDebArchive", dependencies: ["ApelinDebian", .product(name: "ArchiveKit", package: "libarchive.xcframework")]),
        .testTarget(
            name: "ApelinMachOTests",
            dependencies: ["ApelinMachO"],
            exclude: ["Fixtures/build.sh", "Fixtures/fixture.c", "Fixtures/pointer-auth.c"],
            resources: [.copy("Fixtures/binaries")],
        ),
        .testTarget(name: "ApelinDebianTests", dependencies: ["ApelinDebian"], resources: [.copy("Fixtures")]),
        .testTarget(
            name: "ApelinCodeSignTests",
            dependencies: ["ApelinCodeSign", "ApelinMachO"],
            exclude: ["Fixtures/build.sh", "Fixtures/fixture.c"],
            resources: [.copy("Fixtures/input"), .copy("Fixtures/expected"), .copy("Fixtures/entitlements.plist")],
        ),
        .testTarget(name: "ApelinDebArchiveTests", dependencies: ["ApelinDebArchive", "ApelinDebian"]),
    ],
    swiftLanguageModes: [.v6],
)
