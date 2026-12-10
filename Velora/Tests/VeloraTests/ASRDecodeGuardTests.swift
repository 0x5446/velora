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

        let plain = ASRDecodeGuard.stripLanguageHeader(from: "普通句子")
        #expect(plain.rawLanguage == nil)
        #expect(plain.transcript == "普通句子")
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
