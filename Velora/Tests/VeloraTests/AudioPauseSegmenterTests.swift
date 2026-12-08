import Foundation
import Testing
@testable import Velora

struct AudioPauseSegmenterTests {
    private func tone(seconds: Double, rms: Float, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        let amplitude = rms * sqrtf(2)
        return (0..<count).map { i in
            amplitude * sinf(2 * .pi * 220 * Float(i) / Float(sampleRate))
        }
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
        // Very quiet speech (rms = 0.0045, above minFinishPeakRMS 0.0035, below minSpeechRMS 0.006).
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
        #expect(seg.finish() == nil)
    }

    @Test func nonstopSpeechSplitsAtMaxChunkWithoutDroppingTail() {
        var seg = AudioPauseSegmenter()
        let midChunks = seg.accept(tone(seconds: 15.0, rms: 0.008))
        #expect(midChunks.count == 1)
        let tail = seg.finish()
        #expect(tail != nil)
        let totalSamples = midChunks.reduce(0) { $0 + $1.count } + (tail?.count ?? 0)
        #expect(totalSamples >= Int(14.5 * 16_000))
    }
}
