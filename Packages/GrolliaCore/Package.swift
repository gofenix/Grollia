// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GrolliaCore",
    platforms: [.macOS("27.0")],
    products: [.library(name: "GrolliaCore", targets: ["GrolliaCore"])],
    targets: [
        .target(name: "GrolliaCore"),
        .testTarget(name: "GrolliaCoreTests", dependencies: ["GrolliaCore"])
    ],
    swiftLanguageModes: [.v6]
)
