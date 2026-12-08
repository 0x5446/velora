import Foundation

/// Lightweight, deterministic energy/RMS pause segmenter for 16 kHz mono Float32
/// audio streams. Cuts speech into sentence-sized chunks at natural pauses so an
/// offline/non-streaming ASR model (like `Qwen3-ASR`) can operate in a clean
/// pseudo-streaming mode and drive speculative rolling polish during speech.
public struct AudioPauseSegmenter: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var sampleRate: Int = 16_000
        /// Analysis frame duration in milliseconds (default 20 ms = 320 samples).
        public var frameMS: Int = 20
        /// Audio retained before speech onset so initial consonants are never clipped.
        public var preRollMS: Int = 240
        /// Minimum active speech inside a segment before a pause can trigger a cut.
        public var minSpeechMS: Int = 900
        /// Trailing silence required to emit a pause-bounded chunk.
        public var pauseSilenceMS: Int = 450
        /// Trailing silence kept at the end of an emitted chunk for clean decoder framing.
        public var tailKeepMS: Int = 160
        /// Safety cap: if the speaker talks nonstop without a pause, cut at the
        /// quietest dip in the trailing window so chunks stay bounded and rolling
        /// polish still fires during long monologues.
        public var maxChunkMS: Int = 12_000
        /// Trailing window searched for the quietest frame on a max-chunk cut.
        public var maxChunkSearchWindowMS: Int = 2_000
        /// Minimum RMS floor to treat a frame as speech.
        public var minSpeechRMS: Float = 0.014
        /// Multiplier over adaptive background noise RMS.
        public var noiseMultiplier: Float = 2.8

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
    private var preRollFrames: [[Float]] = []
    private var activeFrames: [[Float]] = []
    private var activeFrameRMS: [Float] = []
    private var inSpeech = false
    private var speechFramesInSegment = 0
    private var trailingSilenceFrames = 0
    private var noiseFloorRMS: Float = 0.005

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

    /// Flushes any remaining spoken tail on key release. Returns `nil` when only
    /// silence followed the last emitted chunk.
    public mutating func finish() -> [Float]? {
        if !pendingSamples.isEmpty && inSpeech {
            let rms = Self.rms(of: pendingSamples)
            activeFrames.append(pendingSamples)
            activeFrameRMS.append(rms)
            if rms >= speechThreshold {
                speechFramesInSegment += 1
            }
        }
        pendingSamples.removeAll(keepingCapacity: false)

        guard inSpeech, speechFramesInSegment >= 4 else {
            resetSegment()
            return nil
        }

        // Trim excessive trailing silence while preserving `tailKeepFrames`.
        let trimmableSilence = max(0, trailingSilenceFrames - configuration.tailKeepFrames)
        let keepCount = max(1, activeFrames.count - trimmableSilence)
        let chunk = flatten(activeFrames[..<keepCount])
        resetSegment()
        return chunk.isEmpty ? nil : chunk
    }

    private var speechThreshold: Float {
        max(configuration.minSpeechRMS, noiseFloorRMS * configuration.noiseMultiplier)
    }

    private mutating func processFrame(_ frame: [Float]) -> [Float]? {
        let rms = Self.rms(of: frame)
        let isSpeechFrame = rms >= speechThreshold

        if !inSpeech {
            if isSpeechFrame {
                inSpeech = true
                activeFrames = preRollFrames
                activeFrameRMS = preRollFrames.map(Self.rms(of:))
                preRollFrames.removeAll(keepingCapacity: true)
                activeFrames.append(frame)
                activeFrameRMS.append(rms)
                speechFramesInSegment = 1
                trailingSilenceFrames = 0
            } else {
                // Smoothly adapt background noise floor during silence.
                noiseFloorRMS = noiseFloorRMS * 0.94 + min(rms, 0.03) * 0.06
                preRollFrames.append(frame)
                if preRollFrames.count > configuration.preRollFrames {
                    preRollFrames.removeFirst(preRollFrames.count - configuration.preRollFrames)
                }
            }
            return nil
        }

        activeFrames.append(frame)
        activeFrameRMS.append(rms)
        if isSpeechFrame {
            speechFramesInSegment += 1
            trailingSilenceFrames = 0
        } else {
            trailingSilenceFrames += 1
            // Gently update noise floor on clearly quiet frames.
            if rms < noiseFloorRMS * 1.5 {
                noiseFloorRMS = noiseFloorRMS * 0.97 + rms * 0.03
            }
        }

        // Natural pause cut: enough speech accumulated + trailing pause reached.
        if speechFramesInSegment >= configuration.minSpeechFrames,
           trailingSilenceFrames >= configuration.pauseSilenceFrames {
            let trimmable = max(0, trailingSilenceFrames - configuration.tailKeepFrames)
            let keepCount = max(1, activeFrames.count - trimmable)
            let chunk = flatten(activeFrames[..<keepCount])
            // Seed next pre-roll with the trailing silence frames we just saw.
            let nextPreRollStart = max(0, activeFrames.count - configuration.preRollFrames)
            let nextPreRoll = Array(activeFrames[nextPreRollStart...])
            resetSegment()
            preRollFrames = nextPreRoll
            return chunk
        }

        // Nonstop-speech safety cut: split at the lowest-energy frame in the trailing window.
        if activeFrames.count >= configuration.maxChunkFrames {
            let searchStart = max(configuration.minSpeechFrames, activeFrames.count - configuration.maxChunkSearchFrames)
            var bestIdx = activeFrames.count - 1
            var bestRMS = Float.greatestFiniteMagnitude
            for idx in searchStart..<activeFrames.count {
                if activeFrameRMS[idx] < bestRMS {
                    bestRMS = activeFrameRMS[idx]
                    bestIdx = idx
                }
            }
            let cutIdx = max(1, min(bestIdx + 1, activeFrames.count))
            let chunk = flatten(activeFrames[..<cutIdx])
            let remainderFrames = Array(activeFrames[cutIdx...])
            let remainderRMS = Array(activeFrameRMS[cutIdx...])
            if remainderFrames.isEmpty {
                resetSegment()
            } else {
                activeFrames = remainderFrames
                activeFrameRMS = remainderRMS
                speechFramesInSegment = remainderRMS.filter { $0 >= speechThreshold }.count
                trailingSilenceFrames = 0
                inSpeech = speechFramesInSegment > 0
                if !inSpeech {
                    preRollFrames = Array(remainderFrames.suffix(configuration.preRollFrames))
                    activeFrames.removeAll(keepingCapacity: true)
                    activeFrameRMS.removeAll(keepingCapacity: true)
                }
            }
            return chunk
        }

        return nil
    }

    private mutating func resetSegment() {
        activeFrames.removeAll(keepingCapacity: true)
        activeFrameRMS.removeAll(keepingCapacity: true)
        inSpeech = false
        speechFramesInSegment = 0
        trailingSilenceFrames = 0
    }

    private func flatten(_ frames: ArraySlice<[Float]>) -> [Float] {
        let total = frames.reduce(0) { $0 + $1.count }
        var out: [Float] = []
        out.reserveCapacity(total)
        for frame in frames {
            out.append(contentsOf: frame)
        }
        return out
    }

    private static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples {
            sum += s * s
        }
        return sqrt(sum / Float(samples.count))
    }
}
