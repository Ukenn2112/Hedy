// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HedyKit",
    platforms: [.iOS("26.4"), .macOS("26.0")],
    products: [
        .library(name: "HedyKit", targets: ["HedyKit"]),
        .executable(name: "hedy-cli", targets: ["hedy-cli"]),
    ],
    targets: [
        .target(name: "HedyKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "hedy-cli", dependencies: ["HedyKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "HedyKitTests", dependencies: ["HedyKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
