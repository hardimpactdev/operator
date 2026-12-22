// swift-tools-version: 6.2
import PackageDescription

// Operator's logic without UI. OperatorCore imports no UI framework; OperatorPlatform holds the macOS
// services; OperatorCommands holds voice commands. The app (../App) adds the SwiftUI layer.
let package = Package(
    name: "OperatorKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "OperatorCore", targets: ["OperatorCore"]),
        .library(name: "OperatorPlatform", targets: ["OperatorPlatform"]),
        .library(name: "OperatorCommands", targets: ["OperatorCommands"]),
        .executable(name: "operator-headless", targets: ["operator-headless"]),
    ],
    targets: [
        .target(name: "OperatorCore"),
        .target(name: "OperatorPlatform", dependencies: ["OperatorCore"]),
        .target(name: "OperatorCommands", dependencies: ["OperatorCore", "OperatorPlatform"]),
        .executableTarget(name: "operator-headless", dependencies: ["OperatorCore", "OperatorPlatform"]),
        .testTarget(name: "OperatorCoreTests", dependencies: ["OperatorCore"]),
        .testTarget(name: "OperatorPlatformTests", dependencies: ["OperatorPlatform"]),
        .testTarget(name: "OperatorCommandsTests", dependencies: ["OperatorCommands", "OperatorCore"]),
    ]
)
