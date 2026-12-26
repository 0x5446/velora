import Foundation

/// Backward-compatible facade combining `SpeechSegmenter` with the pure-Swift
/// DSP `EnergyActivityClassifier`. Prefer `SpeechSegmenter` + a pluggable
/// `VoiceActivityClassifier` directly for new integrations.
///
/// Note: Although declared as a `struct` for API compatibility with existing
/// callers, this facade wraps a reference-type `SpeechSegmenter` without
/// copy-on-write semantics; treat each instance as uniquely owned per stream.
public struct AudioPauseSegmenter: @unchecked Sendable {
    public typealias SpeechStrength = SpeechSegmenter.SpeechStrength
    public typealias EmittedChunk = SpeechSegmenter.EmittedChunk

    public struct Configuration: Sendable, Equatable {
        public var sampleRate: Int = 16_000
        /// Analysis frame duration in milliseconds (default 20 ms = 320 samples).
        public var frameMS: Int = 20
        /// Audio retained before speech onset so initial consonants are never clipped.
        public var preRollMS: Int = 240
        /// Minimum active speech inside a segment before a normal pause triggers a cut.
        public var minSpeechMS: Int = 1_000
        /// Trailing silence required to emit a normal pause-bounded chunk.
        public var pauseSilenceMS: Int = 550
        /// Longer silence required to emit a short spoken phrase (e.g. "然后" + 1.5s pause).
        public var longPauseSilenceMS: Int = 1_500
        /// Trailing silence kept at the end of an emitted chunk for clean decoder framing.
        public var tailKeepMS: Int = 200
        /// Maximum weak-voice hangover appended after the last strong frame on `finish()`.
        public var maxFinishHangoverMS: Int = 400
        /// Safety cap: if the speaker talks nonstop without a pause, cut at the quietest dip.
        public var maxChunkMS: Int = 12_000
        /// Trailing window searched for the quietest frame on a max-chunk cut.
        public var maxChunkSearchWindowMS: Int = 2_000
        /// Minimum RMS floor to treat a frame as strong active speech.
        public var minSpeechRMS: Float = 0.006
        /// Multiplier over adaptive background noise RMS for strong speech frames.
        public var noiseMultiplier: Float = 2.4
        /// Multiplier over adaptive background noise RMS for weak/audible frames.
        public var audibleMultiplier: Float = 1.85
        /// Upper bound on `noiseFloorRMS`.
        public var maxNoiseFloorRMS: Float = 0.015
        /// Absolute floor for weak/audible detection in very quiet rooms.
        public var minFinishPeakRMS: Float = 0.0035
        /// Minimum strong speech frames (80 ms at 20 ms/frame) to emit a tail on `finish()`.
        public var minFinishStrongFrames: Int = 4
        /// Minimum strong speech frames (500 ms), density (>=35%), and contiguous run (100 ms)
        /// required for `.strong` (hotword-eligible).
        public var minHotwordStrongFrames: Int = 25
        public var minHotwordStrongDensity: Float = 0.35
        public var minHotwordConsecutiveStrongFrames: Int = 5
        /// Minimum weak audible frames (160 ms) + contiguous run (60 ms) to emit a `.weak` tail.
        public var minFinishWeakFrames: Int = 8
        public var minFinishConsecutiveWeakFrames: Int = 3
        /// Minimum weak audible frames (500 ms) to keep a 12s `maxChunk` buffer without strong frames.
        public var minMaxChunkWeakFrames: Int = 25
        /// Trailing window (80 ms) excluded from `finish()` speech counting.
        public var keyReleaseTransientFrames: Int = 4
        /// Impulsive click candidate thresholds.
        public var clickCrestFactorThreshold: Float = 5.0
        public var clickSubframeRatioThreshold: Float = 2.4
        /// Startup bootstrap frame count (200 ms) for rapid initial noise-floor lock.
        public var bootstrapFrames: Int = 10
        /// Sliding window size (5.0 s) for minimum-statistics (`p12`) noise tracking.
        public var noiseWindowFrames: Int = 250

        public init() {}

        public var frameSamples: Int { max(1, sampleRate * frameMS / 1_000) }
        public var preRollFrames: Int { max(1, preRollMS / frameMS) }
        public var minSpeechFrames: Int { max(1, minSpeechMS / frameMS) }
        public var pauseSilenceFrames: Int { max(1, pauseSilenceMS / frameMS) }
        public var longPauseSilenceFrames: Int { max(pauseSilenceFrames, longPauseSilenceMS / frameMS) }
        public var tailKeepFrames: Int { max(0, tailKeepMS / frameMS) }
        public var maxFinishHangoverFrames: Int { max(0, maxFinishHangoverMS / frameMS) }
        public var maxChunkFrames: Int { max(minSpeechFrames + 1, maxChunkMS / frameMS) }
        public var maxChunkSearchFrames: Int { max(1, maxChunkSearchWindowMS / frameMS) }

        /// Converts this combined configuration into the classifier-agnostic
        /// `SpeechSegmenter.Configuration`.
        public func makeSegmenterConfiguration() -> SpeechSegmenter.Configuration {
            var seg = SpeechSegmenter.Configuration()
            seg.preRollMS = preRollMS
            seg.minSpeechMS = minSpeechMS
            seg.pauseSilenceMS = pauseSilenceMS
            seg.longPauseSilenceMS = longPauseSilenceMS
            seg.tailKeepMS = tailKeepMS
            seg.maxFinishHangoverMS = maxFinishHangoverMS
            seg.maxChunkMS = maxChunkMS
            seg.maxChunkSearchWindowMS = maxChunkSearchWindowMS
            seg.minFinishStrongMS = minFinishStrongFrames * frameMS
            seg.minHotwordStrongMS = minHotwordStrongFrames * frameMS
            seg.minHotwordStrongDensity = minHotwordStrongDensity
            seg.minHotwordConsecutiveStrongMS = minHotwordConsecutiveStrongFrames * frameMS
            seg.minFinishWeakMS = minFinishWeakFrames * frameMS
            seg.minFinishConsecutiveWeakMS = minFinishConsecutiveWeakFrames * frameMS
            seg.minMaxChunkWeakMS = minMaxChunkWeakFrames * frameMS
            seg.keyReleaseTransientMS = keyReleaseTransientFrames * frameMS
            return seg
        }

        /// Converts this combined configuration into `EnergyActivityClassifier.Configuration`.
        public func makeEnergyClassifierConfiguration() -> EnergyActivityClassifier.Configuration {
            var cls = EnergyActivityClassifier.Configuration()
            cls.sampleRate = sampleRate
            cls.frameMS = frameMS
            cls.minSpeechRMS = minSpeechRMS
            cls.noiseMultiplier = noiseMultiplier
            cls.audibleMultiplier = audibleMultiplier
            cls.maxNoiseFloorRMS = maxNoiseFloorRMS
            cls.minFinishPeakRMS = minFinishPeakRMS
            cls.clickCrestFactorThreshold = clickCrestFactorThreshold
            cls.clickSubframeRatioThreshold = clickSubframeRatioThreshold
            cls.bootstrapFrames = bootstrapFrames
            cls.noiseWindowFrames = noiseWindowFrames
            return cls
        }
    }

    public let configuration: Configuration
    private let segmenter: SpeechSegmenter

    public init(
        configuration: Configuration = Configuration(),
        initialNoiseFloorRMS: Float? = nil
    ) {
        self.configuration = configuration
        let classifier = EnergyActivityClassifier(
            configuration: configuration.makeEnergyClassifierConfiguration(),
            initialNoiseFloorRMS: initialNoiseFloorRMS
        )
        self.segmenter = SpeechSegmenter(
            classifier: classifier,
            configuration: configuration.makeSegmenterConfiguration()
        )
    }

    /// Current adaptive background noise floor estimate, suitable for carrying
    /// across back-to-back sessions in the same acoustic environment.
    public var currentNoiseFloorRMS: Float { segmenter.currentNoiseFloorRMS ?? 0.0022 }

    /// Feeds arbitrary-length 16 kHz mono samples and returns zero or more
    /// completed sentence chunks with speech-strength metadata.
    public mutating func acceptSegments(_ samples: [Float]) -> [EmittedChunk] {
        segmenter.acceptSegments(samples)
    }

    /// Backward-compatible wrapper returning raw sample arrays.
    public mutating func accept(_ samples: [Float]) -> [[Float]] {
        segmenter.accept(samples)
    }

    /// Flushes any remaining voiced tail on key release.
    public mutating func finishSegment() -> EmittedChunk? {
        segmenter.finishSegment()
    }

    /// Backward-compatible wrapper returning raw tail samples.
    public mutating func finish() -> [Float]? {
        segmenter.finish()
    }
}
