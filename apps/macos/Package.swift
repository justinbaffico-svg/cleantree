// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CleanTree",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "CleanTreeKit",
            targets: ["CleanTreeKit"]
        ),
        .executable(
            name: "CleanTreeApp",
            targets: ["CleanTreeApp"]
        )
    ],
    targets: [
        .target(
            name: "CleanTreeKit",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("DiskArbitration")
            ]
        ),
        .executableTarget(
            name: "CleanTreeApp",
            dependencies: ["CleanTreeKit"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuickLookUI")
            ]
        ),
        .testTarget(
            name: "CleanTreeAppTests",
            dependencies: ["CleanTreeKit", "CleanTreeApp"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
