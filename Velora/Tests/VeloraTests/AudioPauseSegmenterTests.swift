import Foundation
import Testing
@testable import Velora

struct AudioPauseSegmenterTests {
    private struct SeededRNG {
        var state: UInt64
        mutating func nextUniform() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let bits = UInt32(state >> 32)
            return max(1e-7, Float(bits) / Float(UInt32.max))
        }
        mutating func nextGaussian() -> Float {
            let u1 = nextUniform()
            let u2 = nextUniform()
            return sqrtf(-2.0 * logf(u1)) * cosf(2.0 * .pi * u2)
        }
    }

    private func tone(seconds: Double, rms: Float, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        let amplitude = rms * sqrtf(2)
        return (0..<count).map { i in
            amplitude * sinf(2 * .pi * 220 * Float(i) / Float(sampleRate))
        }
    }

    /// Realistic non-stationary room/office/cafe noise: Gaussian white noise
    /// modulated by a slow 0.5–1.3 Hz random-phase envelope (±25% RMS swing),
    /// matching real MacBook office measurements (0.0040–0.0064 RMS).
    private func nonStationaryNoise(seconds: Double, rms: Float, seed: UInt64 = 42, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        var rng = SeededRNG(state: seed)
        let phase1 = rng.nextUniform() * 2 * .pi
        let phase2 = rng.nextUniform() * 2 * .pi
        return (0..<count).map { i in
            let t = Float(i) / Float(sampleRate)
            let env = 1.0 + 0.16 * sinf(2 * .pi * 0.55 * t + phase1) + 0.09 * sinf(2 * .pi * 1.35 * t + phase2)
            return rng.nextGaussian() * rms * env
        }
    }

    /// 4Hz amplitude-modulated soft speech-like signal (simulating syllable rhythm).
    private func modulatedSoftSpeech(seconds: Double, minRMS: Float, maxRMS: Float, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        return (0..<count).map { i in
            let t = Float(i) / Float(sampleRate)
            let env = minRMS + (maxRMS - minRMS) * (0.5 + 0.5 * sinf(2 * .pi * 4.0 * t))
            return env * sqrtf(2) * sinf(2 * .pi * 240 * t)
        }
    }

    /// Impulsive keyboard click: 15ms quiet + 5ms exponential-decay spike.
    private func impulseClickFrame(peak: Float = 0.25, noiseRMS: Float = 0.004, seed: UInt64 = 99) -> [Float] {
        var rng = SeededRNG(state: seed)
        var frame = (0..<320).map { _ in rng.nextGaussian() * noiseRMS }
        for i in 240..<320 {
            let decay = expf(-Float(i - 240) / 10.0)
            frame[i] += peak * decay
        }
        return frame
    }

    @Test func softSecondSentenceAfterPauseIsNeverDropped() {
        var seg = AudioPauseSegmenter()
        // Sentence 1: normal volume (rms = 0.03) for 1.6s, then 0.7s room silence (rms = 0.0018).
        var chunks = seg.accept(tone(seconds: 1.6, rms: 0.030))
        chunks.append(contentsOf: seg.accept(tone(seconds: 0.7, rms: 0.0018)))
        #expect(chunks.count == 1)

        // Sentence 2: softer English voice (rms = 0.009, previously below 0.014 causing noise-floor runaway!).
        let moreChunks = seg.accept(tone(seconds: 3.0, rms: 0.009))
        let tail = seg.finish()
        let totalSentence2Samples = moreChunks.reduce(0) { $0 + $1.count } + (tail?.count ?? 0)
        // Must retain the full ~3.0s second sentence (>= 2.8s = 44_800 samples).
        #expect(totalSentence2Samples >= 44_800)
    }

    @Test func whisperTailBelowSpeechThresholdStillFlushesOnFinish() {
        var seg = AudioPauseSegmenter()
        // Quiet room reference (0.3s at 0.0018) followed by soft whisper (1.5s at 0.0045).
        _ = seg.accept(tone(seconds: 0.3, rms: 0.0018))
        let midChunks = seg.accept(tone(seconds: 1.5, rms: 0.0045))
        #expect(midChunks.isEmpty)
        let tail = seg.finish()
        #expect(tail != nil)
        #expect((tail?.count ?? 0) >= 20_000)
    }

    @Test func pureSilenceAfterPauseCutReturnsNilTail() {
        var seg = AudioPauseSegmenter()
        var chunks = seg.accept(tone(seconds: 1.5, rms: 0.025))
        chunks.append(contentsOf: seg.accept(tone(seconds: 0.9, rms: 0.0015)))
        #expect(chunks.count == 1)
        // Remaining 0.35s is pure room silence below minFinishPeakRMS.
        #expect(seg.finish()?.count == nil)
    }

    @Test func nonstopSpeechSplitsAtMaxChunkWithoutDroppingTail() {
        var seg = AudioPauseSegmenter()
        _ = seg.accept(nonStationaryNoise(seconds: 0.3, rms: 0.002, seed: 77))
        // 15s nonstop speech with natural 4Hz syllable modulation (0.002-0.014 RMS).
        let midChunks = seg.accept(modulatedSoftSpeech(seconds: 15.0, minRMS: 0.002, maxRMS: 0.014))
        #expect(midChunks.count == 1)
        let tail = seg.finish()
        #expect(tail != nil)
        let totalSamples = midChunks.reduce(0) { $0 + $1.count } + (tail?.count ?? 0)
        #expect(totalSamples >= Int(14.0 * 16_000))
    }

    @Test func nonStationaryOfficeAndCafeNoiseNeverEmitsFromStartOrOverFifteenSeconds() {
        // P0-4 + P1-A + P1-B: non-stationary Gaussian noise (±25% slow envelope) at
        // office (0.005), noisy office (0.008), and loud cafe (0.012) levels!
        for (idx, level) in [Float(0.005), Float(0.008), Float(0.012)].enumerated() {
            var shortSeg = AudioPauseSegmenter()
            let shortMid = shortSeg.acceptSegments(nonStationaryNoise(seconds: 3.0, rms: level, seed: UInt64(101 + idx)))
            #expect(shortMid.count == 0)
            #expect(shortSeg.finishSegment()?.gateDecision == nil)

            var longSeg = AudioPauseSegmenter()
            let longMid = longSeg.acceptSegments(nonStationaryNoise(seconds: 15.0, rms: level, seed: UInt64(201 + idx)))
            #expect(longMid.count == 0)
            #expect(longSeg.finishSegment()?.gateDecision == nil)
        }
    }

    @Test func officeNoisePlusSoftShortTailEmitsWeakChunk() {
        var seg = AudioPauseSegmenter()
        #expect(seg.acceptSegments(nonStationaryNoise(seconds: 3.0, rms: 0.0045, seed: 303)).isEmpty)
        // Soft 320ms trailing word (e.g. "好的" / "OK") at 0.0095 RMS + 100ms noise.
        _ = seg.acceptSegments(tone(seconds: 0.32, rms: 0.0095))
        _ = seg.acceptSegments(nonStationaryNoise(seconds: 0.10, rms: 0.0045, seed: 304))
        let tail = seg.finishSegment()
        #expect(tail != nil)
        #expect(tail?.strength == .weak)
    }

    @Test func impulseClickIsRejectedWhilePlosiveSpeechOnsetIsPreserved() {
        // 1. Isolated impulsive click inside non-stationary office noise -> rejected!
        var clickSeg = AudioPauseSegmenter()
        _ = clickSeg.acceptSegments(nonStationaryNoise(seconds: 2.0, rms: 0.0045, seed: 401))
        _ = clickSeg.acceptSegments(impulseClickFrame(peak: 0.25, noiseRMS: 0.0045))
        _ = clickSeg.acceptSegments(nonStationaryNoise(seconds: 0.4, rms: 0.0045, seed: 402))
        #expect(clickSeg.finishSegment()?.gateDecision == nil)

        // 2. Plosive onset (sharp consonant frame immediately followed by 260ms voiced vowel, e.g. "对吧"/"OK") -> preserved!
        var plosiveSeg = AudioPauseSegmenter()
        _ = plosiveSeg.acceptSegments(nonStationaryNoise(seconds: 2.0, rms: 0.0045, seed: 403))
        _ = plosiveSeg.acceptSegments(impulseClickFrame(peak: 0.18, noiseRMS: 0.0045))
        _ = plosiveSeg.acceptSegments(tone(seconds: 0.26, rms: 0.018))
        _ = plosiveSeg.acceptSegments(nonStationaryNoise(seconds: 0.12, rms: 0.0045, seed: 404))
        let tail = plosiveSeg.finishSegment()
        #expect(tail != nil)
        // 260ms (<500ms minHotwordStrongFrames) still flushes cleanly as `.weak` (no hotwords needed!).
        #expect(tail?.strength == .weak)
        #expect(tail?.gateDecision == "finish_short_weak")
    }

    @Test func shortPhraseFollowedByLongPauseIsNeverDroppedAndGetsWeakStrength() {
        // P0-1 + P0-B regression: speaker says "然后" (300ms) then pauses 11.8s thinking.
        var seg = AudioPauseSegmenter()
        _ = seg.acceptSegments(nonStationaryNoise(seconds: 0.5, rms: 0.003, seed: 501))
        var emitted = seg.acceptSegments(tone(seconds: 0.30, rms: 0.025))
        emitted.append(contentsOf: seg.acceptSegments(nonStationaryNoise(seconds: 11.8, rms: 0.003, seed: 502)))
        #expect(emitted.count == 1)
        #expect(emitted[0].gateDecision == "long_pause_cut")
        #expect(emitted[0].strength == .weak) // <500ms strong speech -> empty hotword context!
        #expect(seg.finishSegment()?.gateDecision == nil)
    }

    @Test func continuousSoftModulatedSpeechNeverSuffersNoiseFloorRunaway() {
        // Blocker 1 regression (RESTORED original 0.008-0.012 spec + normal 0.006-0.03 spec):
        // 1. Continuous 30s soft modulated speech (0.008-0.012 RMS — valleys stay ABOVE noise floor!)
        var softSeg = AudioPauseSegmenter()
        _ = softSeg.acceptSegments(nonStationaryNoise(seconds: 0.4, rms: 0.002, seed: 601))
        let softMid = softSeg.acceptSegments(modulatedSoftSpeech(seconds: 30.0, minRMS: 0.008, maxRMS: 0.012))
        let softTail = softSeg.finishSegment()
        #expect(softMid.count >= 2)
        let softTotal = softMid.reduce(0) { $0 + $1.samples.count } + (softTail?.samples.count ?? 0)
        #expect(softTotal >= Int(28.0 * 16_000))

        // 2. Normal-volume modulated speech (0.006-0.030 RMS) over 30s
        var normalSeg = AudioPauseSegmenter()
        _ = normalSeg.acceptSegments(nonStationaryNoise(seconds: 0.4, rms: 0.002, seed: 602))
        let normalMid = normalSeg.acceptSegments(modulatedSoftSpeech(seconds: 30.0, minRMS: 0.006, maxRMS: 0.030))
        let normalTail = normalSeg.finishSegment()
        #expect(normalMid.count >= 2)
        let normalTotal = normalMid.reduce(0) { $0 + $1.samples.count } + (normalTail?.samples.count ?? 0)
        #expect(normalTotal >= Int(28.0 * 16_000))
    }

    @Test func keyReleaseClickInTrailingWindowIsIgnored() {
        var seg = AudioPauseSegmenter()
        #expect(seg.acceptSegments(nonStationaryNoise(seconds: 3.0, rms: 0.0048, seed: 701)).isEmpty)
        _ = seg.acceptSegments(tone(seconds: 0.06, rms: 0.025))
        #expect(seg.finishSegment()?.gateDecision == nil)
    }

    @Test func trailingSilenceAfterFinalSentenceProducesNoStrongBumpChunkAndNilTail() {
        // P0-B regression: synthetic envelope matching A3039ECF 144.0s..154.1s with
        // non-stationary office noise (±25% variance).
        var seg = AudioPauseSegmenter(initialNoiseFloorRMS: 0.0042)
        var emitted: [AudioPauseSegmenter.EmittedChunk] = []
        emitted += seg.acceptSegments(tone(seconds: 1.4, rms: 0.016))
        emitted += seg.acceptSegments(nonStationaryNoise(seconds: 2.8, rms: 0.0045, seed: 801))
        emitted += seg.acceptSegments(tone(seconds: 0.16, rms: 0.018))
        emitted += seg.acceptSegments(nonStationaryNoise(seconds: 3.6, rms: 0.0045, seed: 802))
        emitted += seg.acceptSegments(tone(seconds: 0.10, rms: 0.010))
        emitted += seg.acceptSegments(nonStationaryNoise(seconds: 2.0, rms: 0.0048, seed: 803))
        let tail = seg.finishSegment()

        // First chunk is the real 1.4s speech cut via pause_cut (strong).
        #expect(emitted.first?.gateDecision == "pause_cut")
        #expect(emitted.first?.strength == .strong)
        // Any secondary chunk from the 160ms bump MUST be `.weak` (empty hotword context!).
        for extra in emitted.dropFirst() {
            #expect(extra.strength == .weak)
        }
        #expect(tail?.gateDecision == nil)
    }

    @Test func finishSegmentRawTrailingNonSpeechDrivesTrailingEchoStripEndToEnd() {
        // P0-A end-to-end test: real `finishSegment()` output feeds `rawTrailingNonSpeechMS`
        // directly into `ASRDecodeGuard.stripTrailingHotwordPromptEcho` (no hand-filled numbers!).
        var seg = AudioPauseSegmenter(initialNoiseFloorRMS: 0.0040)
        // 0.7s speech + 1.1s trailing non-stationary noise before key release (shorter than 1.5s long_pause_cut).
        let mid = seg.acceptSegments(tone(seconds: 0.70, rms: 0.020))
        let mid2 = seg.acceptSegments(nonStationaryNoise(seconds: 1.10, rms: 0.0042, seed: 901))
        #expect(mid.isEmpty && mid2.isEmpty)
        let tail = seg.finishSegment()
        #expect(tail != nil)
        #expect(tail?.strength == .strong)
        #expect((tail?.rawTrailingNonSpeechMS ?? 0) >= 800)

        let hotwords = ["飞书", "根因", "Slack", "Qwen3-ASR", "MLX"]
        let stripped = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "怎么给用户带来很明确的价值？ Qwen3-ASR, MLX.",
            hotwords: hotwords,
            trailingNonSpeechMS: tail?.rawTrailingNonSpeechMS ?? 0
        )
        #expect(stripped.strippedEcho == true)
        #expect(stripped.transcript == "怎么给用户带来很明确的价值？")
    }
}
