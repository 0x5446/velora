import Foundation

/// Fixed inputs of the speculative polish path: the paper's v3.3 prompt, the
/// user-message format the v5.3 model was fine-tuned on, and the model location.
public enum SpeculativePolishAssets {
    /// Paper's final polish prompt, byte-identical to
    /// speculative-dictation/pipeline/prompts/polish_v3.3.txt (md5 checked in tests).
    public static let promptResourceName = "polish_v3.3"
    public static let promptMD5 = "70669430004ba3d100746c804d6388cc"

    /// Directory name of the MLX 4-bit conversion of the paper's v5.3 Qwen3-1.7B.
    public static let modelName = "qwen3-1_7b-v53-mlx-4bit"

    public enum AssetError: Error, Equatable {
        case promptMissing
    }

    /// The full prompt file, unmodified (the harness sends it as the system message as-is).
    public static func systemPrompt() throws -> String {
        guard let url = Bundle.module.url(forResource: promptResourceName, withExtension: "txt") else {
            throw AssetError.promptMissing
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// User message exactly as in training: the confirmed transcript in a TRANSCRIPT block.
    public static func userMessage(transcript: String) -> String {
        "<TRANSCRIPT>\n\(transcript)\n</TRANSCRIPT>"
    }

    /// Prompt format the installed model was fine-tuned on. v5.3: v3.3 system prompt + TRANSCRIPT block.
    /// v6 (speculative-dictation results/paper/v6-train-build.md, "SFT 输入格式"): one-line system prompt per mode +
    /// `<mode>…</mode><lang>…</lang>` tags. A v6 model directory carries `velora_format.txt` containing `v6`.
    public enum PromptFormat: String, Sendable { case v53, v6 }

    public static func promptFormat(modelDirectory: URL) -> PromptFormat {
        let marker = modelDirectory.appendingPathComponent("velora_format.txt")
        let value = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value == "v6" ? .v6 : .v53
    }

    /// v6 dictate-mode system prompt (byte-identical to MODE_LINE["dictate"] in experiments/v6/sft_data.py).
    public static let v6DictateSystemPrompt = "Rewrite the dictated speech transcript as clean written text: remove fillers, "
        + "repetitions and false starts, apply the speaker's self-corrections, fix obvious recognition errors, keep the meaning, add nothing."

    /// `zh` when Han characters make up at least 30% of the units (each Han character, each Latin word), else `en`.
    /// Counting Latin words rather than letters keeps Chinese with English terms ("打开 Xcode 的 build settings") as `zh`.
    public static func languageTag(transcript: String) -> String {
        var han = 0, words = 0, inWord = false
        for scalar in transcript.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                han += 1; inWord = false
            } else if CharacterSet.letters.contains(scalar) {
                if !inWord { words += 1; inWord = true }
            } else {
                inWord = false
            }
        }
        let units = han + words
        return units > 0 && Double(han) / Double(units) >= 0.3 ? "zh" : "en"
    }

    public static func userMessage(transcript: String, format: PromptFormat) -> String {
        switch format {
        case .v53: return userMessage(transcript: transcript)
        case .v6: return "<mode>dictate</mode><lang>\(languageTag(transcript: transcript))</lang>\n<transcript>\(transcript)</transcript>"
        }
    }

    /// Locates the model like the other local engines: `VELORA_POLISH_MODEL_DIR`,
    /// else `Models/<modelName>` under `VELORA_SENSEVOICE_ROOT`, the current
    /// directory, or ~/workspace/velora. Nil when no complete model exists.
    public static func resolvedModelDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let home = NSHomeDirectory()
        var candidates = [environment["VELORA_POLISH_MODEL_DIR"]].compactMap { $0 }
        candidates += [
            environment["VELORA_SENSEVOICE_ROOT"],
            FileManager.default.currentDirectoryPath,
            "\(home)/workspace/velora",
        ].compactMap { $0 }.map { "\($0)/Models/\(modelName)" }

        let required = ["config.json", "tokenizer.json", "tokenizer_config.json"]
        for path in candidates {
            let fm = FileManager.default
            let complete = required.allSatisfy { fm.fileExists(atPath: "\(path)/\($0)") }
            let hasWeights = (try? fm.contentsOfDirectory(atPath: path))?
                .contains { $0.hasSuffix(".safetensors") } ?? false
            if complete, hasWeights {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }
}

/// Output cleanup for the polish model: drop a `<think>…</think>` block (the
/// chat template disables thinking, but an empty block may still be echoed)
/// and surrounding whitespace. Nothing else is touched.
public enum PolishOutputCleanup {
    public static func clean(_ text: String) -> String {
        var cleaned = text
        while let open = cleaned.range(of: "<think>"),
              let close = cleaned.range(of: "</think>", range: open.upperBound..<cleaned.endIndex) {
            cleaned.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Per-call measurements of one polish regeneration.
public struct PolishStats: Sendable, Codable, Equatable {
    public var promptTokens: Int
    /// Prompt tokens served from the KV cache (longest common prefix with the previous prompt).
    public var reusedPrefixTokens: Int
    /// Call start to first output token: prompt templating, prefill of the
    /// uncached tail and the first decoding round (MLX evaluates lazily, so
    /// prefill cannot be timed apart from that round).
    public var firstTokenMS: Double
    public var wallMS: Double
    public var outputTokens: Int
    public var draftTokens: Int
    public var acceptedDraftTokens: Int
    public var targetCalls: Int

    public init(
        promptTokens: Int = 0,
        reusedPrefixTokens: Int = 0,
        firstTokenMS: Double = 0,
        wallMS: Double = 0,
        outputTokens: Int = 0,
        draftTokens: Int = 0,
        acceptedDraftTokens: Int = 0,
        targetCalls: Int = 0
    ) {
        self.promptTokens = promptTokens
        self.reusedPrefixTokens = reusedPrefixTokens
        self.firstTokenMS = firstTokenMS
        self.wallMS = wallMS
        self.outputTokens = outputTokens
        self.draftTokens = draftTokens
        self.acceptedDraftTokens = acceptedDraftTokens
        self.targetCalls = targetCalls
    }
}

public struct PolishResult: Sendable, Equatable {
    public var text: String
    /// Output token IDs (no EOS); the next regeneration's draft.
    public var tokens: [Int]
    public var stats: PolishStats

    public init(text: String, tokens: [Int], stats: PolishStats) {
        self.text = text
        self.tokens = tokens
        self.stats = stats
    }
}

/// Regenerates the polished text for a full transcript, optionally verifying
/// a draft (the previous output's tokens). Implementations serialize calls and
/// stop with `CancellationError` when the calling task is cancelled.
public protocol DraftPolisher: Sendable {
    func polish(transcript: String, draft: [Int]?) async throws -> PolishResult
}
