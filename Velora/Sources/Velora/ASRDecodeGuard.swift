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

    /// Parsed result of Qwen3-ASR's `language <Lang><asr_text>...` header.
    /// Explicitly distinguishes `language None` (`isNoSpeech == true`) from a
    /// missing header so silence hallucinations after `language None` can be
    /// discarded deterministically before reaching the polisher.
    public struct ParsedLanguageHeader: Sendable, Equatable {
        public var rawLanguage: String?
        public var isNoSpeech: Bool
        public var transcript: String

        public init(rawLanguage: String?, isNoSpeech: Bool, transcript: String) {
            self.rawLanguage = rawLanguage
            self.isNoSpeech = isNoSpeech
            self.transcript = transcript
        }
    }

    public static func parseLanguageHeader(from rawText: String) -> ParsedLanguageHeader {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = "<asr_text>"
        guard let tagRange = trimmed.range(of: tag) else {
            return ParsedLanguageHeader(rawLanguage: nil, isNoSpeech: false, transcript: trimmed)
        }
        let beforeTag = trimmed[..<tagRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let afterTag = String(trimmed[tagRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let langRange = beforeTag.range(of: "language ", options: [.caseInsensitive, .backwards]) {
            let lang = String(beforeTag[langRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if lang.isEmpty {
                return ParsedLanguageHeader(rawLanguage: nil, isNoSpeech: false, transcript: afterTag)
            }
            if lang.lowercased() == "none" {
                return ParsedLanguageHeader(rawLanguage: nil, isNoSpeech: true, transcript: afterTag)
            }
            return ParsedLanguageHeader(rawLanguage: lang, isNoSpeech: false, transcript: afterTag)
        }
        return ParsedLanguageHeader(rawLanguage: nil, isNoSpeech: false, transcript: afterTag)
    }

    /// Strips Qwen3-ASR's leading `language <Lang><asr_text>` header even when
    /// preceded by whitespace/newlines or stray punctuation, preventing tag leaks
    /// from reaching the polish stage and tripping `protected_literal_loss`.
    public static func stripLanguageHeader(from rawText: String) -> (rawLanguage: String?, transcript: String) {
        let parsed = parseLanguageHeader(from: rawText)
        return (parsed.rawLanguage, parsed.transcript)
    }

    /// Deterministic defense-in-depth detector for LLM-ASR hotword prompt echoing
    /// (e.g. silence decoding `"prompt injection, Velora"` or translated list echoes
    /// like `"Root cause, fly, prompt injection, Velora, ChatGPT."`).
    ///
    /// Returns `true` ONLY when:
    /// 1. The transcript has the shape of a bare delimited list of short items (no
    ///    natural prose sentence), AND
    /// 2. At least 2 distinct items match injected `hotwords` in non-decreasing
    ///    prompt order, AND
    /// 3. Either every item belongs to `hotwords`, OR all remaining items are bare
    ///    short (1–3 word) ASCII phrases with zero CJK characters and >=40% of the
    ///    comma-separated list matches `hotwords` in order.
    public static func isHotwordPromptEcho(_ transcript: String, hotwords: [String]) -> Bool {
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, hotwords.count >= 2 else { return false }

        let normalizedHotwords = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard normalizedHotwords.count >= 2 else { return false }

        var hotwordOrder: [String: Int] = [:]
        for (idx, hw) in normalizedHotwords.enumerated() where hotwordOrder[hw] == nil {
            hotwordOrder[hw] = idx
        }

        // Split on list delimiters (commas, ideographic commas, semicolons, newlines).
        let delimiterSet = CharacterSet(charactersIn: ",，、;\n")
        let punctuationTrim = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ".,;:!?。，；：！？\"'()[]"))
        let segments = cleaned
            .components(separatedBy: delimiterSet)
            .map { $0.trimmingCharacters(in: punctuationTrim).lowercased() }
            .filter { !$0.isEmpty }

        // Also handle space-separated pure hotword echoes (when context uses spaces/newlines).
        if segments.count == 1 {
            let words = segments[0].split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2 else { return false }
            var matchedCount = 0
            var lastOrder = -1
            var cursor = 0
            while cursor < words.count {
                var matchedLen = 0
                var matchedIdx = -1
                // Greedy multi-word hotword match up to 3 words.
                for span in stride(from: min(3, words.count - cursor), through: 1, by: -1) {
                    let phrase = words[cursor..<(cursor + span)].joined(separator: " ")
                    if let order = hotwordOrder[phrase], order > lastOrder {
                        matchedLen = span
                        matchedIdx = order
                        break
                    }
                }
                guard matchedLen > 0 else { return false }
                matchedCount += 1
                lastOrder = matchedIdx
                cursor += matchedLen
            }
            return matchedCount >= 2
        }

        guard segments.count >= 2 else { return false }

        var matchedInOrder = 0
        var lastOrder = -1
        var unmatchedBareShortASCII = 0
        for seg in segments {
            if let order = hotwordOrder[seg], order > lastOrder {
                matchedInOrder += 1
                lastOrder = order
            } else {
                // Any CJK prose or long clause (>3 words) immediately rules out prompt echo.
                let hasCJK = seg.unicodeScalars.contains(where: VeloraLearnGate.isCJKScalar)
                let wordCount = seg.split(whereSeparator: \.isWhitespace).count
                if hasCJK || wordCount == 0 || wordCount > 3 {
                    return false
                }
                unmatchedBareShortASCII += 1
            }
        }

        guard matchedInOrder >= 2 else { return false }
        if unmatchedBareShortASCII == 0 {
            return true
        }
        // Mixed list (e.g. Qwen3 translated 1-2 CJK hotwords to English while echoing
        // the ASCII hotwords verbatim in prompt order): require >=40% exact matches.
        return Double(matchedInOrder) / Double(segments.count) >= 0.4
    }

    /// Strict-mode trailing echo stripper for chunks that contain real speech followed
    /// by trailing silence (`rawTrailingNonSpeechMS >= 800`) where an LLM-ASR appended a
    /// bare hotword list after the last sentence-ending punctuation.
    ///
    /// Coverage scope: targets `.strong` chunks that actually carry hotwords and have
    /// `rawTrailingNonSpeechMS >= 800` (principally `finish_strong` tails and `maxChunk`
    /// segments; `long_pause_cut` emits `.weak` without hotwords and `pause_cut` has
    /// `rawTrailingNonSpeechMS = 540ms` with a 200ms trimmed tail).
    ///
    /// Strict safety contract:
    /// 1. Requires acoustic confirmation (`trailingNonSpeechMS >= 800`).
    /// 2. Splits after sentence-ending punctuation (`。！？!?`, newline, or `.` followed
    ///    by whitespace) and inspects only the trailing sentence.
    /// 3. Disables the 40% loose heuristic: EVERY item in the trailing suffix must
    ///    match `hotwords` verbatim (case-insensitive) in strict prompt order, with
    ///    `>= 2` distinct matched hotwords (supporting comma, newline, or space delimiters).
    public static func stripTrailingHotwordPromptEcho(
        _ transcript: String,
        hotwords: [String],
        trailingNonSpeechMS: Int
    ) -> (transcript: String, strippedEcho: Bool) {
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trailingNonSpeechMS >= 800,
              !cleaned.isEmpty,
              hotwords.count >= 2 else {
            return (cleaned, false)
        }

        // Find the last sentence boundary before trailing content (ignoring a final
        // terminal period at the very end of the string). An ASCII period `.` only
        // counts as a sentence boundary when followed by whitespace (never splitting
        // dotted identifiers like `Next.js` or version numbers like `v7.1`).
        let searchEnd = cleaned.index(before: cleaned.endIndex)
        let hardBoundaries = CharacterSet(charactersIn: "。！？!?\n")
        var boundaryIndex: String.Index?
        var idx = searchEnd
        while idx > cleaned.startIndex {
            idx = cleaned.index(before: idx)
            let ch = cleaned[idx]
            let isHardBoundary = ch.unicodeScalars.allSatisfy { hardBoundaries.contains($0) }
            let after = cleaned.index(after: idx)
            let isPeriodBoundary = (ch == ".") && (after < cleaned.endIndex && cleaned[after].isWhitespace)
            if isHardBoundary || isPeriodBoundary {
                let candidate = String(cleaned[after...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    boundaryIndex = after
                    break
                }
            }
        }
        guard let splitIdx = boundaryIndex else {
            return (cleaned, false)
        }

        let prefix = String(cleaned[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = String(cleaned[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !suffix.isEmpty else {
            return (cleaned, false)
        }
        guard isStrictHotwordPromptEcho(suffix, hotwords: hotwords) else {
            return (cleaned, false)
        }
        return (prefix, true)
    }

    /// Strict-only variant of `isHotwordPromptEcho`: EVERY item in `text` must match
    /// an injected hotword in strictly increasing prompt order (`>= 2` distinct items).
    public static func isStrictHotwordPromptEcho(_ text: String, hotwords: [String]) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, hotwords.count >= 2 else { return false }

        let normalizedHotwords = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard normalizedHotwords.count >= 2 else { return false }

        var hotwordOrder: [String: Int] = [:]
        for (idx, hw) in normalizedHotwords.enumerated() where hotwordOrder[hw] == nil {
            hotwordOrder[hw] = idx
        }

        let delimiterSet = CharacterSet(charactersIn: ",，、;\n")
        let punctuationTrim = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ".,;:!?。，；：！？\"'()[]"))
        let segments = cleaned
            .components(separatedBy: delimiterSet)
            .map { $0.trimmingCharacters(in: punctuationTrim).lowercased() }
            .filter { !$0.isEmpty }

        if segments.count == 1 {
            let words = segments[0].split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2 else { return false }
            var matchedCount = 0
            var lastOrder = -1
            var cursor = 0
            while cursor < words.count {
                var matchedLen = 0
                var matchedIdx = -1
                for span in stride(from: min(3, words.count - cursor), through: 1, by: -1) {
                    let phrase = words[cursor..<(cursor + span)].joined(separator: " ")
                    if let order = hotwordOrder[phrase], order > lastOrder {
                        matchedLen = span
                        matchedIdx = order
                        break
                    }
                }
                guard matchedLen > 0 else { return false }
                matchedCount += 1
                lastOrder = matchedIdx
                cursor += matchedLen
            }
            return matchedCount >= 2
        }

        guard segments.count >= 2 else { return false }
        var matchedInOrder = 0
        var lastOrder = -1
        for seg in segments {
            guard let order = hotwordOrder[seg], order > lastOrder else {
                return false
            }
            matchedInOrder += 1
            lastOrder = order
        }
        return matchedInOrder >= 2
    }

    /// Deterministic filter for `.weak` (empty-context, low-acoustic-evidence) chunks
    /// such as coughs/breaths (`ch31` in A3039ECF):
    /// 1. If decoding tripped the repetition-loop guard (`stoppedByRepetition == true`),
    ///    the output is a classic weak-audio hallucination (e.g. `"Oh, oh"` / `"Thank you."`)
    ///    and must be discarded.
    /// 2. If the session's dominant language is already established as `"Chinese"` and
    ///    this weak chunk (< `minStrongFrames`) flipped to `"English"` with zero CJK
    ///    characters, discard the cough/noise English hallucination.
    public static func shouldDropWeakChunkDecode(
        isWeak: Bool,
        stoppedByRepetition: Bool,
        detectedLanguage: String?,
        dominantSessionLanguage: String?,
        transcript: String,
        strongFrames: Int,
        minStrongFrames: Int = 25
    ) -> Bool {
        shouldDropWeakChunkDecode(
            isWeak: isWeak,
            stoppedByRepetition: stoppedByRepetition,
            detectedLanguage: detectedLanguage,
            dominantSessionLanguage: dominantSessionLanguage,
            transcript: transcript,
            strongDurationMS: strongFrames * 20,
            minStrongDurationMS: minStrongFrames * 20
        )
    }

    /// Frame-size-agnostic overload using strong speech duration in milliseconds
    /// so 20 ms DSP and 32 ms neural VAD classifiers share identical thresholds.
    public static func shouldDropWeakChunkDecode(
        isWeak: Bool,
        stoppedByRepetition: Bool,
        detectedLanguage: String?,
        dominantSessionLanguage: String?,
        transcript: String,
        strongDurationMS: Int,
        minStrongDurationMS: Int = 500
    ) -> Bool {
        guard isWeak else { return false }
        if stoppedByRepetition {
            return true
        }
        if dominantSessionLanguage == "Chinese",
           detectedLanguage == "English",
           strongDurationMS < minStrongDurationMS,
           !transcript.unicodeScalars.contains(where: VeloraLearnGate.isCJKScalar) {
            return true
        }
        return false
    }
}
