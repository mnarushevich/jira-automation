// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "JiraCodex",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "JiraCodex", targets: ["JiraCodexMac"]),
        .executable(name: "JiraCodexCoreChecks", targets: ["JiraCodexCoreChecks"]),
        .library(name: "JiraCodexCore", targets: ["JiraCodexCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/mysql-nio.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.98.0"),
    ],
    targets: [
        .target(
            name: "JiraCodexCore",
            dependencies: [
                .product(name: "MySQLNIO", package: "mysql-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .executableTarget(
            name: "JiraCodexMac",
            dependencies: ["JiraCodexCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .executableTarget(
            name: "JiraCodexCoreChecks",
            dependencies: ["JiraCodexCore"]
        ),
        .testTarget(
            name: "JiraCodexCoreTests",
            dependencies: ["JiraCodexCore"],
            path: "tests/JiraCodexCoreTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
