// swift-tools-version: 5.9
// ApelinCore and ApelinProtocol link into root processes and stay system-only.

import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ConciseMagicFile"),
]

let package = Package(
    name: "ApelinKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ApelinCore", targets: ["ApelinCore"]),
        .library(name: "ApelinProtocol", targets: ["ApelinProtocol"]),
        .library(name: "ApelinEnvironment", targets: ["ApelinEnvironment"]),
        .library(name: "ApelinBuild", targets: ["ApelinBuild"]),
        .library(name: "ApelinProject", targets: ["ApelinProject"]),
        .library(name: "ApelinGit", targets: ["ApelinGit"]),
        .library(name: "ApelinConsole", targets: ["ApelinConsole"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Lakr233/libgit2.xcframework.git", from: "1.0.0"),
        .package(url: "https://github.com/Lakr233/libarchive.xcframework.git", from: "1.0.0"),
        .package(path: "../ApelinFormats"),
        .package(path: "../ApelinToolchain"),
    ],
    targets: [
        .target(name: "ApelinCore", swiftSettings: swiftSettings),
        .target(name: "ApelinProtocol", dependencies: ["ApelinCore"], swiftSettings: swiftSettings),
        .target(
            name: "ApelinEnvironment",
            dependencies: [
                "ApelinCore", "ApelinProtocol", "ApelinGit", "ApelinProject",
                .product(name: "ArchiveKit", package: "libarchive.xcframework"),
                .product(name: "ApelinMachO", package: "ApelinFormats"),
                .product(name: "ApelinDebian", package: "ApelinFormats"),
                .product(name: "ApelinDebArchive", package: "ApelinFormats"),
                .product(name: "ApelinToolchain", package: "ApelinToolchain"),
            ],
            swiftSettings: swiftSettings,
        ),
        .target(
            name: "ApelinBuild",
            dependencies: [
                "ApelinCore", "ApelinProtocol", "ApelinProject",
                .product(name: "ApelinMachO", package: "ApelinFormats"),
                .product(name: "ApelinCodeSign", package: "ApelinFormats"),
                .product(name: "ApelinDebian", package: "ApelinFormats"),
                .product(name: "ApelinDebArchive", package: "ApelinFormats"),
            ],
            swiftSettings: swiftSettings,
        ),
        .target(name: "ApelinProject", dependencies: ["ApelinCore", "ApelinProtocol"], swiftSettings: swiftSettings),
        .target(
            name: "ApelinGit",
            dependencies: [
                "ApelinCore",
                "ApelinGitOptions",
                .product(name: "GitKit", package: "libgit2.xcframework"),
            ],
            swiftSettings: swiftSettings,
        ),
        .target(name: "ApelinGitOptions"),
        .executableTarget(
            name: "apelin-environment-harness",
            dependencies: [
                "ApelinCore", "ApelinProtocol", "ApelinEnvironment",
                .product(name: "ApelinDebArchive", package: "ApelinFormats"),
            ],
            path: "Tests/EnvironmentHarness",
            swiftSettings: swiftSettings,
        ),
        .target(name: "ApelinConsole", dependencies: ["ApelinCore", "ApelinProtocol"], swiftSettings: swiftSettings),

        .testTarget(name: "ApelinCoreTests", dependencies: ["ApelinCore"]),
        .testTarget(name: "ApelinProtocolTests", dependencies: ["ApelinProtocol"]),
        .testTarget(
            name: "ApelinEnvironmentTests",
            dependencies: [
                "ApelinEnvironment", "ApelinGit", "ApelinProject", "ApelinProtocol",
                .product(name: "ApelinToolchain", package: "ApelinToolchain"),
                .product(name: "ArchiveKit", package: "libarchive.xcframework"),
                .product(name: "ApelinDebArchive", package: "ApelinFormats"),
                .product(name: "ApelinDebian", package: "ApelinFormats"),
            ],
        ),
        .testTarget(name: "ApelinBuildTests", dependencies: [
            "ApelinBuild", "ApelinProject",
            .product(name: "ApelinMachO", package: "ApelinFormats"),
            .product(name: "ApelinDebArchive", package: "ApelinFormats"),
        ]),
        .testTarget(name: "ApelinProjectTests", dependencies: ["ApelinProject"]),
        .testTarget(name: "ApelinGitTests", dependencies: ["ApelinGit"]),
        .testTarget(name: "ApelinConsoleTests", dependencies: ["ApelinConsole", "ApelinCore", "ApelinProtocol"]),
    ],
    swiftLanguageVersions: [.v5],
)
