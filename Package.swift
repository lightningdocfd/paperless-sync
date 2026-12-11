// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-3.0-only
import PackageDescription

let package = Package(
    name: "PaperlessSync",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "PaperlessSync", targets: ["PaperlessSync"])
    ],
    targets: [
        .executableTarget(
            name: "PaperlessSync",
            dependencies: [],
            path: "Sources/PaperlessSync",
            exclude: ["icon.png", "AppIcon.icns"],
            swiftSettings: [
                // Swift 6 language mode: data-race safety is enforced as errors in
                // every configuration. This replaces the previous debug-only
                // `-strict-concurrency=complete` unsafeFlags, which only produced
                // warnings and also barred the package from being used as a dependency.
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "PaperlessSyncTests",
            dependencies: ["PaperlessSync"],
            path: "Tests/PaperlessSyncTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
