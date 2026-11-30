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
        // APNs needs HTTP/2, which AsyncHTTPClient does the same way on macOS and Linux.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
        // CryptoKit's API for Linux, where CryptoKit doesn't exist.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
    ],
    targets: [
        .target(name: "CorvidShared"),
        // Conversations are stored in SQLite, which macOS ships and Linux gets from libsqlite3-dev.
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(
            name: "CorvidClient",
            dependencies: ["CorvidShared"]
        ),
        .executableTarget(
            name: "CorvidServer",
            dependencies: [
                "CorvidShared", "CSQLite",
                .product(name: "SwiftAgentCore", package: "SwiftAgentCore"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            // SwiftAgentCore's protocols aren't Sendable yet.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CorvidServerTests",
            dependencies: [
                "CorvidServer", "CorvidShared",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
