import Foundation

/// Pinyin-domain comparison for Chinese ASR-error detection. Latinization via
/// CFStringTransform is deterministic and offline; Latin input passes through
/// unchanged, so the same distance works for English near-homophones.
public enum VeloraPinyin {
    public static func latinized(_ text: String) -> String {
        let transformed = text
            .applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? text
        return transformed.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    public static func distance(_ a: String, _ b: String) -> Int {
        let left = Array(latinized(a))
        let right = Array(latinized(b))
        if left.isEmpty && right.isEmpty {
            return 0
        }
        guard !left.isEmpty, !right.isEmpty else {
            return max(left.count, right.count)
        }
        return VeloraTextSimilarity.levenshtein(left, right)
    }

    /// True when two spans sound the same or nearly the same. The budget
    /// scales with pinyin length so 超市→超时 (chaoshi→chaoshi, 0) and
    /// 文当→文档 (wendang→wendang, 0) pass while 方案→版本 fails.
    public static func isNearHomophone(_ a: String, _ b: String) -> Bool {
        let left = latinized(a)
        let right = latinized(b)
        guard !left.isEmpty, !right.isEmpty else {
            return false
        }
        let budget = max(1, (min(left.count, right.count) + 2) / 3)
        return distance(a, b) <= budget
    }
}

/// One contiguous edit the user made inside the inserted span.
public struct VeloraEditBlock: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Sound-alike substitution — the ASR misheard; hotword candidate.
        case asrFix = "asr_fix"
        /// Same meaning, different wording/punctuation — polish feedback only.
        case style
        /// The user changed what is being said — no supervision signal.
        case content
        /// The user reverted a replacement our hotword pass applied.
        case revertedHotword = "reverted_hotword"
    }

    public var kind: Kind
    public var before: String
    public var after: String
    public var pinyinDistance: Int

    public init(kind: Kind, before: String, after: String, pinyinDistance: Int) {
        self.kind = kind
        self.before = before
        self.after = after
        self.pinyinDistance = pinyinDistance
    }
}

public struct VeloraEditAnalysis: Sendable, Equatable {
    public var blocks: [VeloraEditBlock]
    /// 1.0 = untouched. Below ~0.75 the user effectively rewrote the span and
    /// per-block signals are unreliable (D2 cleaning rule).
    public var similarity: Double
    public var isRewrite: Bool
}

/// Character-level diff + classification of "what the user changed after we
/// inserted". Deterministic and local: false positives poison the hotword
/// table, so every ambiguous case degrades to .style or .content, never .asrFix.
public enum VeloraEditAnalyzer {
    public static let rewriteSimilarityFloor = 0.75

    public static func analyze(
        inserted: String,
        userFinal: String,
        appliedEdits: [TextEdit] = []
    ) -> VeloraEditAnalysis {
        let similarity = VeloraTextSimilarity.normalizedSimilarity(inserted, userFinal)
        let rawBlocks = editSpans(before: inserted, after: userFinal)
        let isSingleASCIITermFix = rawBlocks.count == 1
            && VeloraLearnGate.isASCIITerm(rawBlocks[0].before)
            && VeloraLearnGate.isASCIITerm(rawBlocks[0].after)
        let isRewrite = similarity < rewriteSimilarityFloor && !isSingleASCIITermFix

        let blocks = rawBlocks.compactMap { span -> VeloraEditBlock? in
            classify(
                before: span.before,
                after: span.after,
                appliedEdits: appliedEdits,
                inRewrite: isRewrite
            )
        }
        return VeloraEditAnalysis(blocks: blocks, similarity: similarity, isRewrite: isRewrite)
    }

    /// Extracts standalone proper-noun / technical ASCII hotwords (e.g. `Neon`,
    /// `Opus`, `Claude`, `Qwen3-ASR`) introduced by the user when correcting a
    /// cross-script or heavy ASR mishearing (such as `酿 -> Neon` or
    /// `v815.6 -> Opus 5.6`). These are stored as biasing-only hotwords
    /// (`term == replacement`, `apply_mode = 'contextual'`) so BOTH X-ASR and
    /// Qwen3-ASR bias toward the proper noun without ever creating risky
    /// hard-replacement rules on common CJK characters or transient numbers.
    public static func extractStandaloneProperHotwords(
        inserted: String,
        userFinal: String,
        excluding: Set<String> = []
    ) -> [String] {
        let trimmedInserted = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFinal = userFinal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInserted.isEmpty,
              trimmedFinal.count >= 2,
              trimmedInserted != trimmedFinal,
              trimmedFinal.count <= max(trimmedInserted.count * 2 + 24, 60) else {
            return []
        }

        // Guard against unrelated full-field rewrites (e.g. replacing a Chinese
        // sentence with a completely different English sentence) while keeping
        // very short single-term / two-token corrections (`酿 -> Neon`, `v815.6 -> Opus 5.6`).
        let similarity = VeloraTextSimilarity.normalizedSimilarity(trimmedInserted, trimmedFinal)
        if similarity < 0.25 {
            let finalWords = trimmedFinal.split(whereSeparator: \.isWhitespace)
            guard trimmedInserted.count <= 16, finalWords.count <= 2 else {
                return []
            }
        }

        let rawSpans = editSpans(before: trimmedInserted, after: trimmedFinal)
        guard !rawSpans.isEmpty, rawSpans.count <= 4 else {
            return []
        }

        // Disallow adjacent ASCII word chars or apostrophes so contractions
        // (`Don't`, `Didn't`, `Let's`) are NEVER split into pseudo-proper nouns (`Don`, `Didn`, `Let`).
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9_'’])[A-Za-z][A-Za-z0-9]*(?:[._\-][A-Za-z0-9]+)*(?![A-Za-z0-9_'’])"#
        ) else {
            return []
        }

        func extractTokens(in text: String) -> [String] {
            let ns = text as NSString
            let range = NSRange(location: 0, length: ns.length)
            return regex.matches(in: text, range: range).map { ns.substring(with: $0.range) }
        }

        /// True when `token` is plain sentence-case `^[A-Z][a-z]+$` (no internal
        /// uppercase, digit, hyphen, dot, or underscore).
        func isPlainTitleCase(_ token: String) -> Bool {
            guard token.count >= 2,
                  let first = token.first,
                  first.isASCII, first.isUppercase else {
                return false
            }
            return token.dropFirst().allSatisfy { $0.isASCII && $0.isLowercase }
        }

        /// True when EVERY occurrence of `token` in `trimmedFinal` appears at a
        /// sentence start immediately followed by whitespace + a lowercase ASCII word
        /// (e.g. `"Because it failed"`, `"Meeting at 3pm"`), strongly indicating
        /// sentence-initial capitalization of an ordinary English word rather than
        /// a standalone proper noun.
        func isSentenceInitialEnglishLeadWord(_ token: String) -> Bool {
            guard isPlainTitleCase(token) else { return false }
            let finalNS = trimmedFinal as NSString
            let fullRange = NSRange(location: 0, length: finalNS.length)
            let matches = regex.matches(in: trimmedFinal, range: fullRange)
                .filter { finalNS.substring(with: $0.range) == token }
            guard !matches.isEmpty else { return false }
            let boundaryChars = CharacterSet(charactersIn: ".!?。！？\n")
            for m in matches {
                // Check left context: start of string or sentence-ending punctuation + optional whitespace.
                var atSentenceStart = false
                if m.range.location == 0 {
                    atSentenceStart = true
                } else {
                    let prefix = finalNS.substring(to: m.range.location)
                        .trimmingCharacters(in: .whitespaces)
                    if prefix.isEmpty {
                        atSentenceStart = true
                    } else if let lastScalar = prefix.unicodeScalars.last,
                              boundaryChars.contains(lastScalar) {
                        atSentenceStart = true
                    }
                }
                guard atSentenceStart else { return false }

                // Check right context: whitespace followed by a lowercase ASCII word.
                let afterLoc = m.range.location + m.range.length
                guard afterLoc < finalNS.length else { return false }
                let rest = finalNS.substring(from: afterLoc)
                guard let firstRest = rest.first, firstRest.isWhitespace else { return false }
                let trimmedRest = rest.drop(while: \.isWhitespace)
                guard let nextCh = trimmedRest.first,
                      nextCh.isASCII && nextCh.isLowercase else {
                    return false
                }
            }
            return true
        }

        let excludedKeys = Set(excluding.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let existingTokens = Set(extractTokens(in: trimmedInserted).map { $0.lowercased() })
        var result: [String] = []
        var seen = Set<String>()

        for span in rawSpans {
            let before = span.before.trimmingCharacters(in: .whitespacesAndNewlines)
            let after = span.after.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !before.isEmpty, before.count <= 24,
                  !after.isEmpty, after.count <= 32 else {
                continue
            }
            for token in extractTokens(in: after) {
                let key = token.lowercased()
                guard !excludedKeys.contains(key),
                      !existingTokens.contains(key),
                      VeloraLearnGate.isStandaloneProperHotword(token),
                      !isSentenceInitialEnglishLeadWord(token),
                      seen.insert(key).inserted else {
                    continue
                }
                result.append(token)
            }
        }
        return result
    }

    // MARK: - Diff

    /// Contiguous non-equal spans from a character-level LCS alignment.
    /// Adjacent spans separated by a single unchanged character are merged so
    /// 「反回结果」→「返回结果」 and 「反回接果」→「返回结果」 both yield one
    /// block instead of confetti.
    static func editSpans(before: String, after: String) -> [(before: String, after: String)] {
        let a = Array(before)
        let b = Array(after)
        guard a != b else {
            return []
        }
        // Guard against pathological inputs — dictation spans are short.
        guard a.count <= 2_000, b.count <= 2_000 else {
            return [(before, after)]
        }

        // LCS table (a.count+1) x (b.count+1).
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        if !a.isEmpty && !b.isEmpty {
            for i in 1...a.count {
                for j in 1...b.count {
                    lcs[i][j] = a[i - 1] == b[j - 1]
                        ? lcs[i - 1][j - 1] + 1
                        : max(lcs[i - 1][j], lcs[i][j - 1])
                }
            }
        }

        // Backtrack into per-position ops, then group.
        enum Op { case equal(Character), delete(Character), insert(Character) }
        var ops: [Op] = []
        var i = a.count
        var j = b.count
        while i > 0 || j > 0 {
            if i > 0, j > 0, a[i - 1] == b[j - 1] {
                ops.append(.equal(a[i - 1]))
                i -= 1
                j -= 1
            } else if j > 0, i == 0 || lcs[i][j - 1] >= lcs[i - 1][j] {
                ops.append(.insert(b[j - 1]))
                j -= 1
            } else {
                ops.append(.delete(a[i - 1]))
                i -= 1
            }
        }
        ops.reverse()

        struct IndexedSpan {
            var aStart: Int
            var aEnd: Int
            var bStart: Int
            var bEnd: Int
        }

        var rawSpans: [IndexedSpan] = []
        var aPos = 0
        var bPos = 0
        var spanAStart = 0
        var spanBStart = 0
        var lastChangeAEnd = 0
        var lastChangeBEnd = 0
        var equalRun = 0
        var inSpan = false

        func flush() {
            if inSpan {
                rawSpans.append(IndexedSpan(
                    aStart: spanAStart,
                    aEnd: lastChangeAEnd,
                    bStart: spanBStart,
                    bEnd: lastChangeBEnd
                ))
                inSpan = false
            }
            equalRun = 0
        }

        for op in ops {
            switch op {
            case .equal:
                if inSpan {
                    equalRun += 1
                    // A short unchanged bridge keeps one logical edit together;
                    // two or more unchanged characters end the span.
                    if equalRun >= 2 {
                        flush()
                    }
                }
                aPos += 1
                bPos += 1
            case .delete:
                if !inSpan {
                    spanAStart = aPos
                    spanBStart = bPos
                    inSpan = true
                }
                equalRun = 0
                aPos += 1
                lastChangeAEnd = aPos
                lastChangeBEnd = bPos
            case .insert:
                if !inSpan {
                    spanAStart = aPos
                    spanBStart = bPos
                    inSpan = true
                }
                equalRun = 0
                bPos += 1
                lastChangeAEnd = aPos
                lastChangeBEnd = bPos
            }
        }
        flush()

        // Expand spans that touch an ASCII word character to enclosing ASCII
        // word boundaries so editing "Valer" -> "Velora" or "Typeles" ->
        // "Typeless" extracts the full token rather than "aler" -> "elora" or "" -> "s".
        func isASCIIWordChar(_ ch: Character) -> Bool {
            guard ch.isASCII else { return false }
            return ch.isLetter || ch.isNumber || ch == "-" || ch == "_"
        }

        var expanded: [IndexedSpan] = []
        for var span in rawSpans {
            let touchesASCIIWord =
                a[span.aStart..<span.aEnd].contains(where: isASCIIWordChar)
                || b[span.bStart..<span.bEnd].contains(where: isASCIIWordChar)
                || (span.aStart > 0 && isASCIIWordChar(a[span.aStart - 1]) && span.aEnd < a.count && isASCIIWordChar(a[span.aEnd]))
                || (span.bStart > 0 && isASCIIWordChar(b[span.bStart - 1]) && span.bEnd < b.count && isASCIIWordChar(b[span.bEnd]))
            if touchesASCIIWord {
                while span.aStart > 0 && isASCIIWordChar(a[span.aStart - 1]) { span.aStart -= 1 }
                while span.aEnd < a.count && isASCIIWordChar(a[span.aEnd]) { span.aEnd += 1 }
                while span.bStart > 0 && isASCIIWordChar(b[span.bStart - 1]) { span.bStart -= 1 }
                while span.bEnd < b.count && isASCIIWordChar(b[span.bEnd]) { span.bEnd += 1 }
            }
            if let last = expanded.last, span.aStart <= last.aEnd && span.bStart <= last.bEnd {
                expanded[expanded.count - 1].aEnd = max(last.aEnd, span.aEnd)
                expanded[expanded.count - 1].bEnd = max(last.bEnd, span.bEnd)
            } else {
                expanded.append(span)
            }
        }

        return expanded.compactMap { span in
            let before = String(a[span.aStart..<span.aEnd])
            let after = String(b[span.bStart..<span.bEnd])
            guard before != after, !(before.isEmpty && after.isEmpty) else { return nil }
            return (before, after)
        }
    }

    // MARK: - Classification

    static func classify(
        before: String,
        after: String,
        appliedEdits: [TextEdit],
        inRewrite: Bool
    ) -> VeloraEditBlock? {
        let trimmedBefore = before.trimmingCharacters(in: .whitespaces)
        let trimmedAfter = after.trimmingCharacters(in: .whitespaces)

        // Punctuation, spaces and line breaks are exactly the supervision needed
        // for per-app formatting preferences and punctuation-model training.
        // They are low-risk style signals and must never enter the ASR term pool.
        if isFormattingOnly(trimmedBefore) && isFormattingOnly(trimmedAfter) {
            return VeloraEditBlock(
                kind: .style,
                before: before,
                after: after,
                pinyinDistance: 0
            )
        }

        // Reverting our own hotword replacement is the strongest negative
        // signal and outranks every other classification.
        for edit in appliedEdits
        where !edit.from.isEmpty && trimmedBefore == edit.to && trimmedAfter == edit.from {
            return VeloraEditBlock(
                kind: .revertedHotword,
                before: trimmedBefore,
                after: trimmedAfter,
                pinyinDistance: VeloraPinyin.distance(trimmedBefore, trimmedAfter)
            )
        }

        // Pure insert/delete: the user changed what is being said.
        guard !trimmedBefore.isEmpty, !trimmedAfter.isEmpty else {
            return VeloraEditBlock(kind: .content, before: trimmedBefore, after: trimmedAfter, pinyinDistance: 0)
        }

        // ITN/formatting equivalence (三点 ↔ 3点, 百分之五 ↔ 5%): style, and
        // must never enter the hotword table.
        if isNumericFormattingPair(trimmedBefore, trimmedAfter) {
            return VeloraEditBlock(kind: .style, before: trimmedBefore, after: trimmedAfter, pinyinDistance: 0)
        }

        let pinyinDistance = VeloraPinyin.distance(trimmedBefore, trimmedAfter)
        let isASCIITechEdit = VeloraLearnGate.isASCIITerm(trimmedBefore) && VeloraLearnGate.isASCIITerm(trimmedAfter)
        let isShort: Bool = isASCIITechEdit
            ? ((2...24).contains(trimmedBefore.count) && (2...24).contains(trimmedAfter.count))
            : ((1...6).contains(trimmedBefore.count) && (1...6).contains(trimmedAfter.count))
        let isSoundOrTechMatch: Bool
        if VeloraPinyin.isNearHomophone(trimmedBefore, trimmedAfter) {
            isSoundOrTechMatch = true
        } else if isASCIITechEdit && VeloraLearnGate.looksLikeProperOrTechTerm(trimmedAfter) {
            // ASR mishearings of English brand/tech words ("Valer"/"Vivalo" -> "Velora",
            // "Qwin" -> "Qwen3-ASR") often exceed strict 1/3 edit distance while sharing
            // initial consonant/letter or moderate Levenshtein proximity.
            let lb = trimmedBefore.lowercased()
            let la = trimmedAfter.lowercased()
            let maxLen = max(lb.count, la.count)
            let sameInitial = lb.first != nil && lb.first == la.first
            let sharedLetters = Set(lb).intersection(Set(la)).count
            let sharedRatio = Double(sharedLetters) / Double(max(1, min(Set(lb).count, Set(la).count)))
            isSoundOrTechMatch = (sameInitial && (pinyinDistance <= max(3, (maxLen * 2) / 3) || sharedRatio >= 0.5))
                || pinyinDistance <= max(2, maxLen / 2)
        } else {
            isSoundOrTechMatch = false
        }
        if isShort,
           !inRewrite,
           isSoundOrTechMatch,
           VeloraLearnGate.isASRFixSpan(term: trimmedBefore, replacement: trimmedAfter) {
            return VeloraEditBlock(
                kind: .asrFix,
                before: trimmedBefore,
                after: trimmedAfter,
                pinyinDistance: pinyinDistance
            )
        }

        return VeloraEditBlock(
            kind: .style,
            before: trimmedBefore,
            after: trimmedAfter,
            pinyinDistance: pinyinDistance
        )
    }

    static func isFormattingOnly(_ text: String) -> Bool {
        text.isEmpty || text.allSatisfy { $0.isPunctuation || $0.isSymbol || $0.isWhitespace }
    }

    /// Both sides express a number/date/unit in different notations.
    static func isNumericFormattingPair(_ a: String, _ b: String) -> Bool {
        let numericish = CharacterSet(charactersIn: "0123456789〇零一二两三四五六七八九十百千万亿点比第%.:：年月日号时点分秒个")
        func isNumericish(_ text: String) -> Bool {
            let hasDigitOrNumeral = text.contains { character in
                character.isNumber || "〇零一二两三四五六七八九十百千万亿".contains(character)
            }
            return hasDigitOrNumeral && text.unicodeScalars.allSatisfy { numericish.contains($0) }
        }
        return isNumericish(a) && isNumericish(b)
    }
}

/// Gate deciding whether a mined pair may enter the hotword table. High-
/// frequency function words are hard-banned: one bad entry silently rewrites
/// every future dictation (HomophoneReplacer replaces unconditionally).
public enum VeloraLearnGate {
    /// True when the token is a pure-ASCII English/technical term (letters, digits,
    /// hyphen, underscore, dot, or at most 2 interior spaces) containing at least
    /// two ASCII letters.
    public static func isASCIITerm(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...24).contains(trimmed.count) else { return false }
        var letterCount = 0
        var spaceCount = 0
        for ch in trimmed {
            guard ch.isASCII else { return false }
            if ch.isLetter {
                letterCount += 1
            } else if ch == " " {
                spaceCount += 1
                if spaceCount > 2 { return false }
            } else if ch.isNumber || ch == "-" || ch == "_" || ch == "." {
                continue
            } else {
                return false
            }
        }
        return letterCount >= 2
    }

    /// True when an ASCII term has proper-noun or technical cues (capitalized,
    /// CamelCase, acronym, or hyphenated/versioned identifier like `Qwen3-ASR`).
    public static func looksLikeProperOrTechTerm(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isASCIITerm(trimmed) else { return false }
        if trimmed.contains(where: { $0.isUppercase }) { return true }
        if trimmed.contains("-") || trimmed.contains("_") || trimmed.contains(".") { return true }
        return trimmed.contains(where: \.isNumber)
    }

    /// True when `scalar` belongs to a CJK ideograph / kana / hangul block.
    public static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3400...0x4DBF).contains(scalar.value)
            || (0x3040...0x30FF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value)
    }

    /// True when `text` is a valid non-ASCII (CJK or mixed) lexicon span:
    /// requires >= 2 CJK characters, OR a mixed CJK + ASCII span with >= 1 CJK
    /// character and >= 2 ASCII letters (blocking single-char CJK like "数"/"态"
    /// and blocking pure-ASCII single letters like "R" from slipping into this branch).
    public static func isValidCJKOrMixedTerm(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...6).contains(trimmed.count) else { return false }
        let forbidden = CharacterSet(charactersIn: "0123456789/\\@#$&*<>{}[]()=+~`|\"'")
        guard trimmed.rangeOfCharacter(from: forbidden) == nil else {
            return false
        }
        var cjkCount = 0
        var asciiLetters = 0
        for scalar in trimmed.unicodeScalars {
            if isCJKScalar(scalar) {
                cjkCount += 1
            } else if (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) {
                asciiLetters += 1
            }
        }
        return cjkCount >= 2 || (cjkCount >= 1 && asciiLetters >= 2)
    }

    /// True when `text` is a high-frequency common English word (lowercase / non-proper)
    /// that should never be injected as an ASR biasing replacement or auto-learned term.
    public static func isCommonHighFreqEnglishWord(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII) else { return false }
        let lower = trimmed.lowercased()
        if stopwords.contains(lower) || commonEnglishWords.contains(lower) {
            // Preserve genuine proper/technical forms like `Next.js` or `GoLang`,
            // while still rejecting plain lowercase or sentence-cased common words
            // (`fly`, `Fly`, `Root cause`, `Update`).
            let hasTechCue = trimmed.contains("-") || trimmed.contains("_") || trimmed.contains(".")
                || trimmed.contains(where: \.isNumber)
                || trimmed.dropFirst().contains(where: \.isUppercase)
            return !hasTechCue
        }
        return false
    }

    /// True when `term` (the LEFT side of a correction pair) is itself a high-frequency
    /// legitimate word (e.g. `更新 -> 根因`, `分数 -> 飞书`). Such pairs must never be
    /// auto-hard-replaced, must not enter guardrails, and need a higher promotion bar
    /// (>=3 sessions) before biasing LLM `<terms>`, while their canonical `replacement`
    /// remains valuable for ASR biasing.
    public static func isHighFreqTerm(_ term: String) -> Bool {
        let lower = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return stopwords.contains(lower)
            || highFreqChineseTerms.contains(lower)
            || commonEnglishWords.contains(lower)
    }

    /// Broader edit-block classifier for `VeloraEditAnalyzer` (which tags spans as
    /// `.asrFix` for journal telemetry and sentence-level `correction_examples`).
    /// Permits 1-char CJK homophone diffs (e.g. `市 -> 时`, `画 -> 话`) so sentence
    /// context is still captured, while `isLearnablePair` strictly blocks 1-char
    /// spans from entering the standalone `terms` hotword table.
    public static func isASRFixSpan(term: String, replacement: String) -> Bool {
        if isLearnablePair(term: term, replacement: replacement) {
            return true
        }
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTerm.count == 1, trimmedReplacement.count == 1,
              trimmedTerm != trimmedReplacement,
              !stopwords.contains(trimmedTerm.lowercased()),
              !stopwords.contains(trimmedReplacement.lowercased()) else {
            return false
        }
        return trimmedTerm.unicodeScalars.allSatisfy(isCJKScalar)
            && trimmedReplacement.unicodeScalars.allSatisfy(isCJKScalar)
    }

    /// True when `text` is a single proper-noun or technical ASCII token safe
    /// to store as a biasing-only standalone hotword (`term == replacement`),
    /// such as `Neon`, `Opus`, `Claude`, `Qwen3-ASR`, or `Next.js`.
    /// Rejects plain lowercase words, common everyday English words (`Hello`,
    /// `OK`, `Done`, `Issue`), and short version/priority codes (`P0`, `v2`, `5.6`).
    public static func isStandaloneProperHotword(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(" "),
              isASCIITerm(trimmed),
              looksLikeProperOrTechTerm(trimmed),
              !stopwords.contains(trimmed.lowercased()),
              !isCommonHighFreqEnglishWord(trimmed) else {
            return false
        }
        return true
    }

    public static func isLearnablePair(term: String, replacement: String) -> Bool {
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SQLiteMemoryStore.isReasonableTermPair(term: trimmedTerm, replacement: trimmedReplacement),
              trimmedTerm.count >= 2,
              trimmedReplacement.count >= 2 else {
            return false
        }
        let lowerTerm = trimmedTerm.lowercased()
        let lowerReplacement = trimmedReplacement.lowercased()
        guard !stopwords.contains(lowerTerm), !stopwords.contains(lowerReplacement) else {
            return false
        }
        guard !isCommonHighFreqEnglishWord(trimmedReplacement) else {
            return false
        }
        let termIsASCII = trimmedTerm.allSatisfy(\.isASCII)
        let replIsASCII = trimmedReplacement.allSatisfy(\.isASCII)
        if termIsASCII && replIsASCII {
            return isASCIITerm(trimmedTerm) && isASCIITerm(trimmedReplacement)
        }
        // Pure-ASCII single letters (e.g. "R" -> "L") or malformed ASCII tokens
        // must NEVER fall through into the CJK branch.
        if termIsASCII && !isASCIITerm(trimmedTerm) {
            return false
        }
        if replIsASCII && !isASCIITerm(trimmedReplacement) {
            return false
        }
        let termValid = termIsASCII ? isASCIITerm(trimmedTerm) : isValidCJKOrMixedTerm(trimmedTerm)
        let replValid = replIsASCII ? isASCIITerm(trimmedReplacement) : isValidCJKOrMixedTerm(trimmedReplacement)
        return termValid && replValid
    }

    /// Common everyday English words that should not pollute ASR context prompts
    /// or be auto-learned as canonical replacements.
    public static let commonEnglishWords: Set<String> = [
        "fly", "root", "cause", "root cause", "update", "score", "chat", "test", "code",
        "file", "data", "user", "name", "time", "line", "list", "text", "word", "page",
        "link", "open", "save", "send", "read", "edit", "copy", "move", "find", "show",
        "hide", "view", "mode", "type", "form", "note", "task", "plan", "work", "team",
        "help", "info", "next", "back", "done", "main", "base", "core", "real", "true",
        "false", "good", "best", "fast", "slow", "high", "low", "long", "short", "full",
        "half", "part", "case", "step", "item", "tool", "check", "start", "stop", "make",
        "take", "give", "keep", "call", "wait", "need", "want", "know", "look", "seem",
        "feel", "try", "ask", "use", "run", "set", "get", "put", "add", "new", "old",
        "big", "small", "first", "last", "same", "other", "right", "left", "side", "end",
        "point", "place", "thing", "issue", "story", "video", "audio", "voice", "input",
        "output", "error", "debug", "build", "draft", "final", "local", "cloud", "model",
        "ok", "okay", "hello", "hi", "hey", "yes", "yeah", "yep", "nope", "no",
        "thanks", "thank", "please", "sorry", "sure", "well", "actually", "really", "maybe",
        "prompt", "system", "window", "screen", "button", "review", "search", "select",
        "cancel", "delete", "create", "change", "status", "report", "result", "config",
        "option", "detail", "summary", "context", "session", "message", "channel", "history",
    ]

    /// High-frequency legitimate Chinese words that occasionally suffer homophone
    /// ASR errors (e.g. `更新 -> 根因`, `分数 -> 飞书`). Kept out of hard-replace and
    /// guardrails, and held to a stricter promotion bar (>=3 sessions) for `<terms>`.
    public static let highFreqChineseTerms: Set<String> = [
        "更新", "分数", "对话", "会议", "项目", "方案", "需求", "代码", "系统", "接口",
        "数据", "模型", "文档", "版本", "产品", "用户", "功能", "内容", "信息", "报告",
        "计划", "测试", "处理", "分析", "记录", "查看", "检查", "修改", "调整", "优化",
        "确认", "完成", "支持", "使用", "开发", "设计", "运行", "发布", "部署", "同步",
        "配置", "环境", "本地", "在线", "网络", "服务", "页面", "界面", "按钮", "文件",
        "目录", "路径", "方式", "方法", "原理", "原因", "效果", "体验", "质量", "性能",
        "效率", "成本", "风险", "安全", "权限", "账号", "密码", "问题", "流程", "逻辑",
        "结构", "格式", "段落", "列表", "标题", "正文", "评论", "回复", "通知", "提醒",
        "历史", "状态", "背景", "目标", "范围", "进度", "节奏", "安排", "讨论", "沟通",
        "反馈", "建议", "结论", "总结", "对比", "评估", "验证", "排查", "定位", "修复",
    ]

    /// Common zh/en function and everyday words. Deliberately small: it only
    /// has to stop the catastrophic cases (的/了/we/you rewriting everywhere),
    /// the promotion gate (≥2 hits across ≥2 sessions) handles the long tail.
    public static let stopwords: Set<String> = [
        // zh single-character function words
        "的", "了", "是", "我", "你", "他", "她", "它", "这", "那", "都", "也", "很", "就",
        "再", "又", "会", "要", "想", "说", "看", "听", "做", "去", "来", "到", "在", "有",
        "和", "跟", "给", "把", "被", "让", "从", "对", "为", "上", "下", "前", "后", "里",
        "外", "中", "大", "小", "多", "少", "好", "新", "老", "高", "低", "长", "短", "不",
        "没", "别", "更", "最", "还", "才", "只", "先", "点", "些", "个", "位", "件", "种",
        // zh common words
        "我们", "你们", "他们", "她们", "这个", "那个", "这些", "那些", "什么", "怎么",
        "为什么", "因为", "所以", "但是", "可是", "如果", "就是", "还是", "或者", "而且",
        "然后", "现在", "今天", "明天", "昨天", "时间", "问题", "事情", "东西", "地方",
        "大家", "自己", "没有", "不是", "可以", "不能", "应该", "需要", "觉得", "知道",
        "认为", "希望", "一下", "一个", "一些", "很多", "非常", "真的", "其实", "已经",
        "开始", "结束", "工作", "生活", "朋友", "感觉", "意思", "方面", "情况", "结果",
        "确定", "肯定", "直接", "刚才", "以后", "之前", "之后", "上面", "下面", "里面",
        // en function words
        "the", "a", "an", "and", "or", "but", "of", "to", "in", "on", "for", "with",
        "is", "are", "was", "were", "be", "been", "it", "this", "that", "these", "those",
        "i", "we", "you", "he", "she", "they", "my", "our", "your", "at", "by", "from",
        "as", "if", "so", "no", "not", "do", "did", "does", "have", "has", "had", "will",
        "would", "can", "could", "should", "there", "here", "what", "when", "where",
        "who", "how", "then", "than", "them", "his", "her", "its", "about", "into",
    ]
}

/// Locates "the span we inserted" inside a later snapshot of the same text
/// field, using the unchanged text around the span as anchors. Anchor-based
/// on purpose: offsets drift the moment the user edits anything ABOVE the
/// span, while the surrounding context usually survives.
public enum VeloraSpanAnchor {
    public struct Extraction: Sendable, Equatable {
        public var span: String
        public var method: String

        public init(span: String, method: String) {
            self.span = span
            self.method = method
        }
    }

    /// Terminal-grid hosts (iTerm2, Terminal.app) expose the screen as wrapped
    /// rows: hard \n (and \r) land INSIDE any span longer than one row, which
    /// breaks exact span matches and poisons diffs with phantom newlines.
    /// Observations on such hosts run entirely in wrap-stripped space — the
    /// observer strips every value it reads with this before matching/diffing.
    public static func strippingHardWraps(_ text: String) -> String {
        // Drop newlines AND the padding spaces just before them: a CJK
        // double-width char that does not fit the last column leaves a
        // one-column gap, which the grid renders as trailing space(s).
        // Interior spaces are real content and are preserved.
        // Character.isNewline also matches the CRLF grapheme cluster, which
        // a plain == "\n" / == "\r" comparison would miss entirely.
        //
        // NUL: iTerm2 represents the SECOND cell of every double-width char
        // as U+0000 in its accessibility string (probed live 2026-07-07:
        // 18-char CJK needle, 16 gaps, all U+0000) — so Chinese spans can
        // never match without dropping them.
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpaces = 0
        for ch in text {
            if ch == "\0" {
                continue
            } else if ch.isNewline {
                pendingSpaces = 0
            } else if ch == " " {
                pendingSpaces += 1
            } else {
                if pendingSpaces > 0 {
                    result += String(repeating: " ", count: pendingSpaces)
                    pendingSpaces = 0
                }
                result.append(ch)
            }
        }
        if pendingSpaces > 0 {
            result += String(repeating: " ", count: pendingSpaces)
        }
        return result
    }

    /// - Parameters:
    ///   - baseline: full field value right after insertion.
    ///   - spanStart/spanLength: character offsets of the inserted text in `baseline`.
    ///   - updated: full field value at settle time.
    public static func extractSpan(
        baseline: String,
        spanStart: Int,
        spanLength: Int,
        updated: String
    ) -> Extraction? {
        let baseChars = Array(baseline)
        guard spanStart >= 0, spanLength > 0, spanStart + spanLength <= baseChars.count else {
            return nil
        }
        let updatedChars = Array(updated)
        // Very large documents make fuzzy fallbacks quadratic; anchors still
        // work because they are exact-match. Only the fallback is capped.
        let prefixAnchor = anchor(from: baseChars, end: spanStart, length: 16)
        let suffixAnchor = anchor(from: baseChars, start: spanStart + spanLength, length: 16)

        let originalSpan = Array(baseChars[spanStart..<(spanStart + spanLength)])
        // Solve the two anchors as a PAIR: pick the (prefix-end, suffix-start)
        // combination whose gap is closest to the original span length. Solving
        // them independently (last prefix, then first suffix after it) mis-locates
        // when the prefix context repeats AFTER the span.
        let (lowerBound, upperBound) = locateAnchorPair(
            prefix: prefixAnchor,
            suffix: suffixAnchor,
            in: updatedChars,
            expectedGap: spanLength
        )

        switch (lowerBound, upperBound) {
        case let (.some(low), .some(high)) where high >= low:
            return Extraction(span: String(updatedChars[low..<high]), method: "anchors")
        case let (.some(low), nil) where suffixAnchor.isEmpty:
            // Inserted at end of document: everything after the prefix anchor.
            return Extraction(span: String(updatedChars[low...]), method: "prefix_anchor_to_end")
        case let (nil, .some(high)) where prefixAnchor.isEmpty:
            return Extraction(span: String(updatedChars[..<high]), method: "start_to_suffix_anchor")
        case let (.some(low), _):
            // Prefix anchor survived, suffix did not: fuzzy-match the span
            // itself in a bounded region after the anchor.
            let end = min(updatedChars.count, low + spanLength * 2 + 32)
            guard low < end,
                  let range = fuzzyLocate(originalSpan, in: Array(updatedChars[low..<end])) else {
                return nil
            }
            return Extraction(
                span: String(updatedChars[(low + range.lowerBound)..<(low + range.upperBound)]),
                method: "prefix_anchor_fuzzy"
            )
        case let (nil, .some(high)):
            let start = max(0, high - spanLength * 2 - 32)
            guard start < high,
                  let range = fuzzyLocate(originalSpan, in: Array(updatedChars[start..<high])) else {
                return nil
            }
            return Extraction(
                span: String(updatedChars[(start + range.lowerBound)..<(start + range.upperBound)]),
                method: "suffix_anchor_fuzzy"
            )
        default:
            // Both anchors empty means the span WAS the whole field.
            if prefixAnchor.isEmpty && suffixAnchor.isEmpty {
                return Extraction(span: updated, method: "whole_field")
            }
            // No anchor survived at all: last-resort fuzzy over small fields
            // only — big documents would make this quadratic.
            guard updatedChars.count <= 2_000,
                  let range = fuzzyLocate(originalSpan, in: updatedChars) else {
                return nil
            }
            return Extraction(
                span: String(updatedChars[range.lowerBound..<range.upperBound]),
                method: "fuzzy"
            )
        }
    }

    /// Best sliding-window match of `span` inside `text` by normalized
    /// similarity. Three window sizes cover shrink/grow edits; the region is
    /// expected to be pre-bounded by the caller. Public because the capture
    /// path also uses it to arm an observation when the user already started
    /// editing before capture landed.
    public static func fuzzyLocate(
        _ span: [Character],
        in text: [Character],
        minSimilarity: Double = 0.6
    ) -> Range<Int>? {
        guard !span.isEmpty, !text.isEmpty, text.count <= 4_000 else {
            return nil
        }
        let spanText = String(span)
        let sizes = Set([
            max(1, span.count * 2 / 3),
            span.count,
            span.count * 4 / 3 + 1,
        ]).filter { $0 <= text.count }
        var best: (range: Range<Int>, similarity: Double)?
        for size in sizes {
            for start in 0...(text.count - size) {
                let window = String(text[start..<(start + size)])
                let similarity = VeloraTextSimilarity.normalizedSimilarity(spanText, window)
                if similarity >= minSimilarity, similarity > (best?.similarity ?? 0) {
                    best = (start..<(start + size), similarity)
                }
            }
        }
        return best?.range
    }

    /// All indices just past each occurrence of `anchor` in `text`.
    private static func anchorEnds(_ anchor: [Character], in text: [Character]) -> [Int] {
        guard !anchor.isEmpty, text.count >= anchor.count else {
            return []
        }
        var ends: [Int] = []
        for start in 0...(text.count - anchor.count)
        where Array(text[start..<(start + anchor.count)]) == anchor {
            ends.append(start + anchor.count)
        }
        return ends
    }

    /// All start indices of each occurrence of `anchor` in `text`.
    private static func anchorStarts(_ anchor: [Character], in text: [Character]) -> [Int] {
        guard !anchor.isEmpty, text.count >= anchor.count else {
            return []
        }
        var starts: [Int] = []
        for start in 0...(text.count - anchor.count)
        where Array(text[start..<(start + anchor.count)]) == anchor {
            starts.append(start)
        }
        return starts
    }

    /// Chooses the prefix-end / suffix-start pair whose gap is closest to the
    /// expected span length, degrading each anchor to its inner 6 chars if the
    /// full context was grazed by an edit. Empty anchors mean the span sat at a
    /// document edge and are returned as nil so the caller's edge cases handle them.
    private static func locateAnchorPair(
        prefix: [Character],
        suffix: [Character],
        in text: [Character],
        expectedGap: Int
    ) -> (Int?, Int?) {
        var ends = anchorEnds(prefix, in: text)
        if ends.isEmpty, prefix.count > 6 {
            ends = anchorEnds(Array(prefix.suffix(6)), in: text)
        }
        var starts = anchorStarts(suffix, in: text)
        if starts.isEmpty, suffix.count > 6 {
            starts = anchorStarts(Array(suffix.prefix(6)), in: text)
        }

        let low: Int? = prefix.isEmpty ? nil : ends.min(by: { abs($0 - 0) < abs($1 - 0) })
        // For empty prefix, edge case returns nil low; keep suffix best guess.
        if prefix.isEmpty {
            return (nil, suffix.isEmpty ? nil : starts.first)
        }
        if suffix.isEmpty {
            return (low, nil)
        }
        guard !ends.isEmpty, !starts.isEmpty else {
            return (ends.isEmpty ? nil : low, nil)
        }

        var best: (low: Int, high: Int, cost: Int)?
        for end in ends {
            for start in starts where start >= end {
                let cost = abs((start - end) - expectedGap)
                if cost < (best?.cost ?? Int.max) {
                    best = (end, start, cost)
                }
            }
        }
        if let best {
            return (best.low, best.high)
        }
        // No suffix occurs after any prefix end: fall back to nearest prefix end.
        return (low, nil)
    }

    private static func anchor(from characters: [Character], end: Int, length: Int) -> [Character] {
        let start = max(0, end - length)
        guard start < end else {
            return []
        }
        return Array(characters[start..<end])
    }

    private static func anchor(from characters: [Character], start: Int, length: Int) -> [Character] {
        let end = min(characters.count, start + length)
        guard start < end else {
            return []
        }
        return Array(characters[start..<end])
    }
}
