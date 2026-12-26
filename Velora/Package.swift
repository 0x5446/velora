// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.
// Note: upstream ml-explore/mlx-swift >= 0.33.1 requires swift-tools-version 6.3.

import PackageDescription

// Official upstream MLX Swift + Velora's public mlx-swift-lm fork (branch
// `predicted-outputs`, adding `PredictedOutputTokenIterator` for speculative
// self-draft decoding). Developers hacking on local checkouts can override
// either dependency via `VELORA_MLX_SWIFT_PATH` / `VELORA_MLX_SWIFT_LM_PATH`.
let mlxSwiftDependency: Package.Dependency = {
    if let localPath = Context.environment["VELORA_MLX_SWIFT_PATH"], !localPath.isEmpty {
        return .package(path: localPath)
    }
    return .package(
        url: "https://github.com/ml-explore/mlx-swift",
        .upToNextMinor(from: "0.33.1")
    )
}()

let mlxSwiftLMDependency: Package.Dependency = {
    if let localPath = Context.environment["VELORA_MLX_SWIFT_LM_PATH"], !localPath.isEmpty {
        return .package(path: localPath, traits: [])
    }
    return .package(
        url: "https://github.com/0x5446/mlx-swift-lm",
        revision: "a4c361a2a517fb0726b19a3f10417cea7c4ee821",
        traits: []
    )
}()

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
        // In-process neural VAD (Silero VAD v6 via sherpa-onnx). Decoupled from
        // VeloraXASR and VeloraQwenASR so either pipeline can plug it in cleanly.
        .library(
            name: "VeloraSherpaVAD",
            targets: ["VeloraSherpaVAD"]
        ),
        // In-process draft-verified polish on MLX. macOS only, same reason.
        .library(
            name: "VeloraMLX",
            targets: ["VeloraMLX"]
        ),
        // In-process Pass-2 strong ASR (Qwen3-ASR) on MLX. macOS only.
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
        // by URL + SHA-256 in upstream's manifest.
        .package(url: "https://github.com/k2-fsa/sherpa-onnx", exact: "2.0.1"),
        // FoundationModels adapter trait off: only MLXLLM/MLXLMCommon are used.
        mlxSwiftDependency,
        mlxSwiftLMDependency,
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.1.0"),
    ],
    targets: [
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
            name: "VeloraSherpaVAD",
            dependencies: [
                "Velora",
                .product(name: "sherpa-onnx", package: "sherpa-onnx", condition: .when(platforms: [.macOS])),
            ],
            resources: [.copy("Resources/silero_vad.onnx")]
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
            dependencies: ["Velora", "VeloraXASR", "VeloraSherpaVAD", "VeloraMLX", "VeloraQwenASR"]
        ),
        .testTarget(
            name: "VeloraTests",
            dependencies: ["Velora"]
        ),
        .testTarget(
            name: "VeloraSherpaVADTests",
            dependencies: ["Velora", "VeloraSherpaVAD"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
