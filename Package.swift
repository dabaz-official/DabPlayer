// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DabPlayer",
    platforms: [
        .iOS(.v15),
        .macOS(.v13)
    ],
    products: [
        .library(name: "DabPlayer", targets: ["DabPlayer"])
    ],
    targets: [
        .target(
            name: "CDabPlayerRing",
            path: "Sources/CDabPlayerRing"
        ),
        .target(
            name: "DabPlayer",
            dependencies: ["CDabPlayerRing"],
            path: "Sources/DabPlayer"
        ),
        .testTarget(
            name: "DabPlayerTests",
            dependencies: ["DabPlayer"],
            path: "Tests/DabPlayerTests",
            exclude: ["Fixtures", "Support/local_http_server.py"]
        )
    ]
)
