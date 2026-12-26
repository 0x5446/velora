import Foundation
import Testing
@testable import Velora

struct SpeechSegmenterTests {
    /// Deterministic mock neural-style 32 ms (512-sample) binary classifier
    /// simulating `SileroVADClassifier` (`frameSamples = 512`, `sampleRate = 16_000`,
    /// `currentNoiseFloorRMS == nil`, `requiresKeyReleaseTransientGuard == false`).
    private final class MockNeural32msClassifier: VoiceActivityClassifier, @unchecked Sendable {
        let classifierName = "mock_silero_32ms"
        let frameSamples = 512
        let sampleRate = 16_000
        let speechThresholdRMS: Float
        /// Optional onset delay in frames (e.g. `1` mimics Silero's 1-frame
        /// `temp_start_` onset latency before `Detected()` turns true).
        let onsetDelayFrames: Int

        private(set) var receivedFrameCounts: [Int] = []
        private(set) var resetCount = 0
        private(set) var framesSinceReset = 0
        private var consecutiveLoudFrames = 0

        init(speechThresholdRMS: Float = 0.015, onsetDelayFrames: Int = 0) {
            self.speechThresholdRMS = speechThresholdRMS
            self.onsetDelayFrames = onsetDelayFrames
        }

        func classify(
            _ frame: [Float],
            inQuietInterval: Bool
        ) -> VoiceActivityFrameDecision {
            receivedFrameCounts.append(frame.count)
            framesSinceReset += 1
            let rms = Self.frameRMS(frame)
            let isLoud = rms >= speechThresholdRMS
            if isLoud {
                consecutiveLoudFrames += 1
            } else {
                consecutiveLoudFrames = 0
            }
            let isSpeech = isLoud && consecutiveLoudFrames > onsetDelayFrames
            return VoiceActivityFrameDecision(
                isStrongSpeech: isSpeech,
                isWeakAudible: isSpeech,
                isClickCandidate: false,
                rms: rms,
                noiseFloorRMS: nil,
                probability: isSpeech ? 0.92 : 0.04
            )
        }

        func reset() {
            resetCount += 1
            framesSinceReset = 0
            consecutiveLoudFrames = 0
        }
    }

    private func constantSamples(seconds: Double, amplitude: Float, sampleRate: Int = 16_000) -> [Float] {
        Array(repeating: amplitude, count: Int((seconds * Double(sampleRate)).rounded()))
    }

    @Test func mock32msPauseCutPreservesPreRollTailKeepAndOptionalNoiseFloor() {
        let classifier = MockNeural32msClassifier()
        let segmenter = SpeechSegmenter(classifier: classifier)

        #expect(classifier.currentNoiseFloorRMS == nil)
        #expect(classifier.requiresKeyReleaseTransientGuard == false)

        // 0.6s silence -> 1.2s speech -> 0.8s silence.
        _ = segmenter.acceptSegments(constantSamples(seconds: 0.6, amplitude: 0.001))
        var emitted = segmenter.acceptSegments(constantSamples(seconds: 1.2, amplitude: 0.05))
        #expect(emitted.isEmpty)
        emitted += segmenter.acceptSegments(constantSamples(seconds: 0.8, amplitude: 0.001))

        #expect(emitted.count == 1)
        let chunk = emitted[0]
        #expect(chunk.gateDecision == "pause_cut")
        #expect(chunk.strength == .strong)
        #expect(chunk.classifierName == "mock_silero_32ms")
        #expect(chunk.noiseFloorRMS == nil)
        #expect(chunk.samples.count >= 24_000)
        #expect(chunk.strongDurationMS >= 1_100)
        #expect(chunk.trailingNonSpeechMS >= 160 && chunk.trailingNonSpeechMS <= 256)
        #expect(chunk.rawTrailingNonSpeechMS >= 512)
        #expect(classifier.receivedFrameCounts.allSatisfy { $0 == 512 })
        #expect(segmenter.finishSegment()?.gateDecision == nil)
    }

    @Test func mock32msShortTailWordRightBeforeKeyReleaseSurvivesDefaultConfiguration() {
        // P0-3 regression: 160ms short tail word ("好"/"对"/"OK") spoken right before
        // key release with a 32ms neural VAD that has 1-frame (32ms) onset latency
        // MUST survive under DEFAULT SpeechSegmenter.Configuration (no manual override!).
        let classifier = MockNeural32msClassifier(onsetDelayFrames: 1)
        let segmenter = SpeechSegmenter(classifier: classifier)

        // 0.64s silence + 160ms (5 x 32ms) short word immediately followed by finish().
        // Frame 1 is absorbed by 1-frame onset latency; frames 2..5 (4 frames = 128ms >= 96ms) are speech!
        _ = segmenter.acceptSegments(constantSamples(seconds: 0.64, amplitude: 0.001))
        _ = segmenter.acceptSegments(constantSamples(seconds: 0.160, amplitude: 0.05))

        let tail = segmenter.finishSegment()
        #expect(tail != nil)
        #expect(tail?.gateDecision == "finish_short_weak")
        #expect(tail?.strength == .weak)
        #expect((tail?.strongFrames ?? 0) == 4)
        #expect((tail?.strongDurationMS ?? 0) == 128)
    }

    @Test func mock32msLongPauseCutEmitsShortPhraseAsWeak() {
        let classifier = MockNeural32msClassifier()
        let segmenter = SpeechSegmenter(classifier: classifier)

        _ = segmenter.acceptSegments(constantSamples(seconds: 0.4, amplitude: 0.001))
        // 224ms (7 x 32ms frames) short phrase (< 500ms hotword threshold) + 1.7s silence.
        var emitted = segmenter.acceptSegments(constantSamples(seconds: 0.224, amplitude: 0.05))
        emitted += segmenter.acceptSegments(constantSamples(seconds: 1.7, amplitude: 0.001))

        #expect(emitted.count == 1)
        #expect(emitted[0].gateDecision == "long_pause_cut")
        #expect(emitted[0].strength == .weak)
        #expect(emitted[0].strongDurationMS >= 192 && emitted[0].strongDurationMS <= 288)
        #expect(emitted[0].classifierName == "mock_silero_32ms")
        #expect(segmenter.finishSegment()?.gateDecision == nil)
    }

    @Test func mock32msMaxChunkSplitsNonstopSpeechWithChunkScopedStrongDuration() {
        let classifier = MockNeural32msClassifier()
        let segmenter = SpeechSegmenter(classifier: classifier)

        // 14.5s continuous speech with slight amplitude dip around 10.5s.
        var audio = constantSamples(seconds: 10.5, amplitude: 0.05)
        audio += constantSamples(seconds: 0.5, amplitude: 0.02)
        audio += constantSamples(seconds: 3.5, amplitude: 0.05)

        let mid = segmenter.acceptSegments(audio)
        #expect(mid.count == 1)
        #expect(mid[0].gateDecision == "max_chunk_strong")
        #expect(mid[0].strength == .strong)
        // P1-1: strongFrames & strongDurationMS MUST reflect only the emitted chunk
        // (`startIdx..<cutIdx`), never exceeding the emitted sample duration!
        let emittedDurationMS = (mid[0].samples.count * 1_000) / 16_000
        #expect(mid[0].strongDurationMS <= emittedDurationMS)

        let tail = segmenter.finishSegment()
        #expect(tail != nil)
        #expect(tail?.strength == .strong)
        let totalSamples = mid.reduce(0) { $0 + $1.samples.count } + (tail?.samples.count ?? 0)
        #expect(totalSamples >= Int(14.0 * 16_000))
    }

    @Test func finishRemainderHandlesHalfFrameZeroPadAndSubHalfFrameWithoutNoiseDistortion() {
        // 1. >= half-frame remainder (300 samples out of 512) IS zero-padded to 512 and classified.
        let neural = MockNeural32msClassifier()
        let neuralSeg = SpeechSegmenter(classifier: neural)
        _ = neuralSeg.acceptSegments(constantSamples(seconds: 0.32, amplitude: 0.001)) // 10 frames
        var tailSpeech = constantSamples(seconds: 0.128, amplitude: 0.05) // 4 frames
        tailSpeech.append(contentsOf: Array(repeating: Float(0.05), count: 300))
        _ = neuralSeg.acceptSegments(tailSpeech)

        let emitted = neuralSeg.finishSegment()
        #expect(emitted != nil)
        #expect(neural.receivedFrameCounts.count == 15)
        #expect(neural.receivedFrameCounts.allSatisfy { $0 == 512 })
        #expect((emitted?.samples.count ?? 0) % 512 == 300)

        // 2. < half-frame remainder (40 samples out of 320 = 2.5ms) on EnergyActivityClassifier
        //    skips classification (does NOT skew noiseFloorRMS) while preserving audio on emit!
        let energy = EnergyActivityClassifier(initialNoiseFloorRMS: 0.0050)
        let energySeg = SpeechSegmenter(classifier: energy)
        _ = energySeg.acceptSegments(constantSamples(seconds: 0.4, amplitude: 0.0050))
        let noiseBeforeTinyTail = energy.currentNoiseFloorRMS ?? 0
        // Pure ambient + 40 samples: must not drop noise floor or emit.
        _ = energySeg.acceptSegments(Array(repeating: Float(0.0050), count: 40))
        #expect(energySeg.finishSegment()?.gateDecision == nil)
        #expect(abs((energy.currentNoiseFloorRMS ?? 0) - noiseBeforeTinyTail) < 1e-5)

        // Preceded by real speech + 40 trailing samples: audio preserves exact +40 samples.
        let energy2 = EnergyActivityClassifier(initialNoiseFloorRMS: 0.0040)
        let energySeg2 = SpeechSegmenter(classifier: energy2)
        _ = energySeg2.acceptSegments(constantSamples(seconds: 0.4, amplitude: 0.030))
        _ = energySeg2.acceptSegments(Array(repeating: Float(0.030), count: 40))
        let emitted2 = energySeg2.finishSegment()
        #expect(emitted2 != nil)
        #expect((emitted2?.samples.count ?? 0) % 320 == 40)
    }

    @Test func mock32msStrengthGatingAndTrailingEchoWorkIdenticallyTo20msDSP() {
        let classifier = MockNeural32msClassifier()
        let segmenter = SpeechSegmenter(classifier: classifier)

        // 0.70s speech (>= 500ms strong threshold, 22 x 32ms frames) + 1.10s trailing silence.
        #expect(segmenter.acceptSegments(constantSamples(seconds: 0.70, amplitude: 0.05)).isEmpty)
        #expect(segmenter.acceptSegments(constantSamples(seconds: 1.10, amplitude: 0.001)).isEmpty)

        let tail = segmenter.finishSegment()
        #expect(tail != nil)
        #expect(tail?.strength == .strong)
        #expect((tail?.strongDurationMS ?? 0) >= 640)
        #expect((tail?.rawTrailingNonSpeechMS ?? 0) >= 800)

        let hotwords = ["飞书", "根因", "Slack", "Qwen3-ASR", "MLX"]
        let stripped = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
            "这个方案很清晰。 Qwen3-ASR, MLX.",
            hotwords: hotwords,
            trailingNonSpeechMS: tail?.rawTrailingNonSpeechMS ?? 0
        )
        #expect(stripped.strippedEcho == true)
        #expect(stripped.transcript == "这个方案很清晰。")

        // Frame-size-agnostic weak-chunk guard parity:
        #expect(!ASRDecodeGuard.shouldDropWeakChunkDecode(
            isWeak: true,
            stoppedByRepetition: false,
            detectedLanguage: "English",
            dominantSessionLanguage: "Chinese",
            transcript: "OK sure",
            strongDurationMS: 512
        ))
        #expect(ASRDecodeGuard.shouldDropWeakChunkDecode(
            isWeak: true,
            stoppedByRepetition: false,
            detectedLanguage: "English",
            dominantSessionLanguage: "Chinese",
            transcript: "Thank you.",
            strongDurationMS: 320
        ))
    }

    @Test func resetIsolatesBackToBackSessionsWhenReusingOneClassifier() {
        let sharedClassifier = MockNeural32msClassifier()
        let segmenter = SpeechSegmenter(classifier: sharedClassifier)

        _ = segmenter.acceptSegments(constantSamples(seconds: 0.8, amplitude: 0.05))
        #expect(sharedClassifier.framesSinceReset > 0)

        segmenter.reset()
        #expect(sharedClassifier.resetCount == 1)
        #expect(sharedClassifier.framesSinceReset == 0)

        let mid = segmenter.acceptSegments(constantSamples(seconds: 2.0, amplitude: 0.001))
        #expect(mid.isEmpty)
        #expect(segmenter.finishSegment()?.gateDecision == nil)
    }

    @Test func classifierLeaseRegistryPreventsCrossInstancePooledStateClobber() {
        // P0-2 regression: two distinct sessions sharing one pooled classifier.
        let registry = VoiceActivityClassifierLeaseRegistry()
        let pooled = MockNeural32msClassifier()
        let token1 = UUID()
        let token2 = UUID()

        registry.claim(pooled, token: token1)
        #expect(registry.isOwner(pooled, token: token1) == true)
        #expect(registry.isOwner(pooled, token: token2) == false)

        // Session 2 supersedes Session 1 on the same pooled classifier.
        registry.claim(pooled, token: token2)
        #expect(registry.isOwner(pooled, token: token1) == false)
        #expect(registry.isOwner(pooled, token: token2) == true)

        // Late release from Session 1 MUST NOT revoke Session 2's active lease.
        registry.release(pooled, token: token1)
        #expect(registry.isOwner(pooled, token: token2) == true)

        // Session 2 releasing cleans up cleanly.
        registry.release(pooled, token: token2)
        #expect(registry.isOwner(pooled, token: token2) == false)
    }

    @Test func asyncFinishGateResumesExactlyOnceUnderCancelledAsyncStreamInterleaving() async {
        // P0-1 regression: simulate buffered `.finish` inside an AsyncStream whose
        // consumer Task is cancelled before draining the buffered element.
        for _ in 0..<50 {
            let gate = AsyncFinishGate<String>()
            let (stream, continuation) = AsyncStream<Int>.makeStream()
            let worker = Task.detached {
                defer { gate.resume(returning: "") }
                for await value in stream {
                    if value == 1 {
                        try? await Task.sleep(nanoseconds: 200_000)
                    } else if value == 99 {
                        gate.resume(returning: "ok")
                        return
                    }
                }
            }
            continuation.yield(1)
            continuation.yield(99)
            continuation.finish()

            // Race cancel() against finish() waiting on `gate`.
            async let result: String = withCheckedContinuation { cont in
                gate.install(cont)
            }
            worker.cancel()
            gate.resume(returning: "")

            let resolved = await result
            #expect(resolved == "" || resolved == "ok")
            await worker.value
        }
    }
}
