#if os(macOS)
import Foundation
import Testing
@testable import Velora
@testable import VeloraSherpaVAD

struct SileroVADClassifierTests {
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

    private func nonStationaryOfficeNoise(seconds: Double, rms: Float, seed: UInt64) -> [Float] {
        let count = Int((seconds * 16_000).rounded())
        var rng = SeededRNG(state: seed)
        return (0..<count).map { i in
            let t = Float(i) / 16_000.0
            let env = 1.0 + 0.2 * sinf(2 * .pi * 0.7 * t)
            return rng.nextGaussian() * rms * env
        }
    }

    private func impulseClickFrame512(peak: Float = 0.30, noiseRMS: Float = 0.004, seed: UInt64 = 77) -> [Float] {
        var rng = SeededRNG(state: seed)
        var frame = (0..<512).map { _ in rng.nextGaussian() * noiseRMS }
        for i in 300..<380 {
            frame[i] += peak * expf(-Float(i - 300) / 10.0)
        }
        return frame
    }

    @Test func bundledModelLoadsCleanlyVerifiesSHA256AndRejectsSilenceNoiseAndClicks() throws {
        // Real-model CI smoke test: loads bundled official Silero VAD v6.3 ONNX
        // via sherpa-onnx 2.0.1 without crashing (verifies `is_v5_` compatibility),
        // checks protocol properties, and runs 1s silence + 2s office noise + clicks.
        let config = try SileroVADClassifier.Configuration.bundled()
        let classifier = try SileroVADClassifier(configuration: config)

        #expect(classifier.classifierName == "silero_v6")
        #expect(classifier.frameSamples == 512)
        #expect(classifier.sampleRate == 16_000)
        #expect(classifier.currentNoiseFloorRMS == nil)
        #expect(classifier.requiresKeyReleaseTransientGuard == false)

        // 1. 1.0s pure silence (32 x 512 frames) -> 0 speech detections.
        let silentFrame = [Float](repeating: 0, count: 512)
        var silentDetections = 0
        for _ in 0..<32 {
            let d = classifier.classify(silentFrame, inQuietInterval: true)
            if d.isStrongSpeech || d.isWeakAudible { silentDetections += 1 }
            #expect(d.isClickCandidate == false)
            #expect(d.noiseFloorRMS == nil)
        }
        #expect(silentDetections == 0)

        // 2. 2.0s non-stationary office noise (0.006 RMS) inside SpeechSegmenter -> 0 chunks, nil tail.
        let segmenter = SpeechSegmenter(classifier: classifier)
        let noiseChunks = segmenter.acceptSegments(nonStationaryOfficeNoise(seconds: 2.0, rms: 0.006, seed: 42))
        #expect(noiseChunks.isEmpty)
        #expect(segmenter.finishSegment()?.gateDecision == nil)

        // 3. Reset & feed impulsive keyboard clicks -> 0 chunks, nil tail.
        segmenter.reset()
        var clickStream = nonStationaryOfficeNoise(seconds: 0.5, rms: 0.004, seed: 43)
        clickStream += impulseClickFrame512(peak: 0.30, noiseRMS: 0.004, seed: 44)
        clickStream += nonStationaryOfficeNoise(seconds: 0.5, rms: 0.004, seed: 45)
        #expect(segmenter.acceptSegments(clickStream).isEmpty)
        #expect(segmenter.finishSegment()?.gateDecision == nil)
    }

    @Test func tamperedModelThrowsChecksumMismatchWithoutCrashingProcess() throws {
        // Verifies our SHA-256 guard rejects corrupted files BEFORE calling
        // SherpaOnnxCreateVoiceActivityDetector (which would call SHERPA_ONNX_EXIT(-1)).
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-silero-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let corruptURL = tmpDir.appendingPathComponent("corrupt_silero.onnx")
        try Data("not-a-valid-onnx-model".utf8).write(to: corruptURL)

        let badConfig = SileroVADClassifier.Configuration(
            modelURL: corruptURL,
            expectedSHA256: SileroVADClassifier.bundledModelSHA256
        )
        #expect(throws: SileroVADClassifier.SileroVADError.self) {
            _ = try SileroVADClassifier(configuration: badConfig)
        }

        // Verify explicit fallback tags telemetry as "dsp_fallback" (never silently "dsp_energy").
        let (fallback, reason) = SileroVADClassifier.makeDefaultOrFallback(configuration: badConfig)
        #expect(fallback.classifierName == "dsp_fallback")
        #expect(reason != nil)
        #expect(fallback.currentNoiseFloorRMS != nil)
    }

    /// Deterministic synthetic formant-rich voiced speech-like signal (F0 pitch
    /// glide 135-175 Hz shaped by vowel formants F1/F2/F3 + 4.5 Hz syllable
    /// envelope) so CI verifies positive speech detection without shipping any
    /// private user audio.
    private func syntheticVoicedSpeech(seconds: Double, amplitude: Float = 0.25) -> [Float] {
        let sr: Double = 16_000
        let count = Int((seconds * sr).rounded())
        var out = [Float](repeating: 0, count: count)
        var phase: Double = 0
        for i in 0..<count {
            let t = Double(i) / sr
            let f0 = 145.0 + 25.0 * sin(2.0 * .pi * 1.4 * t)
            phase += 2.0 * .pi * f0 / sr
            // Sum harmonics weighted by three vowel formant peaks (F1=650, F2=1250, F3=2550 Hz).
            let f1 = 650.0 + 180.0 * sin(2.0 * .pi * 2.1 * t)
            let f2 = 1250.0 + 350.0 * cos(2.0 * .pi * 1.7 * t)
            let f3 = 2550.0
            var sample: Double = 0
            for k in 1...18 {
                let fk = Double(k) * f0
                let w1 = exp(-pow((fk - f1) / 140.0, 2.0))
                let w2 = 0.7 * exp(-pow((fk - f2) / 220.0, 2.0))
                let w3 = 0.35 * exp(-pow((fk - f3) / 300.0, 2.0))
                let weight = (w1 + w2 + w3) / pow(Double(k), 0.35)
                sample += weight * sin(Double(k) * phase)
            }
            let syllable = max(0.0, sin(2.0 * .pi * 4.2 * t))
            let env = 0.25 + 0.75 * pow(syllable, 0.7)
            out[i] = Float(sample * env)
        }
        // Normalize peak to `amplitude`.
        let peak = out.reduce(Float(0)) { max($0, abs($1)) }
        if peak > 1e-6 {
            let scale = amplitude / peak
            for i in 0..<count { out[i] *= scale }
        }
        return out
    }

    @Test func bundledModelDetectsVoicedSpeechAndEmitsChunkThroughSpeechSegmenter() throws {
        let config = try SileroVADClassifier.Configuration.bundled()
        let classifier = try SileroVADClassifier(configuration: config)
        let segmenter = SpeechSegmenter(classifier: classifier)

        var stream = nonStationaryOfficeNoise(seconds: 0.4, rms: 0.003, seed: 51)
        stream += syntheticVoicedSpeech(seconds: 1.5, amplitude: 0.28)
        stream += nonStationaryOfficeNoise(seconds: 0.9, rms: 0.003, seed: 52)

        let chunks = segmenter.acceptSegments(stream)
        let tail = segmenter.finishSegment()
        let totalEmitted = chunks.count + (tail == nil ? 0 : 1)
        #expect(totalEmitted >= 1)
        if let first = chunks.first ?? tail {
            #expect(first.classifierName == "silero_v6")
            #expect(first.noiseFloorRMS == nil)
            #expect(first.strongFrames >= 10)
            #expect(first.strongDurationMS >= 320)
        }
    }

    @Test func resetImmediatelyClearsSpeechStateAndRePrimesCausalContext() throws {
        let config = try SileroVADClassifier.Configuration.bundled()
        let classifier = try SileroVADClassifier(configuration: config)

        // Drive Silero into active speech detection (`isStrongSpeech == true`).
        let voiced = syntheticVoicedSpeech(seconds: 0.8, amplitude: 0.30)
        var detectedSpeech = false
        var offset = 0
        while offset + 512 <= voiced.count {
            let frame = Array(voiced[offset..<(offset + 512)])
            offset += 512
            if classifier.classify(frame, inQuietInterval: false).isStrongSpeech {
                detectedSpeech = true
            }
        }
        #expect(detectedSpeech == true)

        // Reset MUST clear RNN state + triggered flag + re-prime 64-sample context.
        classifier.reset()
        let silentFrame = [Float](repeating: 0, count: 512)
        let afterReset = classifier.classify(silentFrame, inQuietInterval: true)
        #expect(afterReset.isStrongSpeech == false)
        #expect(afterReset.isWeakAudible == false)
    }

    @Test func shortTailVoicedWordSurvivesDefaultConfigWith64SamplePriming() throws {
        // Verifies 64-sample causal priming + requiresKeyReleaseTransientGuard == false
        // lets a ~220ms short tail right before key release pass default SpeechSegmenter.
        let config = try SileroVADClassifier.Configuration.bundled()
        let classifier = try SileroVADClassifier(configuration: config)
        let segmenter = SpeechSegmenter(classifier: classifier)

        var stream = nonStationaryOfficeNoise(seconds: 0.5, rms: 0.003, seed: 61)
        stream += syntheticVoicedSpeech(seconds: 0.24, amplitude: 0.30)
        _ = segmenter.acceptSegments(stream)

        let tail = segmenter.finishSegment()
        #expect(tail != nil)
        #expect(tail?.classifierName == "silero_v6")
        #expect((tail?.strongFrames ?? 0) >= 3)
    }

    @Test func invalidThresholdAndNonFiniteConfigThrowBeforeTouchingNativeORT() throws {
        let bundled = try SileroVADClassifier.Configuration.bundled()
        var zeroThresh = bundled
        zeroThresh.threshold = 0.0
        #expect(throws: SileroVADClassifier.SileroVADError.self) {
            _ = try SileroVADClassifier(configuration: zeroThresh)
        }
        var overThresh = bundled
        overThresh.threshold = 1.0
        #expect(throws: SileroVADClassifier.SileroVADError.self) {
            _ = try SileroVADClassifier(configuration: overThresh)
        }
        var infBuffer = bundled
        infBuffer.bufferSizeInSeconds = .infinity
        #expect(throws: SileroVADClassifier.SileroVADError.self) {
            _ = try SileroVADClassifier(configuration: infBuffer)
        }
        var nanThresh = bundled
        nanThresh.threshold = .nan
        #expect(throws: SileroVADClassifier.SileroVADError.self) {
            _ = try SileroVADClassifier(configuration: nanThresh)
        }
    }
}
#endif
