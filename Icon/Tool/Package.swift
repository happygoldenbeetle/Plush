// swift-tools-version: 6.0
// Compiles Icon/AppIcon.icon into Assets.car with AssetKit (no Xcode needed).
import Foundation
import PackageDescription

// make-icon.sh clones AssetKit here.
let assetKit = ProcessInfo.processInfo.environment["HOME"]! + "/.cache/plushicon/AssetKit"

let package = Package(
    name: "PlushIcon",
    dependencies: [
        .package(path: assetKit),
    ],
    targets: [
        .executableTarget(name: "plushicon", dependencies: [.product(name: "AssetKit", package: "AssetKit")]),
    ]
)
