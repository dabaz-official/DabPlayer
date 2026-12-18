// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DabPlayerSpike",
    platforms: [
        .iOS(.v15),
        .macOS(.v13)
    ],
    products: [
        .library(name: "DabPlayerSpike", targets: ["DabPlayerSpike"])
    ],
    targets: [
        .target(name: "DabPlayerSpike"),
        .testTarget(name: "DabPlayerSpikeTests", dependencies: ["DabPlayerSpike"])
    ]
)
