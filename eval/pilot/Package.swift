// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TatlinPilot",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "Tatlin", path: "../.."),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.15.4"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "2.31.3"),
    ],
    targets: [.executableTarget(name: "TatlinPilot", dependencies: [
        .product(name: "TatlinKit", package: "Tatlin"),
        .product(name: "TatlinML", package: "Tatlin"),
        .product(name: "FluidAudio", package: "FluidAudio"),
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
    ])]
)
