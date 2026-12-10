import Foundation

/// Pure, deterministic decode guardrails for autoregressive ASR models
/// (e.g. `Qwen3-ASR` greedy decoding):
/// 1. Bounds `maxTokens` proportionally to audio duration so short/noisy/silent
///    chunks can never burn 1,024 decode steps (~10–12s) hallucinating.
/// 2. Detects degenerate single-token or n-gram repetition loops in real time
///    and returns how many trailing tokens to trim once a loop is confirmed.
public enum ASRDecodeGuard {
    /// Conservative upper bound on tokens per second of speech.
    /// Fast Mandarin/English speech is ~6–8 syllables/sec (~8–12 BPE tokens/sec);
    /// 20 tokens/sec + 48-token header/punctuation margin leaves ~2x headroom
    /// while cutting runaway decode caps on short chunks by 6–15x.
    public static let maxTokensPerSecond: Double = 20.0
    public static let headerAndMarginTokens: Int = 48
    public static let minimumMaxTokens: Int = 64

    /// Consecutive identical single-token threshold to flag a degenerate loop.
    public static let singleTokenRepeatThreshold: Int = 8
    /// Maximum n-gram length checked for repeating phrase loops.
    public static let maxNGramLength: Int = 16
    /// Consecutive n-gram repetitions required to flag a loop.
    public static let nGramRepeatThreshold: Int = 4

    /// Computes a safe `maxTokens` ceiling scaled to the audio chunk length.
    public static func effectiveMaxTokens(
        audioSampleCount: Int,
        sampleRate: Int = 16_000,
        configuredMaxTokens: Int = 1_024
    ) -> Int {
        let clampedConfigured = max(1, configuredMaxTokens)
        guard sampleRate > 0 else { return clampedConfigured }
        let durationSeconds = max(1.0, Double(max(0, audioSampleCount)) / Double(sampleRate))
        let budget = max(
            minimumMaxTokens,
            Int(ceil(durationSeconds * maxTokensPerSecond)) + headerAndMarginTokens
        )
        return min(clampedConfigured, budget)
    }

    /// Inspects the trailing tokens of `generatedTokens`.
    /// Returns the number of degenerate repeated trailing tokens to drop if a
    /// repetition loop is detected, or `nil` when decoding looks healthy.
    public static func repetitionTrimCount(in generatedTokens: [Int]) -> Int? {
        let count = generatedTokens.count
        guard count >= singleTokenRepeatThreshold || count >= 2 * nGramRepeatThreshold else {
            return nil
        }

        // 1. Single-token loop: e.g. [x, x, x, x, x, x, x, x] -> drop 7, keep 1.
        if count >= singleTokenRepeatThreshold {
            let last = generatedTokens[count - 1]
            var run = 1
            while run < count && generatedTokens[count - 1 - run] == last {
                run += 1
            }
            if run >= singleTokenRepeatThreshold {
                return run - 1
            }
        }

        // 2. Multi-token n-gram loop: e.g. [A, B, A, B, A, B, A, B] -> drop 3*n, keep 1*n.
        let maxN = min(maxNGramLength, count / nGramRepeatThreshold)
        if maxN >= 2 {
            for n in 2...maxN {
                var matched = true
                let tailStart = count - n
                for rep in 1..<nGramRepeatThreshold {
                    let prevStart = tailStart - rep * n
                    for offset in 0..<n {
                        if generatedTokens[prevStart + offset] != generatedTokens[tailStart + offset] {
                            matched = false
                            break
                        }
                    }
                    if !matched { break }
                }
                if matched {
                    return n * (nGramRepeatThreshold - 1)
                }
            }
        }

        return nil
    }

    /// Strips Qwen3-ASR's leading `language <Lang><asr_text>` header even when
    /// preceded by whitespace/newlines or stray punctuation, preventing tag leaks
    /// from reaching the polish stage and tripping `protected_literal_loss`.
    public static func stripLanguageHeader(from rawText: String) -> (rawLanguage: String?, transcript: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = "<asr_text>"
        guard let tagRange = trimmed.range(of: tag) else {
            return (nil, trimmed)
        }
        let beforeTag = trimmed[..<tagRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let afterTag = String(trimmed[tagRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let langRange = beforeTag.range(of: "language ", options: [.caseInsensitive, .backwards]) {
            let lang = String(beforeTag[langRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if lang.isEmpty || lang.lowercased() == "none" {
                return (nil, afterTag)
            }
            return (lang, afterTag)
        }
        return (nil, afterTag)
    }
}
