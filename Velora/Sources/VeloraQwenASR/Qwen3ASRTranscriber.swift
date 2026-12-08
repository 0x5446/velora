#if os(macOS)
import Foundation
import MLX
import Velora

/// In-process Pass-2 offline ASR backed by native Swift MLX `Qwen3-ASR-0.6B-8bit`.
///
/// Serializes all model loads and transcriptions inside a dedicated actor so
/// MLX Metal graph construction never races with other callers. Designed to
/// pair with `XASRRecognizer` (Pass-1 live HUD captions) and `MLXDraftPolisher`
/// (Pass-3 polish/translate/command) in Velora's Two-Pass Hybrid ASR pipeline.
public actor Qwen3ASRTranscriber {
    public struct Configuration: Sendable, Equatable {
        public var modelDirectory: URL
        public var maxTokens: Int = 1_024

        public init(modelDirectory: URL, maxTokens: Int = 1_024) {
            self.modelDirectory = modelDirectory
            self.maxTokens = maxTokens
        }

        public static let defaultDirectoryNames24GB = [
            "qwen3-asr-1.7b-4bit",
            "Qwen3-ASR-1.7B-4bit",
            "qwen3-asr-0.6b-8bit",
            "Qwen3-ASR-0.6B-8bit",
            "qwen3-asr",
        ]

        public static let defaultDirectoryNames16GB = [
            "qwen3-asr-0.6b-8bit",
            "Qwen3-ASR-0.6B-8bit",
            "qwen3-asr-1.7b-4bit",
            "Qwen3-ASR-1.7B-4bit",
            "qwen3-asr",
        ]

        /// Resolves the local Qwen3-ASR MLX model directory from:
        /// 1. `VELORA_QWEN_ASR_MODEL_DIR`
        /// 2. `Models/<name>` under `VELORA_SENSEVOICE_ROOT`, cwd, or `~/workspace/velora`
        ///    (prefers 1.7B-4bit on >=24 GB Macs for 0.7% zh-en CER; 0.6B-8bit on <=16 GB)
        /// 3. Local Hugging Face cache snapshots
        public static func resolvedDefault(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Configuration? {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let physicalGB = ProcessInfo.processInfo.physicalMemory / (1 << 30)
            let prefer17B = physicalGB >= 24
            let dirNames = prefer17B ? defaultDirectoryNames24GB : defaultDirectoryNames16GB

            var candidates: [String] = []
            if let explicit = environment["VELORA_QWEN_ASR_MODEL_DIR"], !explicit.isEmpty {
                candidates.append(explicit)
            }
            let roots = [
                environment["VELORA_SENSEVOICE_ROOT"],
                FileManager.default.currentDirectoryPath,
                "\(home)/workspace/velora",
            ].compactMap { $0 }
            for root in roots {
                for name in dirNames {
                    candidates.append("\(root)/Models/\(name)")
                }
            }

            // Fallback to HF hub snapshots if already downloaded locally
            let hfModels = prefer17B
                ? ["models--mlx-community--Qwen3-ASR-1.7B-4bit", "models--mlx-community--Qwen3-ASR-0.6B-8bit"]
                : ["models--mlx-community--Qwen3-ASR-0.6B-8bit", "models--mlx-community--Qwen3-ASR-1.7B-4bit"]
            for hfModel in hfModels {
                let hfSnapshotsDir = "\(home)/.cache/huggingface/hub/\(hfModel)/snapshots"
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: hfSnapshotsDir) {
                    for entry in entries.sorted().reversed() {
                        candidates.append("\(hfSnapshotsDir)/\(entry)")
                    }
                }
            }

            for path in candidates {
                if isCompleteModelDirectory(path) {
                    return Configuration(modelDirectory: URL(fileURLWithPath: path))
                }
            }
            return nil
        }

        /// Human-readable short badge (e.g. "Qwen3-ASR 1.7B" or "Qwen3-ASR 0.6B").
        public var shortDisplayName: String {
            let lower = modelDirectory.path.lowercased()
            if lower.contains("1.7b") { return "Qwen3-ASR 1.7B" }
            if lower.contains("0.6b") { return "Qwen3-ASR 0.6B" }
            return "Qwen3-ASR"
        }

        private static func isCompleteModelDirectory(_ path: String) -> Bool {
            let fm = FileManager.default
            let required = ["config.json", "vocab.json", "merges.txt"]
            guard required.allSatisfy({ fm.fileExists(atPath: "\(path)/\($0)") }) else {
                return false
            }
            return (try? fm.contentsOfDirectory(atPath: path))?
                .contains { $0.hasSuffix(".safetensors") } ?? false
        }
    }

    public nonisolated let configuration: Configuration
    private var model: Qwen3ASRModel?

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Loads weights and compiles both encoder SDPA Metal shaders:
    /// - short (<= 8s, unmasked 1-block attention)
    /// - medium (> 8s, block-diagonal masked multi-block attention)
    /// Eliminates cold JIT compilation stalls on the first real utterance.
    public func prewarm() async throws {
        let loaded = try await ensureLoaded()
        try await MLXExecutionGate.shared.withExclusiveAccess(priority: .background) {
            // 1s silent pass compiles unmasked encoder + decoder kernels.
            _ = try loaded.transcribe(
                waveform: [Float](repeating: 0, count: 16_000),
                hotwords: ["Velora"],
                maxTokens: 8
            )
            // 9s silent pass compiles multi-block (>8s) attention mask path.
            _ = try loaded.transcribe(
                waveform: [Float](repeating: 0, count: 16_000 * 9),
                hotwords: nil,
                maxTokens: 4
            )
            MLX.Memory.clearCache()
        }
    }

    /// Lightweight 1-token forward touch run on recording start after long idle
    /// to page compressed/swapped Metal weight buffers back from SSD while the
    /// user is still speaking (overlapping swap-in with speech time).
    public func wakeTouch() async throws -> Int {
        guard let loaded = model else { return 0 }
        let t0 = ContinuousClock.now
        try await MLXExecutionGate.shared.withExclusiveAccess(priority: .background) {
            _ = try loaded.transcribe(
                waveform: [Float](repeating: 0, count: 16_000),
                hotwords: nil,
                maxTokens: 1
            )
        }
        let d = t0.duration(to: ContinuousClock.now)
        return max(0, Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000))
    }

    /// Transcribes 16 kHz mono Float32 PCM samples with optional hotwords
    /// (`"Keywords (use exact spelling): ..."`).
    public func transcribe(
        samples: [Float],
        hotwords: [String] = [],
        priority: MLXExecutionGate.Priority? = nil
    ) async throws -> Qwen3ASRResult {
        guard !samples.isEmpty else {
            return Qwen3ASRResult(
                language: nil,
                text: "",
                rawText: "",
                generatedTokens: [],
                promptTokens: 0,
                audioTokens: 0,
                melFrames: 0,
                melMS: 0,
                encodeMS: 0,
                prefillMS: 0,
                decodeMS: 0,
                totalMS: 0
            )
        }
        let loaded = try await ensureLoaded()
        let maxTokens = configuration.maxTokens
        let trimmedHotwords = hotwords.isEmpty ? nil : Array(hotwords.prefix(24))
        let (result, gateWaitMS) = try await MLXExecutionGate.shared.withExclusiveAccessTimed(priority: priority) {
            let result = try loaded.transcribe(
                waveform: samples,
                hotwords: trimmedHotwords,
                maxTokens: maxTokens
            )
            // Reclaim large transient buffers on long (>20s) utterances.
            if samples.count > 16_000 * 20 {
                MLX.Memory.clearCache()
            }
            return result
        }
        return result.withGateWaitMS(gateWaitMS)
    }

    /// Convenience wrapper for audio file URLs (CLI / diagnostics).
    public func transcribe(
        audioURL: URL,
        hotwords: [String] = []
    ) async throws -> Qwen3ASRResult {
        let waveform = try await WhisperMelExtractor.loadAudio16kMono(url: audioURL)
        return try await transcribe(samples: waveform, hotwords: hotwords)
    }

    private func ensureLoaded() async throws -> Qwen3ASRModel {
        if let model { return model }
        let loaded = try await Qwen3ASRModel.load(from: configuration.modelDirectory)
        self.model = loaded
        return loaded
    }
}
#endif
