// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-3.0-only
import PackageDescription

let package = Package(
    name: "PaperlessSync",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "PaperlessSync", targets: ["PaperlessSyncApp"])
    ],
    targets: [
        .executableTarget(
            name: "PaperlessSyncApp",
            dependencies: ["PaperlessSyncCore"],
            path: "Sources/PaperlessSyncApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "PaperlessSyncShared",
            path: "Sources/PaperlessSyncShared",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "PaperlessSyncCore",
            dependencies: ["PaperlessSyncShared"],
            path: "Sources/PaperlessSyncCore",
            exclude: ["Resources"],
            swiftSettings: [
                // Swift 6 language mode: data-race safety is enforced as errors in
                // every configuration.
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "PaperlessSyncTests",
            dependencies: ["PaperlessSyncCore", "PaperlessSyncShared"],
            path: "Tests/PaperlessSyncTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
