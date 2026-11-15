// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GrolliaCore",
    platforms: [.macOS("27.0")],
    products: [.library(name: "GrolliaCore", targets: ["GrolliaCore"]), .executable(name: "GrolliaSmoke", targets: ["GrolliaSmoke"])],
    targets: [
        .target(name: "GrolliaCore"),
        .executableTarget(name: "GrolliaSmoke", dependencies: ["GrolliaCore"]),
        .testTarget(name: "GrolliaCoreTests", dependencies: ["GrolliaCore"])
    ],
    swiftLanguageModes: [.v6]
)
