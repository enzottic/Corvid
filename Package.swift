// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentHarness",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "HarnessShared", targets: ["HarnessShared"]),
        .library(name: "HarnessClient", targets: ["HarnessClient"]),
        .executable(name: "harness-server", targets: ["HarnessServer"]),
    ],
    dependencies: [
        .package(path: "Vendor/SwiftAgentCore"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
    ],
    targets: [
        .target(name: "HarnessShared"),
        .target(
            name: "HarnessClient",
            dependencies: ["HarnessShared"]
        ),
        .executableTarget(
            name: "HarnessServer",
            dependencies: [
                "HarnessShared",
                .product(name: "SwiftAgentCore", package: "SwiftAgentCore"),
                .product(name: "Hummingbird", package: "hummingbird"),
            ],
            // SwiftAgentCore's protocols aren't Sendable yet.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "HarnessServerTests",
            dependencies: ["HarnessServer", "HarnessShared"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
