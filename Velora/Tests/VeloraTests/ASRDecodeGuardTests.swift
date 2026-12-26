import Foundation
import Testing
@testable import Velora

struct ASRDecodeGuardTests {
    // MARK: - ASRDecodeGuard.effectiveMaxTokens

    @Test func effectiveMaxTokensScalesWithAudioDurationAndRespectsCeiling() {
        // Sub-1s and 1s audio -> 1s * 20 + 48 = 68 (clamped >= 64).
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 0, configuredMaxTokens: 1_024) == 68)
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 8_000, configuredMaxTokens: 1_024) == 68)
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 16_000, configuredMaxTokens: 1_024) == 68)

        // 3s chunk -> 60 + 48 = 108.
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 48_000, configuredMaxTokens: 1_024) == 108)
        // 12s max chunk -> 240 + 48 = 288.
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 192_000, configuredMaxTokens: 1_024) == 288)
        // 60s long audio -> clamped by configuredMaxTokens (1024).
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 960_000, configuredMaxTokens: 1_024) == 1_024)
        // Explicit tiny configured limit (e.g. wakeTouch maxTokens=1) always wins.
        #expect(ASRDecodeGuard.effectiveMaxTokens(audioSampleCount: 16_000, configuredMaxTokens: 1) == 1)
    }

    // MARK: - ASRDecodeGuard.repetitionTrimCount

    @Test func healthyTokensAndShortRepeatsDoNotTriggerRepetitionGuard() {
        #expect(ASRDecodeGuard.repetitionTrimCount(in: [10, 20, 30, 40, 50]) == nil)
        // 7 consecutive identical tokens is below threshold (8).
        #expect(ASRDecodeGuard.repetitionTrimCount(in: [1, 2, 9, 9, 9, 9, 9, 9, 9]) == nil)
        // 3 consecutive bigram repeats is below threshold (4).
        #expect(ASRDecodeGuard.repetitionTrimCount(in: [1, 2, 3, 4, 3, 4, 3, 4]) == nil)
    }

    @Test func singleTokenLoopIsDetectedAndTrimmedToOne() {
        var tokens = [100, 200] + Array(repeating: 42, count: 8)
        let trim = ASRDecodeGuard.repetitionTrimCount(in: tokens)
        #expect(trim == 7)
        if let trim { tokens.removeLast(trim) }
        #expect(tokens == [100, 200, 42])
    }

    @Test func multiTokenNGramLoopIsDetectedAndTrimmedToSingleOccurrence() {
        // 3-token phrase [7, 8, 9] repeated 4 times consecutively.
        var tokens = [1, 2, 7, 8, 9, 7, 8, 9, 7, 8, 9, 7, 8, 9]
        let trim = ASRDecodeGuard.repetitionTrimCount(in: tokens)
        #expect(trim == 9)
        if let trim { tokens.removeLast(trim) }
        #expect(tokens == [1, 2, 7, 8, 9])
    }

    // MARK: - MLXExecutionGate Priority

    @Test func executionGatePrioritizesInteractiveOverSpeculativeAndBackground() async throws {
        let gate = MLXExecutionGate()
        let order = OrderRecorder()

        // Hold the gate with an initial task so waiters enqueue deterministically.
        let holderStarted = AsyncStream<Void>.makeStream()
        let releaseHolder = AsyncStream<Void>.makeStream()

        let holder = Task {
            try await gate.withExclusiveAccess(priority: .background) {
                holderStarted.continuation.yield()
                for await _ in releaseHolder.stream { break }
            }
        }
        for await _ in holderStarted.stream { break }

        // Enqueue background -> speculative -> interactive while gate is held.
        let bg = Task {
            try await gate.withExclusiveAccess(priority: .background) {
                await order.append("background")
            }
        }
        try await Task.sleep(nanoseconds: 15_000_000)

        let spec = Task {
            try await gate.withExclusiveAccess(priority: .speculative) {
                await order.append("speculative")
            }
        }
        try await Task.sleep(nanoseconds: 15_000_000)

        let interactive = Task {
            try await MLXExecutionGate.$currentPriority.withValue(.interactive) {
                let (_, waitMS) = try await gate.withExclusiveAccessTimed {
                    await order.append("interactive")
                }
                #expect(waitMS >= 0)
            }
        }
        try await Task.sleep(nanoseconds: 15_000_000)

        // Release holder and await all three waiters.
        releaseHolder.continuation.yield()
        releaseHolder.continuation.finish()
        try await holder.value
        try await interactive.value
        try await spec.value
        try await bg.value

        let recorded = await order.values
        #expect(recorded == ["interactive", "speculative", "background"])
    }

    // MARK: - RollingComposer.cancelInFlightDraft

    @Test func cancelInFlightDraftYieldsWithoutPreventingCommit() async throws {
        let polisher = CancellableStubPolisher()
        let composer = RollingComposer(polisher: polisher)

        // Trigger a slow speculative endpoint.
        await composer.onEndpoint("第一句")
        try await Task.sleep(nanoseconds: 25_000_000)

        // Cancel only the in-flight speculative draft (as on key release with pending tail).
        await composer.cancelInFlightDraft()
        try await Task.sleep(nanoseconds: 25_000_000)

        // Subsequent commit must still succeed cleanly on the full transcript.
        let output = try await composer.commit("第一句，第二句")
        #expect(output.text == "polished:第一句，第二句")
        #expect(output.trace.finalSource == "regenerated")
    }

    // MARK: - ASRDecodeGuard.stripLanguageHeader

    @Test func stripLanguageHeaderHandlesLeadingWhitespaceAndTagLeaks() {
        let clean = ASRDecodeGuard.stripLanguageHeader(from: "language Chinese<asr_text>你好世界")
        #expect(clean.rawLanguage == "Chinese")
        #expect(clean.transcript == "你好世界")

        // Regression for real clip b7b9fd6d: leading space/newline before `language Chinese<asr_text>`.
        let leadingWS = ASRDecodeGuard.stripLanguageHeader(from: "\n language Chinese<asr_text>现在是什么进展了？")
        #expect(leadingWS.rawLanguage == "Chinese")
        #expect(leadingWS.transcript == "现在是什么进展了？")

        let noneLang = ASRDecodeGuard.stripLanguageHeader(from: " language None<asr_text>hello")
        #expect(noneLang.rawLanguage == nil)
        #expect(noneLang.transcript == "hello")

        let parsedNone = ASRDecodeGuard.parseLanguageHeader(from: " language None<asr_text>Velora")
        #expect(parsedNone.isNoSpeech == true)
        #expect(parsedNone.rawLanguage == nil)

        let parsedZh = ASRDecodeGuard.parseLanguageHeader(from: "language Chinese<asr_text>你好")
        #expect(parsedZh.isNoSpeech == false)
        #expect(parsedZh.rawLanguage == "Chinese")

        let plain = ASRDecodeGuard.stripLanguageHeader(from: "普通句子")
        #expect(plain.rawLanguage == nil)
        #expect(plain.transcript == "普通句子")
    }

    // MARK: - ASRDecodeGuard.isHotwordPromptEcho & ScreenTermExtractor.extractForQwenASR

    @Test func hotwordPromptEchoDetectsVerbatimAndMixedListHallucinationsWithoutFalsePositives() {
        let hotwords = ["飞书", "根因", "Slack", "prompt injection", "Velora", "ChatGPT"]

        // Verbatim comma-separated prompt echo
        #expect(ASRDecodeGuard.isHotwordPromptEcho("prompt injection, Velora", hotwords: hotwords))
        #expect(ASRDecodeGuard.isHotwordPromptEcho("Slack, prompt injection, Velora, ChatGPT.", hotwords: hotwords))
        // Space-separated pure hotword echo
        #expect(ASRDecodeGuard.isHotwordPromptEcho("prompt injection Velora", hotwords: hotwords))
        // Real incident A3039ECF: translated CJK hotwords + verbatim ASCII hotwords in order
        #expect(ASRDecodeGuard.isHotwordPromptEcho("Root cause, fly, prompt injection, Velora, ChatGPT.", hotwords: hotwords))

        // Must NEVER false-positive on real utterances or single-word dictation
        #expect(!ASRDecodeGuard.isHotwordPromptEcho("Velora", hotwords: hotwords))
        #expect(!ASRDecodeGuard.isHotwordPromptEcho("帮我查一下 Velora 里的 prompt injection 问题", hotwords: hotwords))
        #expect(!ASRDecodeGuard.isHotwordPromptEcho("Please check prompt injection in Velora today.", hotwords: hotwords))
    }

    @Test func stripTrailingHotwordPromptEchoRequiresAcousticAndStrictOrderMatch() {
        let hotwords = ["Slack", "prompt injection", "Velora", "Qwen3-ASR"]

        // 1. Real speech + trailing verbatim echo with >=800ms trailing non-speech -> stripped!
        let commaEcho = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "怎么能够给用户带来很明确的这个价值？ prompt injection, Velora, Qwen3-ASR.",
            hotwords: hotwords,
            trailingNonSpeechMS: 1_200
        )
        #expect(commaEcho.strippedEcho == true)
        #expect(commaEcho.transcript == "怎么能够给用户带来很明确的这个价值？")

        // 2. Newline / space separated trailing echo also stripped when acoustic gate holds!
        let spaceEcho = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "我们看下这个方案。\nVelora Qwen3-ASR",
            hotwords: hotwords,
            trailingNonSpeechMS: 900
        )
        #expect(spaceEcho.strippedEcho == true)
        #expect(spaceEcho.transcript == "我们看下这个方案。")

        // 3. Acoustic gate (<800ms trailing non-speech): NEVER strips even if text matches!
        let activeSpeech = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "请对比这两个引擎。Velora, Qwen3-ASR",
            hotwords: hotwords,
            trailingNonSpeechMS: 200
        )
        #expect(activeSpeech.strippedEcho == false)
        #expect(activeSpeech.transcript == "请对比这两个引擎。Velora, Qwen3-ASR")

        // 4. Strict mode: non-hotword prose in trailing sentence -> NEVER stripped!
        let realSuffix = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "第一句结束。请测试 Velora 和 Qwen3-ASR 的效果。",
            hotwords: hotwords,
            trailingNonSpeechMS: 1_500
        )
        #expect(realSuffix.strippedEcho == false)

        // 5. Dotted identifier (`Next.js` / `v7.1`) must NEVER be treated as a sentence boundary!
        let dotted = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "升级 Next.js 和 v7.1",
            hotwords: ["js", "v7", "Next.js"],
            trailingNonSpeechMS: 1_500
        )
        #expect(dotted.strippedEcho == false)
    }

    @Test func weakChunkDecodeGuardDropsRepetitionAndEnglishCoughHallucinations() {
        // Blocker 2 regression (ch31 cough -> "Oh, oh" with rep=true, lang=English, sf=17):
        #expect(ASRDecodeGuard.shouldDropWeakChunkDecode(
            isWeak: true,
            stoppedByRepetition: true,
            detectedLanguage: "English",
            dominantSessionLanguage: "Chinese",
            transcript: "Oh, oh",
            strongFrames: 17
        ))

        // Weak chunk flipping to pure English during an established Chinese session (<500ms strong) -> dropped!
        #expect(ASRDecodeGuard.shouldDropWeakChunkDecode(
            isWeak: true,
            stoppedByRepetition: false,
            detectedLanguage: "English",
            dominantSessionLanguage: "Chinese",
            transcript: "Thank you.",
            strongFrames: 10
        ))

        // Legitimate Chinese weak tail ("好的") -> preserved!
        #expect(!ASRDecodeGuard.shouldDropWeakChunkDecode(
            isWeak: true,
            stoppedByRepetition: false,
            detectedLanguage: "Chinese",
            dominantSessionLanguage: "Chinese",
            transcript: "好的",
            strongFrames: 6
        ))

        // Strong chunk -> never dropped by weak-chunk filter!
        #expect(!ASRDecodeGuard.shouldDropWeakChunkDecode(
            isWeak: false,
            stoppedByRepetition: true,
            detectedLanguage: "English",
            dominantSessionLanguage: "Chinese",
            transcript: "OK",
            strongFrames: 40
        ))
    }

    @Test func qwenHotwordExtractorCapsAtEightAndDropsCommonEnglishWords() {
        let glossary = [
            HotwordCandidate(term: "velora", replacement: "Velora", score: 8.0, reasons: ["manual"]),
            HotwordCandidate(term: "fl", replacement: "fly", score: 7.0, reasons: ["accepted_correction"]),
        ]
        let extracted = ScreenTermExtractor.extractForQwenASR(
            windowTitle: "Root cause Update — Qwen3-ASR MLX OpenAI",
            nearbyText: "Discuss deploy_prod sherpa-onnx ChatGPT Velora Summary Context Window",
            glossary: glossary,
            limit: 8
        )
        #expect(extracted.count <= 8)
        #expect(extracted.contains("Velora"))
        #expect(extracted.contains("Qwen3-ASR"))
        #expect(extracted.contains("MLX"))
        #expect(!extracted.contains("fly"))
        #expect(!extracted.contains("Root"))
        #expect(!extracted.contains("Update"))
        #expect(!extracted.contains("Summary"))
    }
}

private actor OrderRecorder {
    private(set) var values: [String] = []
    func append(_ value: String) {
        values.append(value)
    }
}

private final class CancellableStubPolisher: DraftPolisher, @unchecked Sendable {
    func polish(transcript: String, draft: [Int]?) async throws -> PolishResult {
        try await polish(transcript: transcript, draft: draft, context: PolishContext())
    }

    func polish(transcript: String, draft: [Int]?, context: PolishContext) async throws -> PolishResult {
        if transcript == "第一句" {
            // Simulate slow speculative work that yields on cancellation.
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try Task.checkCancellation()
        return PolishResult(text: "polished:\(transcript)", tokens: [1, 2, 3], stats: PolishStats())
    }
}
