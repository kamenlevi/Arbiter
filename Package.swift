// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Arbiter",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ArbiterKit", targets: ["ArbiterKit"]),
        .executable(name: "arbiter", targets: ["ArbiterCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
    ],
    targets: [
        .target(name: "ArbiterKit"),
        .executableTarget(
            name: "ArbiterCLI",
            dependencies: [
                "ArbiterKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "ArbiterApp",
            dependencies: ["ArbiterKit"]
        ),
        .testTarget(name: "ArbiterKitTests", dependencies: ["ArbiterKit"]),
    ]
)
