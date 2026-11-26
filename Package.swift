// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Corvid",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "CorvidShared", targets: ["CorvidShared"]),
        .library(name: "CorvidClient", targets: ["CorvidClient"]),
        .executable(name: "corvid-server", targets: ["CorvidServer"]),
    ],
    dependencies: [
        .package(path: "Vendor/SwiftAgentCore"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
    ],
    targets: [
        .target(name: "CorvidShared"),
        .target(
            name: "CorvidClient",
            dependencies: ["CorvidShared"]
        ),
        .executableTarget(
            name: "CorvidServer",
            dependencies: [
                "CorvidShared",
                .product(name: "SwiftAgentCore", package: "SwiftAgentCore"),
                .product(name: "Hummingbird", package: "hummingbird"),
            ],
            // SwiftAgentCore's protocols aren't Sendable yet.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CorvidServerTests",
            dependencies: ["CorvidServer", "CorvidShared"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
