// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Plush",
    platforms: [
        .iOS("26.0"),
        .macOS(.v15),
    ],
    products: [
        // An xtool project should contain exactly one library product,
        // representing the main app.
        .library(
            name: "Plush",
            targets: ["Plush"]
        ),
    ],
    dependencies: [
        // Lightweight SVG renderer (Core Graphics, no dependencies) for vector title logos.
        .package(url: "https://github.com/swhitty/SwiftDraw", exact: "0.29.0"),
    ],
    targets: [
        .target(
            name: "Plush",
            dependencies: ["SwiftDraw"],
            resources: [.copy("Resources/LooStream.txt")],
            linkerSettings: [
                // Record the real SDK version (not the deployment target) in the binary,
                // otherwise iOS 26+ runs the app in compatibility mode without Liquid Glass.
                .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "ios", "-Xlinker", "26.0", "-Xlinker", "27.1"]),
            ]
        ),
    ]
)
