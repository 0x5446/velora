// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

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
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "Velora"
        ),
        .target(
            name: "VeloraXASR",
            dependencies: [
                "Velora",
                .product(name: "sherpa-onnx", package: "sherpa-onnx", condition: .when(platforms: [.macOS])),
            ]
        ),
        .executableTarget(
            name: "VeloraMac",
            dependencies: ["Velora"]
        ),
        .executableTarget(
            name: "VeloraDiagnostics",
            dependencies: ["Velora", "VeloraXASR"]
        ),
        .testTarget(
            name: "VeloraTests",
            dependencies: ["Velora"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
