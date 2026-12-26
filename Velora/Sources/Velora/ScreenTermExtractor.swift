import Foundation

/// Extracts high-signal technical terms, product names, and dictionary entries
/// from active screen context + local memory to feed both ASR hotword biasing
/// and v7 `<terms>` context slots.
public enum ScreenTermExtractor {
    private static let stopWords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "have", "your",
        "will", "what", "when", "where", "which", "about", "there", "their",
        "would", "could", "should", "into", "more", "some", "also", "just",
        "then", "than", "been", "were", "being", "here", "only", "over",
        "untitled", "window", "document", "chrome", "safari", "finder",
        "iterm", "iterm2", "terminal", "messages", "slack", "lark", "feishu",
    ]

    /// Returns up to `limit` unique candidate terms ordered by signal strength:
    /// 1) User dictionary / hotword replacements,
    /// 2) Technical identifiers / proper nouns from window title & nearby text.
    public static func extract(
        windowTitle: String,
        nearbyText: String,
        glossary: [HotwordCandidate] = [],
        limit: Int = 20
    ) -> [String] {
        guard limit > 0 else { return [] }
        var result: [String] = []
        var seen = Set<String>()

        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 36 else { return }
            let key = trimmed.lowercased()
            guard !stopWords.contains(key), seen.insert(key).inserted else { return }
            result.append(trimmed)
        }

        for candidate in glossary {
            add(candidate.replacement)
            if result.count >= limit { return result }
        }

        let sources = [windowTitle, nearbyText]
        let patterns = [
            // CamelCase, PascalCase, acronyms (Velora, Gemini, MLX, OpenAI, GPT4)
            #"\b(?:[A-Z]{2,}[A-Za-z0-9]*|[A-Z][a-z]+[A-Z][A-Za-z0-9]*|[a-z]+[A-Z][A-Za-z0-9]*)\b"#,
            // Dotted / underscored / hyphenated tech identifiers (sherpa-onnx, v2.1-soup, deploy_prod)
            #"\b[A-Za-z][A-Za-z0-9]*(?:[._\-][A-Za-z0-9]+)+\b"#,
            // Capitalized proper nouns (Gemini, Velora, Claude, Raycast, Xcode)
            #"\b[A-Z][a-z]{2,}\b"#,
        ]

        for source in sources where !source.isEmpty {
            let ns = source as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                for match in regex.matches(in: source, range: fullRange) {
                    add(ns.substring(with: match.range))
                    if result.count >= limit { return result }
                }
            }
        }
        return result
    }

    /// Curated, small hotword context specifically for autoregressive LLM-ASR
    /// (`Qwen3-ASR`). Unlike transducer biasing (X-ASR), LLM-ASR treats system
    /// context as a generation prior and can echo long/generic lists during weak
    /// audio. Restricts to `<= limit` (default 8) high-confidence proper/technical
    /// nouns and excludes common English everyday words.
    public static func extractForQwenASR(
        windowTitle: String,
        nearbyText: String,
        glossary: [HotwordCandidate] = [],
        limit: Int = 8
    ) -> [String] {
        guard limit > 0 else { return [] }
        var result: [String] = []
        var seen = Set<String>()

        func addIfHighConfidence(_ raw: String, fromGlossary: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 32 else { return }
            let key = trimmed.lowercased()
            guard !stopWords.contains(key),
                  !VeloraLearnGate.isCommonHighFreqEnglishWord(trimmed) else {
                return
            }
            if !fromGlossary && trimmed.allSatisfy(\.isASCII) {
                // Screen-scraped ASCII terms must have proper/technical shape
                // (CamelCase, acronym, digit, hyphen, underscore, dot) or be a
                // non-common proper noun — never plain everyday English words.
                guard VeloraLearnGate.looksLikeProperOrTechTerm(trimmed) else { return }
            }
            guard seen.insert(key).inserted else { return }
            result.append(trimmed)
        }

        for candidate in glossary {
            addIfHighConfidence(candidate.replacement, fromGlossary: true)
            if result.count >= limit { return result }
        }

        let sources = [windowTitle, nearbyText]
        // Only high-signal tech/proper patterns for Qwen3-ASR context (skip generic
        // sentence-initial capitalized English words that often match common nouns).
        let techPatterns = [
            // CamelCase, PascalCase, acronyms (Velora, MLX, OpenAI, GPT4, Qwen3)
            #"\b(?:[A-Z]{2,}[A-Za-z0-9]*|[A-Z][a-z]+[A-Z][A-Za-z0-9]*|[a-z]+[A-Z][A-Za-z0-9]*)\b"#,
            // Dotted / underscored / hyphenated tech identifiers (sherpa-onnx, Qwen3-ASR)
            #"\b[A-Za-z][A-Za-z0-9]*(?:[._\-][A-Za-z0-9]+)+\b"#,
        ]

        for source in sources where !source.isEmpty {
            let ns = source as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            for pattern in techPatterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                for match in regex.matches(in: source, range: fullRange) {
                    addIfHighConfidence(ns.substring(with: match.range), fromGlossary: false)
                    if result.count >= limit { return result }
                }
            }
        }
        return result
    }

    /// Formats plain-text hotword phrases into the newline-delimited buffer
    /// expected by sherpa-onnx's `SherpaOnnxCreateOnlineStreamWithHotwords`
    /// when configured with `modeling_unit = "bpe"` and `xasr_bpe.vocab`.
    ///
    /// sherpa-onnx's C++ `EncodeHotwords` tokenizes raw text directly via
    /// SentencePiece; pre-tokenized `▁` strings are NOT expected and would
    /// fail OOV checks.
    public static func formatHotwordsBuffer(phrases: [String], maxPhrases: Int = 24) -> String {
        guard maxPhrases > 0 else { return "" }
        var lines: [String] = []
        var seen = Set<String>()
        for raw in phrases {
            guard lines.count < maxPhrases else { break }
            let cleaned = raw
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: ":", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            lines.append(cleaned)
        }
        return lines.joined(separator: "\n")
    }
}
