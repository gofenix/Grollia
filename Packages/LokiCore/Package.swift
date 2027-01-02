// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LokiCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "LokiCore", targets: ["LokiCore"]),
        .library(name: "LokiMLXEngine", targets: ["LokiMLXEngine"]),
        .executable(name: "LokiMLXWorker", targets: ["LokiMLXWorker"]),
        .executable(name: "LokiSmoke", targets: ["LokiSmoke"]),
        .executable(name: "LokiDogfood", targets: ["LokiDogfood"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "2.31.3"),
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.31.3")),
    ],
    targets: [
        .target(name: "LokiCore"),
        .target(name: "LokiMLXEngine", dependencies: [
            "LokiCore",
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "MLX", package: "mlx-swift"),
        ]),
        .executableTarget(name: "LokiMLXWorker", dependencies: ["LokiMLXEngine", "LokiCore"]),
        .executableTarget(name: "LokiSmoke", dependencies: ["LokiCore"]),
        .executableTarget(name: "LokiDogfood", dependencies: ["LokiCore"]),
        .testTarget(name: "LokiCoreTests", dependencies: [
            "LokiCore", "LokiMLXEngine", "LokiMLXWorker",
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        ])
    ],
    swiftLanguageModes: [.v6]
)
