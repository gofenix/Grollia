// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LokiCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "LokiCore", targets: ["LokiCore"]),
        .executable(name: "LokiSmoke", targets: ["LokiSmoke"]),
        .executable(name: "LokiDogfood", targets: ["LokiDogfood"]),
    ],
    targets: [
        .target(name: "LokiCore"),
        .executableTarget(name: "LokiSmoke", dependencies: ["LokiCore"]),
        .executableTarget(name: "LokiDogfood", dependencies: ["LokiCore"]),
        .testTarget(name: "LokiCoreTests", dependencies: ["LokiCore"])
    ],
    swiftLanguageModes: [.v6]
)
