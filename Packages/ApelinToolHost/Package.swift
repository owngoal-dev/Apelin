// swift-tools-version:5.9
// Agent-tool-extension protocol (system libraries only — ApelinToolHost links into apelind).

import PackageDescription

let package = Package(
    name: "ApelinToolHost",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ApelinToolCore", targets: ["ApelinToolCore"]),
        .library(name: "ApelinToolHost", targets: ["ApelinToolHost"]),
        .library(name: "ApelinToolExtension", targets: ["ApelinToolExtension"]),
    ],
    targets: [
        .target(name: "ApelinToolCore"),
        .target(name: "ApelinToolHost", dependencies: ["ApelinToolCore"]),
        .target(name: "ApelinToolExtension", dependencies: ["ApelinToolCore"]),
        .executableTarget(name: "FakeToolExtension", dependencies: ["ApelinToolExtension"]),
        .testTarget(
            name: "ApelinToolHostTests",
            dependencies: ["ApelinToolHost", "ApelinToolExtension", "FakeToolExtension"],
        ),
    ],
)
