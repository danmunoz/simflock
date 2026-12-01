// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "simflock",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "simflock", targets: ["simflock"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.0"),
    ],
    targets: [
        .target(name: "SimflockCore"),
        .executableTarget(
            name: "simflock",
            dependencies: [
                "SimflockCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        // Fakes for the four injection protocols, shared by every test target. Not a product.
        .target(name: "SimflockTestSupport", dependencies: ["SimflockCore"]),
        .testTarget(
            name: "SimflockCoreTests",
            dependencies: ["SimflockCore", "SimflockTestSupport"]
        ),
        // Drives the state lock and store from separate processes for tier 2. Not a product.
        .executableTarget(name: "simflock-testhelper", dependencies: ["SimflockCore"]),
        // A fake `simctl` and `simslim` with state on disk, for tier 2 (SIMFLOCK_SIMCTL, SIMFLOCK_SIMSLIM).
        // Not a product: never installed.
        .executableTarget(name: "simflock-fakesim"),
        .testTarget(
            name: "SimflockProcessTests",
            dependencies: ["simflock", "simflock-testhelper", "simflock-fakesim", "SimflockCore", "SimflockTestSupport"]
        ),
        // Tier 3: real simctl and SimSlim. Skipped unless SIMFLOCK_REAL_SIMS=1.
        .testTarget(
            name: "SimflockRealSimTests",
            dependencies: ["SimflockCore", "SimflockTestSupport", "simflock"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
