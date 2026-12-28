// swift-tools-version: 6.1
// kwwk's manifest declares tools 6.1, so a package that depends on it cannot
// declare less.

import PackageDescription

let package = Package(
    name: "ApelinAgent",
    platforms: [
        .iOS(.v16),
        // kwwk declares macOS 14; macOS is only the test host here.
        .macOS(.v14),
    ],
    products: [
        .library(name: "ApelinAgentWorker", targets: ["ApelinAgentWorker"]),
    ],
    dependencies: [
        // yellowplushq/kwwk main after v0.1.182 (b1d09796, kwwk#439); bump deliberately (#73, #88).
        .package(url: "https://github.com/yellowplushq/kwwk.git", revision: "b1d097964c11a40f8704217f05a2c2cde1c0089c"),
        // Hold swift-nio below 2.104.0: ByteToMessageHandler's ~Copyable decoder
        // aborts apelin-agent's sign-in loopback on iOS < 18.
        .package(url: "https://github.com/apple/swift-nio.git", "2.98.0" ..< "2.104.0"),
        .package(path: "../ApelinKit"),
        .package(path: "../ApelinToolHost"),
    ],
    targets: [
        .target(
            name: "ApelinAgentWorker",
            dependencies: [
                .product(name: "KWWKAgent", package: "kwwk"),
                .product(name: "KWWKAI", package: "kwwk"),
                // Binds the swift-nio ceiling above to every build of apelin-agent.
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "ApelinProtocol", package: "ApelinKit"),
                .product(name: "ApelinCore", package: "ApelinKit"),
                .product(name: "ApelinProject", package: "ApelinKit"),
                .product(name: "ApelinToolCore", package: "ApelinToolHost"),
            ],
            path: "Sources",
        ),
        .testTarget(
            name: "ApelinAgentTests",
            dependencies: [
                "ApelinAgentWorker",
                .product(name: "KWWKAgent", package: "kwwk"),
                .product(name: "KWWKAI", package: "kwwk"),
                .product(name: "ApelinCore", package: "ApelinKit"),
                .product(name: "ApelinProtocol", package: "ApelinKit"),
                .product(name: "ApelinToolCore", package: "ApelinToolHost"),
            ],
            path: "Tests",
            exclude: ["ApelinAgentLiveTests"],
        ),
        .testTarget(
            name: "ApelinAgentLiveTests",
            dependencies: [
                "ApelinAgentWorker",
                .product(name: "KWWKAI", package: "kwwk"),
                .product(name: "ApelinProtocol", package: "ApelinKit"),
            ],
            path: "Tests/ApelinAgentLiveTests",
        ),
    ],
    swiftLanguageModes: [.v6],
)
