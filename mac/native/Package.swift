// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "OperatorNative", platforms: [.macOS("27.0")],
    targets: [.executableTarget(name: "OperatorNative", resources: [.copy("ThirdPartyNotices")])],
    swiftLanguageModes: [.v5])
