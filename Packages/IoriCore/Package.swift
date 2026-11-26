// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "IoriCore",
    platforms: [.macOS("27.0")],
    products: [.library(name: "IoriCore", targets: ["IoriCore"]), .executable(name: "IoriSmoke", targets: ["IoriSmoke"])],
    targets: [
        .target(name: "IoriCore"),
        .executableTarget(name: "IoriSmoke", dependencies: ["IoriCore"]),
        .testTarget(name: "IoriCoreTests", dependencies: ["IoriCore"])
    ],
    swiftLanguageModes: [.v6]
)
