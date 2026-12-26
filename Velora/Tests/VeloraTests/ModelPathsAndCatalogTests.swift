import Foundation
import Testing
@testable import Velora

@Test("VeloraModelPaths prioritizes explicit env overrides then Application Support only")
func modelPathsPriorityOrder() {
    let fakeHome = "/tmp/velora-home-\(UUID().uuidString)"

    let defaultDirs = VeloraModelPaths.modelSearchDirectories(
        environment: [:],
        home: fakeHome
    )
    #expect(defaultDirs.count == 1)
    #expect(defaultDirs[0].path == "\(fakeHome)/Library/Application Support/Velora/Models")
    #expect(VeloraModelPaths.explicitModelDirectories(environment: [:]) == nil)

    let overrideDirs = VeloraModelPaths.modelSearchDirectories(
        environment: [
            VeloraModelPaths.modelsDirEnvKey: "/custom/models",
            VeloraModelPaths.legacyRootEnvKey: "/legacy/root",
        ],
        home: fakeHome
    )
    #expect(overrideDirs.count == 3)
    #expect(overrideDirs[0].path == "/custom/models")
    #expect(overrideDirs[1].path == "/legacy/root/Models")
    #expect(overrideDirs[2].path == "\(fakeHome)/Library/Application Support/Velora/Models")
}

@Test("SpeculativePolishAssets resolves models from VELORA_MODELS_DIR cleanly")
func speculativePolishAssetsRespectsModelsDirOverride() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("velora-models-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let fastDir = tmpDir.appendingPathComponent("polish-mlx-1.7b", isDirectory: true)
    try FileManager.default.createDirectory(at: fastDir, withIntermediateDirectories: true)
    for name in ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"] {
        try Data("{}".utf8).write(to: fastDir.appendingPathComponent(name))
    }

    let env = [VeloraModelPaths.modelsDirEnvKey: tmpDir.path]
    #expect(SpeculativePolishAssets.isProfileInstalled(.fast, environment: env) == true)
    #expect(SpeculativePolishAssets.isProfileInstalled(.quality, environment: env) == false)
    #expect(SpeculativePolishAssets.resolvedModelDirectory(profile: .fast, environment: env)?.lastPathComponent == "polish-mlx-1.7b")
}

@Test("VeloraModelCatalog parses HuggingFace tree JSON, validates paths, and builds mirror URLs")
func modelCatalogTreeParsingAndMirrors() throws {
    let sha = String(repeating: "a", count: 64)
    let json = """
    [
      {"type": "file", "path": "config.json", "size": 1024},
      {"type": "file", "path": "model.safetensors", "size": 500000, "lfs": {"oid": "\(sha)", "size": 500000}},
      {"type": "file", "path": ".gitattributes", "size": 100},
      {"type": "file", "path": "README.md", "size": 200},
      {"type": "directory", "path": "subdir"}
    ]
    """
    let files = try VeloraModelCatalog.parseHuggingFaceTreeJSON(Data(json.utf8))
    #expect(files.count == 2)
    #expect(files[0] == VeloraRemoteFile(path: "config.json", size: 1024, sha256: nil))
    #expect(files[1] == VeloraRemoteFile(path: "model.safetensors", size: 500000, sha256: sha))

    // Reject path traversal attacks in remote tree responses.
    let evilJSON = """
    [{"type": "file", "path": "../escape.bin", "size": 10}]
    """
    #expect(throws: VeloraModelCatalogError.unsafeRemotePath("../escape.bin")) {
        _ = try VeloraModelCatalog.parseHuggingFaceTreeJSON(Data(evilJSON.utf8))
    }

    let treeURL = VeloraModelCatalog.treeAPIURL(
        repoID: "mlx-community/Qwen3-ASR-0.6B-8bit",
        mirror: .huggingFace,
        environment: [:]
    )
    #expect(treeURL.absoluteString == "https://huggingface.co/api/models/mlx-community/Qwen3-ASR-0.6B-8bit/tree/main?recursive=true")

    let hfURL = VeloraModelCatalog.resolveFileURL(
        repoID: "mlx-community/Qwen3-ASR-0.6B-8bit",
        filePath: "config.json",
        mirror: .huggingFace,
        environment: [:]
    )
    #expect(hfURL.absoluteString == "https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-8bit/resolve/main/config.json")

    let mirrorURL = VeloraModelCatalog.resolveFileURL(
        repoID: "mlx-community/Qwen3-ASR-0.6B-8bit",
        filePath: "config.json",
        mirror: .hfMirror,
        environment: [:]
    )
    #expect(mirrorURL.absoluteString == "https://hf-mirror.com/mlx-community/Qwen3-ASR-0.6B-8bit/resolve/main/config.json")

    let envURL = VeloraModelCatalog.resolveFileURL(
        repoID: "mlx-community/Qwen3-ASR-0.6B-8bit",
        filePath: "config.json",
        mirror: .huggingFace,
        environment: [VeloraModelMirror.endpointEnvKey: "https://internal.mirror.local/"]
    )
    #expect(envURL.absoluteString == "https://internal.mirror.local/mlx-community/Qwen3-ASR-0.6B-8bit/resolve/main/config.json")
}

@Test("VeloraModelCatalog generates X-ASR BPE vocab and progressive bundle recommendations")
func modelCatalogBPEVocabAndBundles() {
    let tokens = "<blk> 0\n▁THE 1\n你 2\n"
    let vocab = VeloraModelCatalog.generateXASRBPEVocab(fromTokensText: tokens)
    #expect(vocab == "<blk>\t0.0\n▁THE\t0.0\n你\t0.0\n")

    let rec32 = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 32 * (1 << 30),
        languagePreset: .zhEnBilingual
    )
    #expect(VeloraModelCatalog.recommendedBundle(for: rec32) == [.xasrStreaming, .polish4B, .qwen3ASR17B])

    let rec16En = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 16 * (1 << 30),
        languagePreset: .english
    )
    #expect(VeloraModelCatalog.recommendedBundle(for: rec16En) == [.xasrStreaming, .polish17B, .qwen3ASR06B])

    let rec16Zh = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 16 * (1 << 30),
        languagePreset: .zhEnBilingual
    )
    #expect(VeloraModelCatalog.recommendedBundle(for: rec16Zh) == [.xasrStreaming, .polish17B])

    // Curated onboarding tiers and HuggingFace X-ASR mirror.
    #expect(VeloraModelTier.recommended(for: rec32) == .flagship)
    #expect(VeloraModelTier.recommended(for: rec16Zh) == .fast)
    #expect(VeloraModelTier.fast.models == [.xasrStreaming, .polish17B])
    #expect(VeloraModelTier.flagship.models == [.polish4B, .qwen3ASR17B])
    #expect(
        VeloraModelCatalog.descriptor(for: .xasrStreaming).source
            == .huggingFaceRepo(repoID: "0x5446/Velora-XASR-Streaming", revision: "main")
    )
}

@Test("VeloraModelCatalog validates tar verbose listings and rejects links or traversal")
func tarListingValidation() throws {
    let validBSD = """
    drwxr-xr-x  0 runner staff       0 Jun  5 2026 sherpa-onnx-x-asr/
    -rw-r--r--  0 runner staff   12345 Jun  5 2026 sherpa-onnx-x-asr/tokens.txt
    -rw-r--r--  0 runner staff 5000000 Jun  5 2026 sherpa-onnx-x-asr/encoder.int8.onnx
    """
    try VeloraModelCatalog.validateTarVerboseListing(validBSD)

    let symlinkListing = """
    drwxr-xr-x  0 runner staff       0 Jun  5 2026 sherpa-onnx-x-asr/
    lrwxr-xr-x  0 runner staff       0 Jun  5 2026 sherpa-onnx-x-asr/evil -> /etc/passwd
    """
    #expect(throws: VeloraModelCatalogError.self) {
        try VeloraModelCatalog.validateTarVerboseListing(symlinkListing)
    }

    let hardlinkListing = """
    hrw-r--r--  0 runner staff       0 Jun  5 2026 sherpa-onnx-x-asr/hard link to /etc/passwd
    """
    #expect(throws: VeloraModelCatalogError.self) {
        try VeloraModelCatalog.validateTarVerboseListing(hardlinkListing)
    }

    let traversalListing = """
    -rw-r--r--  0 runner staff     100 Jun  5 2026 ../escape.txt
    """
    #expect(throws: VeloraModelCatalogError.self) {
        try VeloraModelCatalog.validateTarVerboseListing(traversalListing)
    }
}

@Test("SpeculativePolishAssets.languageTag supports zh, en, ja, ko cleanly without single-kana false positives")
func multilingualLanguageTagDetection() {
    #expect(SpeculativePolishAssets.languageTag(transcript: "打开 Xcode 的 build settings") == "zh")
    #expect(SpeculativePolishAssets.languageTag(transcript: "我买了一杯鲜の每日C奶茶") == "zh")
    #expect(SpeculativePolishAssets.languageTag(transcript: "I like the letter あ in Japanese") == "en")
    #expect(SpeculativePolishAssets.languageTag(transcript: "Please refactor the authentication middleware in TypeScript.") == "en")
    #expect(SpeculativePolishAssets.languageTag(transcript: "明日の会議は午後三時から始まります。") == "ja")
    #expect(SpeculativePolishAssets.languageTag(transcript: "東京の天気") == "ja")
    #expect(SpeculativePolishAssets.languageTag(transcript: "오늘 회의는 오후 세 시에 시작합니다.") == "ko")
    #expect(SpeculativePolishAssets.languageTag(transcript: "Bonjour, pouvez-vous vérifier le build ?", fallbackLanguage: "fr") == "fr")
}

@Test("VeloraModelCatalog parses ModelScope files API JSON, builds URLs, and rejects unsafe paths")
func modelScopeCatalogParsingAndURLs() throws {
    let sha = String(repeating: "b", count: 64)
    let json = """
    {
      "Code": 200,
      "Data": {
        "Files": [
          {"Type": "blob", "Path": ".gitattributes", "Size": 120, "Sha256": "\(sha)"},
          {"Type": "blob", "Path": "README.md", "Size": 500, "Sha256": "\(sha)"},
          {"Type": "blob", "Path": "configuration.json", "Size": 64, "Sha256": "\(sha)"},
          {"Type": "blob", "Path": "config.json", "Size": 7188, "Sha256": "\(sha)"},
          {"Type": "blob", "Path": "model.safetensors", "Size": 1603081617, "Sha256": "\(sha)"},
          {"Type": "tree", "Path": "subdir"}
        ]
      }
    }
    """
    let files = try VeloraModelCatalog.parseModelScopeTreeJSON(Data(json.utf8))
    #expect(files.count == 2)
    #expect(files[0] == VeloraRemoteFile(path: "config.json", size: 7188, sha256: sha))
    #expect(files[1] == VeloraRemoteFile(path: "model.safetensors", size: 1603081617, sha256: sha))

    let evilJSON = """
    {"Code": 200, "Data": {"Files": [{"Type": "blob", "Path": "../escape.bin", "Size": 10}]}}
    """
    #expect(throws: VeloraModelCatalogError.unsafeRemotePath("../escape.bin")) {
        _ = try VeloraModelCatalog.parseModelScopeTreeJSON(Data(evilJSON.utf8))
    }

    let errorJSON = """
    {"Code": 404, "Data": {"Files": []}}
    """
    #expect(throws: VeloraModelCatalogError.invalidTreePayload) {
        _ = try VeloraModelCatalog.parseModelScopeTreeJSON(Data(errorJSON.utf8))
    }

    let treeURL = VeloraModelCatalog.modelScopeTreeAPIURL(
        repoID: "mlx-community/Qwen3-ASR-1.7B-4bit",
        environment: [:]
    )
    #expect(treeURL.absoluteString == "https://modelscope.cn/api/v1/models/mlx-community/Qwen3-ASR-1.7B-4bit/repo/files?Recursive=True")

    let fileURL = VeloraModelCatalog.modelScopeResolveFileURL(
        repoID: "mlx-community/Qwen3-ASR-1.7B-4bit",
        filePath: "model.safetensors",
        environment: [:]
    )
    #expect(fileURL.absoluteString == "https://modelscope.cn/api/v1/models/mlx-community/Qwen3-ASR-1.7B-4bit/repo?Revision=master&FilePath=model.safetensors")

    let customURL = VeloraModelCatalog.modelScopeResolveFileURL(
        repoID: "mlx-community/Qwen3-ASR-1.7B-4bit",
        filePath: "config.json",
        environment: [VeloraModelMirror.modelScopeEndpointEnvKey: "https://ms.internal.local/"]
    )
    #expect(customURL.absoluteString == "https://ms.internal.local/api/v1/models/mlx-community/Qwen3-ASR-1.7B-4bit/repo?Revision=master&FilePath=config.json")
    #expect(VeloraModelCatalog.descriptor(for: .qwen3ASR17B).modelScopeRepoID == "mlx-community/Qwen3-ASR-1.7B-4bit")
    #expect(VeloraModelCatalog.descriptor(for: .qwen3ASR06B).modelScopeRepoID == "mlx-community/Qwen3-ASR-0.6B-8bit")
    #expect(VeloraModelCatalog.descriptor(for: .xasrStreaming).modelScopeRepoID == "Frankee/Velora-XASR-Streaming")
    #expect(VeloraModelCatalog.descriptor(for: .polish17B).modelScopeRepoID == "Frankee/Velora-Polish-1.7B-v7.2-OSS-mlx-6bit")
    #expect(VeloraModelCatalog.descriptor(for: .polish4B).modelScopeRepoID == "Frankee/Velora-Polish-4B-v7.2-OSS-mlx-6bit")
}

@Test("VeloraDiagnosticRedactor redacts local user home paths cleanly")
func diagnosticRedactorStripsUserPaths() {
    let usersRoot = "/" + "Users"
    let aliceHome = "\(usersRoot)/alice"
    let bobHome = "\(usersRoot)/bob"
    let sample = """
    App: \(aliceHome)/Applications/Velora.app
    Model: (\(aliceHome)/Library/Application Support/Velora/Models/polish-mlx-4b)
    Crash: [\(bobHome)/Library/Logs/DiagnosticReports/Velora-2026.ips]
    """
    let redacted = VeloraDiagnosticRedactor.redactHomePaths(sample, homePath: aliceHome)
    #expect(!redacted.contains("alice"))
    #expect(!redacted.contains("bob"))
    #expect(redacted.contains("~/Applications/Velora.app"))
    #expect(redacted.contains("(~/Library/Application Support/Velora/Models/polish-mlx-4b)"))
    #expect(redacted.contains("[~/Library/Logs/DiagnosticReports/Velora-2026.ips]"))
}

@Test("VeloraModelMirror.recommendedDefault selects ModelScope offline for Mainland China and HuggingFace elsewhere")
func offlineDefaultMirrorSelection() {
    // Mainland China region or timezone (even with English macOS locale) -> ModelScope
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "CN", timeZoneIdentifier: "Asia/Shanghai") == .modelScope)
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "US", timeZoneIdentifier: "Asia/Shanghai") == .modelScope)
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: nil, timeZoneIdentifier: "Asia/Urumqi") == .modelScope)
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "cn", timeZoneIdentifier: "UTC") == .modelScope)

    // Non-Mainland regions & timezones -> HuggingFace
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "US", timeZoneIdentifier: "America/Los_Angeles") == .huggingFace)
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "TW", timeZoneIdentifier: "Asia/Taipei") == .huggingFace)
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "HK", timeZoneIdentifier: "Asia/Hong_Kong") == .huggingFace)
    #expect(VeloraModelMirror.recommendedDefault(regionIdentifier: "SG", timeZoneIdentifier: "Asia/Singapore") == .huggingFace)
}
