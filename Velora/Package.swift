// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

// Local forks used by the in-process MLX polisher until they are published:
// mlx-swift-lm (branch predicted-outputs, adds PredictedOutputTokenIterator),
// which itself depends on ../mlx-swift (branch mlx-core-main, MLX core with
// PR #4787). Override the checkout location with VELORA_MLX_SWIFT_LM_PATH.
let mlxSwiftLMPath = Context.environment["VELORA_MLX_SWIFT_LM_PATH"]
    ?? Context.environment["HOME"].map { "\($0)/workspace/mlx-fork/mlx-swift-lm" }
    ?? "../../mlx-fork/mlx-swift-lm"
let mlxSwiftPath = Context.environment["VELORA_MLX_SWIFT_PATH"]
    ?? Context.environment["HOME"].map { "\($0)/workspace/mlx-fork/mlx-swift" }
    ?? "../../mlx-fork/mlx-swift"

let package = Package(
    name: "Velora",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "Velora",
            targets: ["Velora"]
        ),
        // In-process streaming ASR (X-ASR via sherpa-onnx). macOS only; kept
        // out of the Velora library so iOS targets never link onnxruntime.
        .library(
            name: "VeloraXASR",
            targets: ["VeloraXASR"]
        ),
        // In-process draft-verified polish on MLX. macOS only, same reason.
        .library(
            name: "VeloraMLX",
            targets: ["VeloraMLX"]
        ),
        // In-process Pass-2 strong ASR (Qwen3-ASR-0.6B-8bit) on MLX. macOS only.
        .library(
            name: "VeloraQwenASR",
            targets: ["VeloraQwenASR"]
        ),
        .executable(
            name: "VeloraMac",
            targets: ["VeloraMac"]
        ),
        .executable(
            name: "VeloraDiagnostics",
            targets: ["VeloraDiagnostics"]
        ),
    ],
    dependencies: [
        // Official sherpa-onnx SwiftPM package: SherpaOnnx.swift + prebuilt
        // static xcframeworks (sherpa-onnx, onnxruntime 1.28.2), each pinned
        // by URL + SHA-256 in upstream's manifest. 2.0.1 is the version the
        // paper harness ran X-ASR with (its transcripts are format-sensitive:
        // 1.13.x emits "交易 ， 就", 2.0.1 emits "交易， 就").
        .package(url: "https://github.com/k2-fsa/sherpa-onnx", exact: "2.0.1"),
        // FoundationModels adapter trait off: only MLXLLM/MLXLMCommon are used.
        .package(path: mlxSwiftPath),
        .package(path: mlxSwiftLMPath, traits: []),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.1.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "Velora",
            resources: [.copy("Resources/polish_v3.3.txt")]
        ),
        .target(
            name: "VeloraXASR",
            dependencies: [
                "Velora",
                .product(name: "sherpa-onnx", package: "sherpa-onnx", condition: .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "VeloraMLX",
            dependencies: [
                "Velora",
                .product(name: "MLXLLM", package: "mlx-swift-lm", condition: .when(platforms: [.macOS])),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm", condition: .when(platforms: [.macOS])),
                .product(name: "Tokenizers", package: "swift-transformers", condition: .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "VeloraQwenASR",
            dependencies: [
                "Velora",
                .product(name: "MLX", package: "mlx-swift", condition: .when(platforms: [.macOS])),
                .product(name: "MLXNN", package: "mlx-swift", condition: .when(platforms: [.macOS])),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm", condition: .when(platforms: [.macOS])),
                .product(name: "Hub", package: "swift-transformers", condition: .when(platforms: [.macOS])),
                .product(name: "Tokenizers", package: "swift-transformers", condition: .when(platforms: [.macOS])),
            ]
        ),
        .executableTarget(
            name: "VeloraMac",
            dependencies: ["Velora"]
        ),
        .executableTarget(
            name: "VeloraDiagnostics",
            dependencies: ["Velora", "VeloraXASR", "VeloraMLX", "VeloraQwenASR"]
        ),
        .testTarget(
            name: "VeloraTests",
            dependencies: ["Velora"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
