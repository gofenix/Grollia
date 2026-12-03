// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "IoriCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "IoriCore", targets: ["IoriCore"]),
        .executable(name: "IoriSmoke", targets: ["IoriSmoke"]),
        .executable(name: "IoriDogfood", targets: ["IoriDogfood"]),
    ],
    targets: [
        .target(name: "IoriCore"),
        .executableTarget(name: "IoriSmoke", dependencies: ["IoriCore"]),
        .executableTarget(name: "IoriDogfood", dependencies: ["IoriCore"]),
        .testTarget(name: "IoriCoreTests", dependencies: ["IoriCore"])
    ],
    swiftLanguageModes: [.v6]
)
