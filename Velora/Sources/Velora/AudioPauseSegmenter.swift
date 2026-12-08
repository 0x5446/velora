import Foundation

/// Lightweight, deterministic, **lossless** energy/RMS pause segmenter for
/// 16 kHz mono Float32 audio streams. Cuts speech into sentence-sized chunks at
/// natural pauses so an offline/non-streaming ASR model (like `Qwen3-ASR`) can
/// operate in a clean pseudo-streaming mode and drive speculative rolling polish
/// during speech.
///
/// Key invariant: unlike a VAD that discards low-energy frames, this segmenter
/// buffers ALL un-emitted audio between cuts so softer speech or English tails
/// can NEVER be silently dropped. Energy thresholds only choose *where* to cut
/// (and skip pure dead silence after a completed pause cut).
public struct AudioPauseSegmenter: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var sampleRate: Int = 16_000
        /// Analysis frame duration in milliseconds (default 20 ms = 320 samples).
        public var frameMS: Int = 20
        /// Audio retained before speech onset so initial consonants are never clipped.
        public var preRollMS: Int = 240
        /// Minimum active speech inside a segment before a pause can trigger a cut.
        public var minSpeechMS: Int = 1_000
        /// Trailing silence required to emit a pause-bounded chunk (550 ms avoids
        /// splitting mid-clause breaths like "align with [pause] product manager").
        public var pauseSilenceMS: Int = 550
        /// Trailing silence kept at the end of an emitted chunk for clean decoder framing.
        public var tailKeepMS: Int = 200
        /// Safety cap: if the speaker talks nonstop without a pause, cut at the
        /// quietest dip in the trailing window so chunks stay bounded and rolling
        /// polish still fires during long monologues.
        public var maxChunkMS: Int = 12_000
        /// Trailing window searched for the quietest frame on a max-chunk cut.
        public var maxChunkSearchWindowMS: Int = 2_000
        /// Minimum RMS floor to treat a frame as active speech (calibrated for
        /// real MacBook mics where room silence is ~0.0018 and soft speech is 0.006-0.015).
        public var minSpeechRMS: Float = 0.006
        /// Multiplier over adaptive background noise RMS.
        public var noiseMultiplier: Float = 2.4
        /// Hard upper bound on `noiseFloorRMS` so softer speech can NEVER pull the
        /// adaptive threshold upward into a self-deafening runaway loop.
        public var maxNoiseFloorRMS: Float = 0.005
        /// Minimum peak frame RMS required in the remaining tail on `finish()` so
        /// genuine dead silence after an already-emitted pause cut stays 0 ms, while
        /// even very soft spoken tails are ALWAYS flushed to ASR.
        public var minFinishPeakRMS: Float = 0.0035

        public init() {}

        public var frameSamples: Int { max(1, sampleRate * frameMS / 1_000) }
        public var preRollFrames: Int { max(1, preRollMS / frameMS) }
        public var minSpeechFrames: Int { max(1, minSpeechMS / frameMS) }
        public var pauseSilenceFrames: Int { max(1, pauseSilenceMS / frameMS) }
        public var tailKeepFrames: Int { max(0, tailKeepMS / frameMS) }
        public var maxChunkFrames: Int { max(minSpeechFrames + 1, maxChunkMS / frameMS) }
        public var maxChunkSearchFrames: Int { max(1, maxChunkSearchWindowMS / frameMS) }
    }

    public let configuration: Configuration

    private var pendingSamples: [Float] = []
    /// Continuous, lossless buffer of all frames since the last cut (except pure
    /// excess leading silence trimmed before the first active/audible frame).
    private var bufferedFrames: [[Float]] = []
    private var bufferedFrameRMS: [Float] = []
    private var hasSeenSpeech = false
    private var firstAudibleFrameIndex: Int?
    private var speechFramesInSegment = 0
    private var trailingSilenceFrames = 0
    private var noiseFloorRMS: Float = 0.0022

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Feeds arbitrary-length 16 kHz mono samples and returns zero or more
    /// completed sentence chunks ready for ASR.
    public mutating func accept(_ samples: [Float]) -> [[Float]] {
        guard !samples.isEmpty else { return [] }
        pendingSamples.append(contentsOf: samples)
        let frameSize = configuration.frameSamples
        var emitted: [[Float]] = []
        var offset = 0
        while pendingSamples.count - offset >= frameSize {
            let frame = Array(pendingSamples[offset..<(offset + frameSize)])
            offset += frameSize
            if let chunk = processFrame(frame) {
                emitted.append(chunk)
            }
        }
        if offset > 0 {
            pendingSamples.removeFirst(offset)
        }
        return emitted
    }

    /// Flushes any remaining audible tail on key release. Returns `nil` ONLY when
    /// the un-emitted buffer contains pure silence (peak frame RMS < `minFinishPeakRMS`).
    public mutating func finish() -> [Float]? {
        if !pendingSamples.isEmpty {
            let rms = Self.rms(of: pendingSamples)
            bufferedFrames.append(pendingSamples)
            bufferedFrameRMS.append(rms)
            if rms >= configuration.minFinishPeakRMS && firstAudibleFrameIndex == nil {
                firstAudibleFrameIndex = bufferedFrames.count - 1
            }
            if rms >= speechThreshold {
                hasSeenSpeech = true
                speechFramesInSegment += 1
                trailingSilenceFrames = 0
            } else {
                trailingSilenceFrames += 1
            }
        }
        pendingSamples.removeAll(keepingCapacity: false)

        guard !bufferedFrames.isEmpty else {
            resetSegment()
            return nil
        }

        let peakRMS = bufferedFrameRMS.max() ?? 0
        guard hasSeenSpeech || peakRMS >= configuration.minFinishPeakRMS else {
            resetSegment()
            return nil
        }

        // Trim only pure leading silence beyond `preRollFrames` and excess trailing silence
        // beyond `tailKeepFrames` — never drop any frame above `minFinishPeakRMS`.
        let startIdx: Int
        if let firstAudible = firstAudibleFrameIndex {
            startIdx = max(0, firstAudible - configuration.preRollFrames)
        } else {
            startIdx = 0
        }
        let lastAudible = bufferedFrameRMS.lastIndex { $0 >= configuration.minFinishPeakRMS }
            ?? (bufferedFrames.count - 1)
        let endIdx = min(bufferedFrames.count, lastAudible + 1 + configuration.tailKeepFrames)
        guard endIdx > startIdx else {
            resetSegment()
            return nil
        }

        let chunk = flatten(bufferedFrames[startIdx..<endIdx])
        resetSegment()
        return chunk.isEmpty ? nil : chunk
    }

    private var speechThreshold: Float {
        let cappedNoise = min(noiseFloorRMS, configuration.maxNoiseFloorRMS)
        return max(configuration.minSpeechRMS, cappedNoise * configuration.noiseMultiplier)
    }

    private mutating func processFrame(_ frame: [Float]) -> [Float]? {
        let rms = Self.rms(of: frame)
        let isSpeechFrame = rms >= speechThreshold
        let isAudibleFrame = rms >= configuration.minFinishPeakRMS

        // Only update the background noise estimate on clearly quiet frames,
        // and clamp it strictly below `maxNoiseFloorRMS` so speech can NEVER
        // poison the threshold.
        if rms < configuration.minSpeechRMS * 1.25 {
            let clamped = min(rms, configuration.maxNoiseFloorRMS)
            let alpha: Float = clamped < noiseFloorRMS ? 0.08 : 0.03
            noiseFloorRMS = min(
                configuration.maxNoiseFloorRMS,
                noiseFloorRMS * (1 - alpha) + clamped * alpha
            )
        }

        bufferedFrames.append(frame)
        bufferedFrameRMS.append(rms)

        if isAudibleFrame && firstAudibleFrameIndex == nil {
            firstAudibleFrameIndex = bufferedFrames.count - 1
        }

        if isSpeechFrame {
            hasSeenSpeech = true
            speechFramesInSegment += 1
            trailingSilenceFrames = 0
        } else if hasSeenSpeech {
            trailingSilenceFrames += 1
        } else if firstAudibleFrameIndex == nil {
            // Pure leading silence before any audible audio: keep only `preRollFrames`
            // so silence-only pauses never bloat memory or trigger maxChunk cuts.
            let excess = bufferedFrames.count - configuration.preRollFrames
            if excess > 0 {
                bufferedFrames.removeFirst(excess)
                bufferedFrameRMS.removeFirst(excess)
            }
            return nil
        }

        // 1. Natural pause cut: enough active speech accumulated + trailing pause reached.
        if hasSeenSpeech,
           speechFramesInSegment >= configuration.minSpeechFrames,
           trailingSilenceFrames >= configuration.pauseSilenceFrames {
            let startIdx: Int
            if let firstAudible = firstAudibleFrameIndex {
                startIdx = max(0, firstAudible - configuration.preRollFrames)
            } else {
                startIdx = 0
            }
            let trimmable = max(0, trailingSilenceFrames - configuration.tailKeepFrames)
            let keepEnd = max(startIdx + 1, bufferedFrames.count - trimmable)
            let chunk = flatten(bufferedFrames[startIdx..<keepEnd])
            // Seed next buffer with the trailing silence frames as pre-roll.
            let nextPreRollStart = max(0, bufferedFrames.count - configuration.preRollFrames)
            let nextPreRoll = Array(bufferedFrames[nextPreRollStart...])
            let nextPreRollRMS = Array(bufferedFrameRMS[nextPreRollStart...])
            resetSegment()
            bufferedFrames = nextPreRoll
            bufferedFrameRMS = nextPreRollRMS
            return chunk
        }

        // 2. Nonstop-speech (or long whisper) safety cut: split at the lowest-energy
        //    frame in the trailing window while preserving every remainder frame.
        if bufferedFrames.count >= configuration.maxChunkFrames {
            let startIdx: Int
            if let firstAudible = firstAudibleFrameIndex {
                startIdx = max(0, firstAudible - configuration.preRollFrames)
            } else {
                startIdx = 0
            }
            let searchStart = max(
                startIdx + configuration.minSpeechFrames,
                bufferedFrames.count - configuration.maxChunkSearchFrames
            )
            let clampedSearchStart = min(searchStart, max(startIdx + 1, bufferedFrames.count - 1))
            var bestIdx = bufferedFrames.count - 1
            var bestRMS = Float.greatestFiniteMagnitude
            for idx in clampedSearchStart..<bufferedFrames.count {
                if bufferedFrameRMS[idx] < bestRMS {
                    bestRMS = bufferedFrameRMS[idx]
                    bestIdx = idx
                }
            }
            let cutIdx = max(startIdx + 1, min(bestIdx + 1, bufferedFrames.count))
            let chunk = flatten(bufferedFrames[startIdx..<cutIdx])
            let remainderFrames = Array(bufferedFrames[cutIdx...])
            let remainderRMS = Array(bufferedFrameRMS[cutIdx...])
            resetSegment()
            if !remainderFrames.isEmpty {
                bufferedFrames = remainderFrames
                bufferedFrameRMS = remainderRMS
                firstAudibleFrameIndex = remainderRMS.firstIndex { $0 >= configuration.minFinishPeakRMS }
                speechFramesInSegment = remainderRMS.filter { $0 >= speechThreshold }.count
                hasSeenSpeech = speechFramesInSegment > 0
                if hasSeenSpeech, let lastSpeech = remainderRMS.lastIndex(where: { $0 >= speechThreshold }) {
                    trailingSilenceFrames = remainderRMS.count - 1 - lastSpeech
                }
            }
            return chunk
        }

        return nil
    }

    private mutating func resetSegment() {
        bufferedFrames.removeAll(keepingCapacity: true)
        bufferedFrameRMS.removeAll(keepingCapacity: true)
        hasSeenSpeech = false
        firstAudibleFrameIndex = nil
        speechFramesInSegment = 0
        trailingSilenceFrames = 0
    }

    private func flatten(_ frames: ArraySlice<[Float]>) -> [Float] {
        var total = 0
        for f in frames { total += f.count }
        var out: [Float] = []
        out.reserveCapacity(total)
        for f in frames { out.append(contentsOf: f) }
        return out
    }

    private static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        for s in samples { sumSq += s * s }
        return sqrtf(sumSq / Float(samples.count))
    }
}
