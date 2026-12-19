// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AutoCenter",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "AutoCenterCore",
            targets: ["AutoCenterCore"]
        ),
        .executable(
            name: "AutoCenter",
            targets: ["AutoCenter"]
        )
    ],
    targets: [
        .target(
            name: "AutoCenterCore",
            dependencies: [],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny")
            ]
        ),
        .executableTarget(
            name: "AutoCenter",
            dependencies: ["AutoCenterCore"],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "AutoCenterCoreTests",
            dependencies: ["AutoCenterCore"]
        )
    ]
)
