import Foundation

/// Per-frame classification output produced by a `VoiceActivityClassifier` and
/// consumed by `SpeechSegmenter`'s unified segmentation policy state machine.
public struct VoiceActivityFrameDecision: Sendable, Equatable {
    /// High-confidence active speech frame (drives pause-cut speech counters,
    /// `.strong` hotword eligibility, and trailing non-speech anchors).
    public var isStrongSpeech: Bool
    /// Lower-threshold audible/soft-speech frame (captures soft whispers, tails,
    /// and pre-roll alignment without triggering false pause cuts).
    public var isWeakAudible: Bool
    /// Impulsive transient click candidate (e.g., keyboard/mouse click). Only
    /// discarded by `SpeechSegmenter` when acoustically isolated from voiced
    /// neighbors, preserving plosive onsets like "对吧"/"OK". Neural VADs leave
    /// this `false`.
    public var isClickCandidate: Bool
    /// Frame root-mean-square amplitude (used for `maxChunk` quietest-dip search
    /// and acoustic telemetry).
    public var rms: Float
    /// Classifier's current ambient noise floor RMS estimate at this frame, or
    /// `nil` when the classifier does not track an adaptive noise floor (e.g. neural VADs).
    public var noiseFloorRMS: Float?
    /// Optional speech probability in `[0, 1]` for neural VAD classifiers.
    public var probability: Float?

    public init(
        isStrongSpeech: Bool,
        isWeakAudible: Bool,
        isClickCandidate: Bool = false,
        rms: Float,
        noiseFloorRMS: Float? = nil,
        probability: Float? = nil
    ) {
        self.isStrongSpeech = isStrongSpeech
        self.isWeakAudible = isWeakAudible
        self.isClickCandidate = isClickCandidate
        self.rms = rms
        self.noiseFloorRMS = noiseFloorRMS
        self.probability = probability
    }
}

/// Pluggable per-frame voice activity classifier (pure Swift DSP energy,
/// Silero VAD v6 via `VeloraSherpaVAD`, or future FireRedVAD).
///
/// Design invariant: classifiers ONLY answer "is this fixed-length frame speech?"
/// All chunking policy (pre-roll, pause cuts, long-pause cuts, 12s max-chunk
/// splits, finish hangover, `.strong`/`.weak` hotword gating, trailing non-speech
/// accounting) lives in one shared state machine (`SpeechSegmenter`).
///
/// Concurrency contract: instances are owned by a single `SpeechSegmenter`
/// (or externally serialized on a dedicated queue across pooled sessions via
/// `VoiceActivityClassifierLeaseRegistry`).
public protocol VoiceActivityClassifier: AnyObject, Sendable {
    /// Stable telemetry identifier (e.g. `"dsp_energy"`, `"silero_v6"`, `"firered_vad"`).
    var classifierName: String { get }
    /// Fixed analysis frame size in samples at `sampleRate`
    /// (e.g., `320` for 20 ms DSP, `512` for 32 ms Silero).
    var frameSamples: Int { get }
    /// Expected mono audio sample rate in Hz (default `16_000`).
    var sampleRate: Int { get }
    /// Current ambient background noise floor RMS estimate, or `nil` when the
    /// classifier does not maintain an adaptive noise floor (neural VADs).
    var currentNoiseFloorRMS: Float? { get }
    /// Whether `SpeechSegmenter.finishSegment()` should exclude the trailing
    /// `keyReleaseTransientMS` window from speech counting. Pure energy
    /// classifiers enable this (`true`) to reject mechanical key-release clicks;
    /// neural VADs suppress mechanical clicks acoustically and leave this `false`
    /// so short trailing words ("好"/"对"/"OK") spoken right before key release
    /// are never swallowed.
    var requiresKeyReleaseTransientGuard: Bool { get }

    /// Classifies one fixed-length frame (`frame.count == frameSamples`).
    /// - Parameters:
    ///   - frame: Mono Float32 PCM samples of exact length `frameSamples`.
    ///   - inQuietInterval: `true` when `SpeechSegmenter` is not inside active
    ///     speech (either before onset or after sufficient trailing silence),
    ///     allowing adaptive noise-floor classifiers to safely track ambient
    ///     noise upward without deafening soft continuous speech.
    func classify(
        _ frame: [Float],
        inQuietInterval: Bool
    ) -> VoiceActivityFrameDecision

    /// Optional retroactive decision refinement at chunk emission or `finish()`
    /// time. Neural classifiers keep their per-frame decision unchanged (default
    /// no-op); adaptive energy classifiers re-apply settled noise-floor
    /// thresholds so startup bootstrap frames of loud ambient noise cannot leak.
    func refineDecision(_ decision: VoiceActivityFrameDecision) -> VoiceActivityFrameDecision

    /// Resets per-utterance streaming state so the classifier can be pooled and
    /// reused across back-to-back dictation sessions without reallocating model
    /// or runtime resources.
    func reset()
}

public extension VoiceActivityClassifier {
    var sampleRate: Int { 16_000 }
    var currentNoiseFloorRMS: Float? { nil }
    var requiresKeyReleaseTransientGuard: Bool { false }

    func refineDecision(_ decision: VoiceActivityFrameDecision) -> VoiceActivityFrameDecision {
        decision
    }

    /// Computes frame root-mean-square amplitude.
    static func frameRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        for s in samples {
            sumSq += s * s
        }
        return sqrtf(sumSq / Float(samples.count))
    }
}

/// Tracks active session ownership for pooled `VoiceActivityClassifier` instances
/// across multiple recognizer instances (e.g., consecutive dictation, command, or
/// A/B sessions sharing one pre-warmed `SileroVADClassifier`).
///
/// When a new session claims ownership of a pooled classifier, any late
/// `accept`/`finish` callbacks still queued from an older recognizer instance
/// observe `isOwner == false` and become instant no-ops instead of clobbering
/// the active session's streaming/RNN state.
public final class VoiceActivityClassifierLeaseRegistry: @unchecked Sendable {
    public static let shared = VoiceActivityClassifierLeaseRegistry()

    private let lock = NSLock()
    private var owners: [ObjectIdentifier: UUID] = [:]

    public init() {}

    /// Claims exclusive ownership of `classifier` for `token`.
    public func claim(_ classifier: any VoiceActivityClassifier, token: UUID) {
        let id = ObjectIdentifier(classifier)
        lock.withLock {
            owners[id] = token
        }
    }

    /// Returns `true` iff `token` is currently the active owner of `classifier`.
    public func isOwner(_ classifier: any VoiceActivityClassifier, token: UUID) -> Bool {
        let id = ObjectIdentifier(classifier)
        return lock.withLock {
            owners[id] == token
        }
    }

    /// Releases ownership of `classifier` iff `token` is still its owner.
    public func release(_ classifier: any VoiceActivityClassifier, token: UUID) {
        let id = ObjectIdentifier(classifier)
        lock.withLock {
            if owners[id] == token {
                owners.removeValue(forKey: id)
            }
        }
    }
}

/// Thread-safe exactly-once gate wrapping a `CheckedContinuation<Value, Never>`.
/// Guarantees zero hangs and zero double-resumes even when an `AsyncStream`
/// worker task is cancelled while a `.finish` sentinel is still buffered.
public final class AsyncFinishGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var resolvedValue: Value?

    public init() {}

    /// Installs the continuation to be resumed once a value arrives. If
    /// `resume(returning:)` was already called, resumes immediately.
    public func install(_ continuation: CheckedContinuation<Value, Never>) {
        let early: Value? = lock.withLock {
            if let existing = resolvedValue {
                return existing
            }
            self.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(returning: early)
        }
    }

    /// Resolves the gate with `value` if not already resolved, resuming any
    /// installed continuation exactly once.
    @discardableResult
    public func resume(returning value: Value) -> Bool {
        let outcome: (resumed: Bool, continuation: CheckedContinuation<Value, Never>?) = lock.withLock {
            guard resolvedValue == nil else {
                return (false, nil)
            }
            resolvedValue = value
            let cont = continuation
            continuation = nil
            return (true, cont)
        }
        outcome.continuation?.resume(returning: value)
        return outcome.resumed
    }
}

/// Pure-Swift deterministic energy/RMS classifier with minimum-statistics (`p12`)
/// adaptive noise floor tracking and 4x5ms subframe impulse-click detection.
/// Zero third-party dependencies (iOS-compatible and zero-fallback baseline).
public final class EnergyActivityClassifier: VoiceActivityClassifier, @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public var sampleRate: Int = 16_000
        /// Analysis frame duration in milliseconds (default 20 ms = 320 samples).
        public var frameMS: Int = 20
        /// Minimum RMS floor to treat a frame as strong active speech.
        public var minSpeechRMS: Float = 0.006
        /// Multiplier over adaptive background noise RMS for strong speech frames.
        public var noiseMultiplier: Float = 2.4
        /// Multiplier over adaptive background noise RMS for weak/audible frames.
        /// Set to 1.85x over `p12`/`p20` so non-stationary +-25% office/cafe
        /// noise crests stay rejected while +6-8 dB soft tails ("好的"/"OK") pass.
        public var audibleMultiplier: Float = 1.85
        /// Upper bound on `noiseFloorRMS` so quiet rooms (~0.002), offices
        /// (~0.005), and loud cafes (~0.012) adapt cleanly via minimum statistics.
        public var maxNoiseFloorRMS: Float = 0.015
        /// Absolute floor for weak/audible detection in very quiet rooms.
        public var minFinishPeakRMS: Float = 0.0035
        /// Peak-to-RMS crest factor & 5ms subframe energy ratio thresholds for
        /// impulsive click candidates.
        public var clickCrestFactorThreshold: Float = 5.0
        public var clickSubframeRatioThreshold: Float = 2.4
        /// Startup bootstrap frame count (200 ms) for rapid initial noise-floor lock.
        public var bootstrapFrames: Int = 10
        /// Sliding window size (5.0 s) for minimum-statistics (`p12`) noise tracking
        /// so 3s continuous phrases never evict the preceding room-silence pause.
        public var noiseWindowFrames: Int = 250

        public init() {}

        public var frameSamples: Int { max(1, sampleRate * frameMS / 1_000) }
    }

    public let configuration: Configuration
    public let classifierName: String
    private let initialNoiseFloorRMS: Float?

    private var noiseFloorRMS: Float
    private var bootstrapSampleCount = 0
    private var hasCarriedNoiseFloor: Bool
    private var noiseWindow: [Float] = []

    public init(
        configuration: Configuration = Configuration(),
        initialNoiseFloorRMS: Float? = nil,
        classifierName: String = "dsp_energy"
    ) {
        self.configuration = configuration
        self.classifierName = classifierName
        self.initialNoiseFloorRMS = initialNoiseFloorRMS
        if let carried = initialNoiseFloorRMS, carried > 0 {
            self.noiseFloorRMS = min(carried, configuration.maxNoiseFloorRMS)
            self.hasCarriedNoiseFloor = true
            self.noiseWindow = Array(
                repeating: self.noiseFloorRMS,
                count: min(20, configuration.noiseWindowFrames)
            )
        } else {
            self.noiseFloorRMS = 0.0022
            self.hasCarriedNoiseFloor = false
        }
    }

    public var frameSamples: Int { configuration.frameSamples }
    public var sampleRate: Int { configuration.sampleRate }
    public var currentNoiseFloorRMS: Float? { noiseFloorRMS }
    public var requiresKeyReleaseTransientGuard: Bool { true }

    public func classify(
        _ frame: [Float],
        inQuietInterval: Bool
    ) -> VoiceActivityFrameDecision {
        let (rms, clickCand) = Self.analyzeFrame(
            frame,
            crestThreshold: configuration.clickCrestFactorThreshold,
            subframeRatioThreshold: configuration.clickSubframeRatioThreshold
        )
        updateNoiseFloor(
            rms: rms,
            isClickCandidate: clickCand,
            inQuietInterval: inQuietInterval
        )
        let strongThresh = speechThreshold
        let weakThresh = audibleThreshold
        return VoiceActivityFrameDecision(
            isStrongSpeech: rms >= strongThresh,
            isWeakAudible: rms >= weakThresh,
            isClickCandidate: clickCand,
            rms: rms,
            noiseFloorRMS: noiseFloorRMS,
            probability: nil
        )
    }

    public func refineDecision(_ decision: VoiceActivityFrameDecision) -> VoiceActivityFrameDecision {
        var refined = decision
        refined.isStrongSpeech = decision.rms >= speechThreshold
        refined.isWeakAudible = decision.rms >= audibleThreshold
        refined.noiseFloorRMS = noiseFloorRMS
        return refined
    }

    public func reset() {
        bootstrapSampleCount = 0
        if let carried = initialNoiseFloorRMS, carried > 0 {
            noiseFloorRMS = min(carried, configuration.maxNoiseFloorRMS)
            hasCarriedNoiseFloor = true
            noiseWindow = Array(
                repeating: noiseFloorRMS,
                count: min(20, configuration.noiseWindowFrames)
            )
        } else {
            noiseFloorRMS = 0.0022
            hasCarriedNoiseFloor = false
            noiseWindow.removeAll(keepingCapacity: true)
        }
    }

    private var cappedNoiseFloor: Float {
        min(noiseFloorRMS, configuration.maxNoiseFloorRMS)
    }

    private var speechThreshold: Float {
        max(configuration.minSpeechRMS, cappedNoiseFloor * configuration.noiseMultiplier)
    }

    private var audibleThreshold: Float {
        max(configuration.minFinishPeakRMS, cappedNoiseFloor * configuration.audibleMultiplier)
    }

    /// Minimum statistics (`p12` over a 5.0s sliding window of non-click frames
    /// `<= maxNoiseFloorRMS`) with fast startup bootstrap, unrestricted downward
    /// recovery, and stationarity + quiet-interval gating on upward updates so
    /// continuous soft speakers (0.008-0.012 RMS) are never deafened while
    /// office/cafe ambient noise (0.005-0.012) locks cleanly.
    private func updateNoiseFloor(rms: Float, isClickCandidate: Bool, inQuietInterval: Bool) {
        guard !isClickCandidate else { return }
        let inBootstrap = !hasCarriedNoiseFloor && bootstrapSampleCount < configuration.bootstrapFrames
        if inBootstrap {
            bootstrapSampleCount += 1
        }
        guard rms <= configuration.maxNoiseFloorRMS else { return }

        noiseWindow.append(rms)
        if noiseWindow.count > configuration.noiseWindowFrames {
            noiseWindow.removeFirst(noiseWindow.count - configuration.noiseWindowFrames)
        }

        if noiseWindow.count >= 5 {
            let sorted = noiseWindow.sorted()
            let pct: Float = inBootstrap ? 0.35 : 0.12
            let p12Index = max(0, min(sorted.count - 1, Int(Float(sorted.count - 1) * pct)))
            let p50Index = sorted.count / 2
            let target = sorted[p12Index]
            let p50 = sorted[p50Index]

            if inBootstrap {
                noiseFloorRMS = min(configuration.maxNoiseFloorRMS, noiseFloorRMS * 0.65 + target * 0.35)
            } else if target < noiseFloorRMS {
                noiseFloorRMS = noiseFloorRMS * 0.82 + target * 0.18
            } else {
                let isStationaryWindow = target > 0 && (p50 / target) < 1.6
                if inQuietInterval && isStationaryWindow {
                    noiseFloorRMS = min(
                        configuration.maxNoiseFloorRMS,
                        noiseFloorRMS * 0.96 + target * 0.04
                    )
                }
            }
        } else if inBootstrap {
            noiseFloorRMS = min(configuration.maxNoiseFloorRMS, noiseFloorRMS * 0.65 + rms * 0.35)
        }
    }

    /// Computes frame RMS and flags impulsive click candidates using both
    /// peak-to-RMS crest factor and 4x5ms subframe energy concentration ratio.
    internal static func analyzeFrame(
        _ samples: [Float],
        crestThreshold: Float,
        subframeRatioThreshold: Float
    ) -> (rms: Float, clickCandidate: Bool) {
        guard !samples.isEmpty else { return (0, false) }
        var sumSq: Float = 0
        var peak: Float = 0
        for s in samples {
            sumSq += s * s
            let a = abs(s)
            if a > peak { peak = a }
        }
        let rms = sqrtf(sumSq / Float(samples.count))
        guard rms > 0 else { return (0, false) }

        let crest = peak / rms
        var subRatio: Float = 1.0
        if samples.count >= 4 {
            let quarter = samples.count / 4
            var maxSub: Float = 0
            var sumSub: Float = 0
            for q in 0..<4 {
                let lo = q * quarter
                let hi = (q == 3) ? samples.count : (lo + quarter)
                var qSq: Float = 0
                for j in lo..<hi { qSq += samples[j] * samples[j] }
                let qRMS = sqrtf(qSq / Float(max(1, hi - lo)))
                if qRMS > maxSub { maxSub = qRMS }
                sumSub += qRMS
            }
            let meanSub = sumSub / 4.0
            if meanSub > 1e-6 {
                subRatio = maxSub / meanSub
            }
        }
        let clickCandidate = crest > crestThreshold && subRatio > subframeRatioThreshold
        return (rms, clickCandidate)
    }
}
