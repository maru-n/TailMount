// swift-tools-version: 6.0
import PackageDescription

// The app still builds with the upstream Xcode project. This small target lets
// discovery run and be tested without File Provider signing or SSH credentials.
let package = Package(
    name: "TailMountDiscovery",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TailMountDiscovery", targets: ["TailMountDiscovery"]),
        .executable(name: "tailmount-discover", targets: ["DiscoveryCommand"]),
    ],
    targets: [
        .target(name: "TailMountDiscovery", path: "CoreKit/Tailscale"),
        .executableTarget(
            name: "DiscoveryCommand",
            dependencies: ["TailMountDiscovery"],
            path: "Tools/DiscoveryCommand"
        ),
        .testTarget(
            name: "TailMountDiscoveryTests",
            dependencies: ["TailMountDiscovery"],
            path: "DiscoveryTests"
        ),
    ]
)
