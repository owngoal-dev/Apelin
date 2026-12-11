// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ApelinDiagnostics",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ApelinDiagnosticsWorker", targets: ["ApelinDiagnosticsWorker"]),
        .library(name: "ApelinLogReaderWorker", targets: ["ApelinLogReaderWorker"]),
    ],
    dependencies: [
        .package(url: "https://github.com/owngoal-dev/icli.git", from: "1.0.0"),
        .package(path: "../ApelinKit"),
    ],
    targets: [
        // Foundation-only log types kept minimal for ApelinLogReaderWorker's root closure.
        .target(name: "ApelinDiagnosticsCore"),
        .target(name: "ApelinLogReaderSPI", linkerSettings: [.linkedFramework("Foundation")]),
        .target(name: "ApelinLogReader", dependencies: ["ApelinDiagnosticsCore", "ApelinLogReaderSPI"]),
        .target(
            name: "ApelinLogReaderWorker",
            dependencies: [
                "ApelinLogReader",
                .product(name: "ApelinCore", package: "ApelinKit"),
                .product(name: "ApelinProtocol", package: "ApelinKit"),
            ],
            swiftSettings: [.enableUpcomingFeature("ConciseMagicFile")],
        ),
        // Ported from Xrash (MIT); LICENSE lives beside the sources.
        .target(
            name: "ApelinCrash",
            exclude: ["LICENSE"],
            swiftSettings: [.enableUpcomingFeature("ConciseMagicFile")],
        ),
        .target(
            name: "ApelinDiagnosticsWorker",
            dependencies: [
                "ApelinDiagnosticsCore", "ApelinCrash", "ApelinLogReaderWorker",
                .product(name: "IcliKit", package: "icli", condition: .when(platforms: [.iOS])),
                .product(name: "ApelinCore", package: "ApelinKit"),
                .product(name: "ApelinProtocol", package: "ApelinKit"),
            ],
            swiftSettings: [.enableUpcomingFeature("ConciseMagicFile")],
        ),
        .testTarget(name: "ApelinLogReaderTests", dependencies: ["ApelinLogReader"]),
        .testTarget(name: "ApelinCrashTests", dependencies: ["ApelinCrash"], resources: [.copy("Fixtures")]),
        .testTarget(
            name: "ApelinDiagnosticsWorkerTests",
            dependencies: [
                "ApelinDiagnosticsWorker", "ApelinLogReaderWorker",
                .product(name: "ApelinCore", package: "ApelinKit"),
                .product(name: "ApelinProtocol", package: "ApelinKit"),
            ],
            resources: [.copy("Fixtures")],
        ),
    ],
)
