// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Momus",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "MomusDaemon", targets: ["MomusDaemon"]),
        .executable(name: "MomusCapture", targets: ["MomusCapture"]),
        .executable(name: "momus", targets: ["MomusCLI"]),
        .library(name: "MomusShared", targets: ["MomusShared"]),
        .library(name: "MomusStorage", targets: ["MomusStorage"]),
        .library(name: "MomusServer", targets: ["MomusServer"]),
        .library(name: "MomusManagement", targets: ["MomusManagement"]),
    ],
    targets: [
        .target(
            name: "MomusShared",
            path: "Sources/MomusShared"
        ),
        .target(
            name: "MomusStorage",
            dependencies: ["MomusShared"],
            path: "Sources/MomusStorage",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "MomusManagement",
            dependencies: ["MomusShared"],
            path: "Sources/MomusManagement"
        ),
        .target(
            name: "MomusServer",
            dependencies: [
                "MomusShared",
                "MomusStorage",
                "MomusManagement",
            ],
            path: "Sources/MomusServer"
        ),
        .executableTarget(
            name: "MomusDaemon",
            dependencies: [
                "MomusShared",
                "MomusStorage",
                "MomusManagement",
                "MomusServer",
            ],
            path: "Sources/MomusDaemon"
        ),
        .executableTarget(
            name: "MomusCapture",
            dependencies: ["MomusShared"],
            path: "Sources/MomusCapture",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
            ]
        ),
        .executableTarget(
            name: "MomusCLI",
            dependencies: [
                "MomusShared",
                "MomusManagement",
                "MomusStorage",
                "MomusServer",
            ],
            path: "Sources/MomusCLI"
        ),
        .testTarget(
            name: "MomusTests",
            dependencies: [
                "MomusShared",
                "MomusStorage",
                "MomusManagement",
                "MomusServer",
            ],
            path: "Tests/MomusTests"
        ),
    ]
)
