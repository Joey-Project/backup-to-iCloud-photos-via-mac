// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HomePhotoVaultMac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "VaultReceiver", targets: ["VaultReceiver"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", exact: "4.122.2"),
        .package(url: "https://github.com/vapor/jwt-kit.git", exact: "5.9.2"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(name: "VaultStorage", dependencies: ["CSQLite"], path: "Sources/VaultStorage"),
        .executableTarget(
            name: "VaultReceiver",
            dependencies: [
                "VaultStorage",
                .product(name: "Vapor", package: "vapor"),
                .product(name: "JWTKit", package: "jwt-kit"),
            ],
            path: "Sources/VaultReceiver"
        ),
        .testTarget(
            name: "VaultReceiverTests",
            dependencies: [
                "VaultReceiver",
                "VaultStorage",
                .product(name: "XCTVapor", package: "vapor"),
                .product(name: "JWTKit", package: "jwt-kit"),
            ],
            path: "Tests/VaultReceiverTests"
        ),
        .testTarget(
            name: "VaultStorageTests",
            dependencies: ["VaultStorage"],
            path: "Tests/VaultStorageTests"
        ),
    ]
)
