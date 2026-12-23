// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Polylens",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
    ],
    products: [
        .library(name: "PolylensCore", targets: ["PolylensCore"]),
        .library(name: "PolylensAppUI", targets: ["PolylensAppUI"]),
        .library(name: "PolylensExtensionCore", targets: ["PolylensExtensionCore"])
    ],
    targets: [
        .target(name: "PolylensCore"),
        .target(name: "PolylensAppUI", dependencies: ["PolylensCore"]),
        .target(name: "PolylensExtensionCore", dependencies: ["PolylensCore"]),
        .testTarget(name: "PolylensCoreTests", dependencies: ["PolylensCore"]),
        .testTarget(name: "PolylensAppUITests", dependencies: ["PolylensAppUI"]),
        .testTarget(name: "PolylensExtensionCoreTests", dependencies: ["PolylensExtensionCore"])
    ]
)
