import Foundation

/// Single unified speech segmentation policy state machine for 16 kHz mono
/// Float32 audio streams, decoupled from the underlying per-frame
/// `VoiceActivityClassifier` (pure-Swift DSP energy, Silero VAD v6, or future
/// FireRedVAD).
///
/// All duration thresholds are expressed in milliseconds and mapped cleanly to
/// the active classifier's `frameSamples` (e.g., 20 ms = 320 samples for DSP,
/// 32 ms = 512 samples for Silero, 10 ms = 160 samples for FireRedVAD), so
/// pre-roll, pause cuts, long-pause cuts, 12s max-chunk splits, finish
/// hangover, `.strong`/`.weak` hotword gating, and trailing non-speech tracking
/// behave consistently across every backend.
public final class SpeechSegmenter: @unchecked Sendable {
    public enum SpeechStrength: String, Sendable, Equatable {
        case strong
        case weak
    }

    public struct EmittedChunk: Sendable, Equatable {
        public var samples: [Float]
        public var strength: SpeechStrength
        /// Adaptive noise floor RMS at emission time, or `nil` for classifiers
        /// that do not maintain an adaptive noise floor (e.g., neural VADs).
        public var noiseFloorRMS: Float?
        /// Refined strong speech frame count strictly within the emitted chunk.
        public var strongFrames: Int
        /// Refined weak/audible frame count strictly within the emitted chunk.
        public var weakFrames: Int
        /// Total active strong speech duration inside the emitted chunk (ms, frame-size agnostic).
        public var strongDurationMS: Int
        /// Total weak/audible duration inside the emitted chunk (ms, frame-size agnostic).
        public var weakDurationMS: Int
        /// Trailing non-speech duration *inside* the emitted trimmed chunk (ms).
        public var trailingNonSpeechMS: Int
        /// Pre-trim trailing non-speech duration after the last strong frame plus
        /// any sub-1s zero-padding that `Qwen3ASRModel` will append (ms). Used as
        /// the acoustic confirmation gate for `stripTrailingHotwordPromptEcho`.
        public var rawTrailingNonSpeechMS: Int
        public var gateDecision: String
        /// Active `VoiceActivityClassifier.classifierName` (e.g. `"dsp_energy"`, `"silero_v6"`).
        public var classifierName: String

        public init(
            samples: [Float],
            strength: SpeechStrength,
            noiseFloorRMS: Float? = nil,
            strongFrames: Int,
            weakFrames: Int,
            strongDurationMS: Int = 0,
            weakDurationMS: Int = 0,
            trailingNonSpeechMS: Int = 0,
            rawTrailingNonSpeechMS: Int = 0,
            gateDecision: String,
            classifierName: String = "dsp_energy"
        ) {
            self.samples = samples
            self.strength = strength
            self.noiseFloorRMS = noiseFloorRMS
            self.strongFrames = strongFrames
            self.weakFrames = weakFrames
            self.strongDurationMS = strongDurationMS
            self.weakDurationMS = weakDurationMS
            self.trailingNonSpeechMS = trailingNonSpeechMS
            self.rawTrailingNonSpeechMS = rawTrailingNonSpeechMS
            self.gateDecision = gateDecision
            self.classifierName = classifierName
        }
    }

    /// Frame-size-agnostic segmentation policy parameters (all durations in ms).
    public struct Configuration: Sendable, Equatable {
        /// Audio retained before speech onset so initial consonants are never clipped.
        public var preRollMS: Int = 240
        /// Minimum active speech inside a segment before a normal pause triggers a cut.
        public var minSpeechMS: Int = 1_000
        /// Trailing silence required to emit a normal pause-bounded chunk.
        public var pauseSilenceMS: Int = 550
        /// Longer silence required to emit a short spoken phrase (e.g. "然后" + 1.5s
        /// pause) so short phrases never accumulate into a 12s buffer or get dropped.
        public var longPauseSilenceMS: Int = 1_500
        /// Trailing silence kept at the end of an emitted chunk for clean decoder framing.
        public var tailKeepMS: Int = 200
        /// Maximum weak-voice hangover appended after the last strong frame on `finish()`.
        public var maxFinishHangoverMS: Int = 400
        /// Safety cap: if the speaker talks nonstop without a pause, cut at the
        /// quietest dip in the trailing window so chunks stay bounded and rolling
        /// polish still fires during long monologues.
        public var maxChunkMS: Int = 12_000
        /// Trailing window searched for the quietest frame on a max-chunk cut.
        public var maxChunkSearchWindowMS: Int = 2_000
        /// Trailing silence duration after which adaptive classifiers may safely
        /// consider the stream to be in a quiet interval (200 ms).
        public var quietIntervalSilenceMS: Int = 200
        /// Minimum strong speech duration (80 ms) required to emit a tail on `finish()`
        /// or a `long_pause_cut`.
        public var minFinishStrongMS: Int = 80
        /// Minimum strong speech duration (500 ms), density (>=35%), and contiguous
        /// run (>=100 ms) required for a chunk to be classified `.strong` (eligible
        /// for hotword biasing on Qwen3-ASR).
        public var minHotwordStrongMS: Int = 500
        public var minHotwordStrongDensity: Float = 0.35
        public var minHotwordConsecutiveStrongMS: Int = 100
        /// Minimum weak audible duration (160 ms) + contiguous run (60 ms) to emit
        /// a `.weak` tail on `finish()`.
        public var minFinishWeakMS: Int = 160
        public var minFinishConsecutiveWeakMS: Int = 60
        /// Minimum weak audible duration (500 ms) required to keep a 12s `maxChunk`
        /// buffer that had no strong frames.
        public var minMaxChunkWeakMS: Int = 500
        /// Trailing window (80 ms) excluded from `finish()` speech counting for
        /// classifiers with `requiresKeyReleaseTransientGuard == true` (pure energy
        /// DSP), preventing mechanical key-release clicks from falsely waking ASR.
        public var keyReleaseTransientMS: Int = 80

        public init() {}
    }

    public let classifier: any VoiceActivityClassifier
    public let configuration: Configuration

    private let sampleRate: Int
    private let frameSamples: Int
    private let preRollFrames: Int
    private let minSpeechFrames: Int
    private let pauseSilenceFrames: Int
    private let longPauseSilenceFrames: Int
    private let tailKeepFrames: Int
    private let maxFinishHangoverFrames: Int
    private let maxChunkFrames: Int
    private let maxChunkSearchFrames: Int
    private let quietIntervalSilenceFrames: Int
    private let minFinishStrongFrames: Int
    private let minHotwordStrongFrames: Int
    private let minHotwordConsecutiveStrongFrames: Int
    private let minFinishWeakFrames: Int
    private let minFinishConsecutiveWeakFrames: Int
    private let minMaxChunkWeakFrames: Int
    private let keyReleaseTransientFrames: Int

    private var pendingSamples: [Float] = []
    private var bufferedFrames: [[Float]] = []
    private var bufferedDecisions: [VoiceActivityFrameDecision] = []
    private var hasSeenSpeech = false
    private var firstAudibleFrameIndex: Int?
    private var speechFramesInSegment = 0
    private var trailingSilenceFrames = 0

    public init(
        classifier: any VoiceActivityClassifier,
        configuration: Configuration = Configuration()
    ) {
        self.classifier = classifier
        self.configuration = configuration
        let sr = max(1, classifier.sampleRate)
        let fs = max(1, classifier.frameSamples)
        self.sampleRate = sr
        self.frameSamples = fs

        func framesForMS(_ ms: Int, minimum: Int) -> Int {
            guard ms > 0 else { return 0 }
            let samples = Double(ms) * Double(sr) / 1_000.0
            return max(minimum, Int((samples / Double(fs)).rounded()))
        }

        self.preRollFrames = framesForMS(configuration.preRollMS, minimum: 1)
        self.minSpeechFrames = framesForMS(configuration.minSpeechMS, minimum: 1)
        self.pauseSilenceFrames = framesForMS(configuration.pauseSilenceMS, minimum: 1)
        self.longPauseSilenceFrames = max(
            self.pauseSilenceFrames,
            framesForMS(configuration.longPauseSilenceMS, minimum: 1)
        )
        self.tailKeepFrames = framesForMS(configuration.tailKeepMS, minimum: 0)
        self.maxFinishHangoverFrames = framesForMS(configuration.maxFinishHangoverMS, minimum: 0)
        self.maxChunkFrames = max(
            self.minSpeechFrames + 1,
            framesForMS(configuration.maxChunkMS, minimum: 2)
        )
        self.maxChunkSearchFrames = framesForMS(configuration.maxChunkSearchWindowMS, minimum: 1)
        self.quietIntervalSilenceFrames = framesForMS(configuration.quietIntervalSilenceMS, minimum: 1)
        self.minFinishStrongFrames = framesForMS(configuration.minFinishStrongMS, minimum: 1)
        self.minHotwordStrongFrames = framesForMS(configuration.minHotwordStrongMS, minimum: 1)
        self.minHotwordConsecutiveStrongFrames = framesForMS(configuration.minHotwordConsecutiveStrongMS, minimum: 1)
        self.minFinishWeakFrames = framesForMS(configuration.minFinishWeakMS, minimum: 1)
        self.minFinishConsecutiveWeakFrames = framesForMS(configuration.minFinishConsecutiveWeakMS, minimum: 1)
        self.minMaxChunkWeakFrames = framesForMS(configuration.minMaxChunkWeakMS, minimum: 1)
        self.keyReleaseTransientFrames = framesForMS(configuration.keyReleaseTransientMS, minimum: 0)
    }

    public var classifierName: String { classifier.classifierName }
    public var currentNoiseFloorRMS: Float? { classifier.currentNoiseFloorRMS }

    /// Resets both segmentation buffers and underlying classifier streaming state
    /// for a fresh dictation session (enabling zero-allocation classifier pooling).
    public func reset() {
        pendingSamples.removeAll(keepingCapacity: false)
        resetSegment()
        classifier.reset()
    }

    /// Feeds arbitrary-length 16 kHz mono samples and returns zero or more
    /// completed sentence chunks with speech-strength metadata.
    public func acceptSegments(_ samples: [Float]) -> [EmittedChunk] {
        guard !samples.isEmpty else { return [] }
        pendingSamples.append(contentsOf: samples)
        var emitted: [EmittedChunk] = []
        var offset = 0
        while pendingSamples.count - offset >= frameSamples {
            let frame = Array(pendingSamples[offset..<(offset + frameSamples)])
            offset += frameSamples
            if let chunk = processFrame(frame) {
                emitted.append(chunk)
            }
        }
        if offset > 0 {
            pendingSamples.removeFirst(offset)
        }
        return emitted
    }

    /// Convenience wrapper returning raw sample arrays.
    public func accept(_ samples: [Float]) -> [[Float]] {
        acceptSegments(samples).map(\.samples)
    }

    /// Flushes any remaining voiced tail on key release with dual-tier hysteresis,
    /// isolated-click filtering, optional key-release transient exclusion (only
    /// when `classifier.requiresKeyReleaseTransientGuard == true`), and
    /// strong-frame anchored trailing trim.
    ///
    /// Partial remainders `>= frameSamples / 2` are zero-padded to exact
    /// `frameSamples` before classification (preserving the fixed-length invariant
    /// for neural VADs while keeping `subRatio <= 2.0` and RMS attenuation <= 3 dB).
    /// Sub-half-frame remainders (`< frameSamples / 2`) skip classification so
    /// zero-padding never distorts noise floor or triggers false subframe clicks,
    /// while still being appended verbatim if the preceding audio emits speech.
    public func finishSegment() -> EmittedChunk? {
        // Capture settled noise floor before optional zero-padded partial-frame
        // classification so a short trailing remainder never skews carried noiseFloor.
        let settledNoiseBeforeFlush = classifier.currentNoiseFloorRMS

        var unclassifiedTailSamples: [Float] = []
        if !pendingSamples.isEmpty {
            let rawTail = pendingSamples
            pendingSamples.removeAll(keepingCapacity: false)
            if rawTail.count >= max(1, frameSamples / 2) {
                var padded = rawTail
                if padded.count < frameSamples {
                    padded.append(contentsOf: repeatElement(Float(0), count: frameSamples - padded.count))
                }
                // `inQuietInterval: false` ensures a partially zero-padded final
                // frame never pushes an adaptive noise floor upward.
                let decision = classifier.classify(padded, inQuietInterval: false)
                bufferedFrames.append(rawTail)
                bufferedDecisions.append(decision)
            } else {
                unclassifiedTailSamples = rawTail
            }
        }

        guard !bufferedFrames.isEmpty else {
            resetSegment()
            return nil
        }

        let currentNoise = settledNoiseBeforeFlush ?? classifier.currentNoiseFloorRMS
        let refined = bufferedDecisions.map { classifier.refineDecision($0) }

        // Exclude trailing key-release click window ONLY for classifiers that need
        // mechanical key-release transient protection (pure energy DSP). Neural
        // VADs reject key clicks acoustically and must not lose short trailing words.
        let useKeyReleaseGuard = classifier.requiresKeyReleaseTransientGuard && keyReleaseTransientFrames > 0
        let excludedTail = (useKeyReleaseGuard && bufferedFrames.count > (keyReleaseTransientFrames + 2))
            ? keyReleaseTransientFrames
            : 0
        let inspectEnd = bufferedFrames.count - excludedTail

        var strongCount = 0
        var consecutiveStrong = 0
        var maxConsecutiveStrong = 0
        var weakCount = 0
        var consecutiveWeak = 0
        var maxConsecutiveWeak = 0
        var firstInspectAudible: Int?
        var lastInspectAudible: Int?
        var lastStrongIdx: Int?

        for idx in 0..<inspectEnd {
            let isIsolatedClick = Self.isIsolatedClickAt(idx, limit: inspectEnd, in: refined)
            guard !isIsolatedClick else {
                consecutiveStrong = 0
                consecutiveWeak = 0
                continue
            }
            let decision = refined[idx]
            if decision.isStrongSpeech {
                strongCount += 1
                consecutiveStrong += 1
                if consecutiveStrong > maxConsecutiveStrong {
                    maxConsecutiveStrong = consecutiveStrong
                }
                lastStrongIdx = idx
                if firstInspectAudible == nil {
                    firstInspectAudible = idx
                }
                lastInspectAudible = idx
            } else {
                consecutiveStrong = 0
            }
            if decision.isWeakAudible {
                weakCount += 1
                consecutiveWeak += 1
                if consecutiveWeak > maxConsecutiveWeak {
                    maxConsecutiveWeak = consecutiveWeak
                }
                if firstInspectAudible == nil {
                    firstInspectAudible = idx
                }
                lastInspectAudible = idx
            } else {
                consecutiveWeak = 0
            }
        }

        let hasFinishSpeech = strongCount >= minFinishStrongFrames
            || (weakCount >= minFinishWeakFrames
                && maxConsecutiveWeak >= minFinishConsecutiveWeakFrames)
        guard hasFinishSpeech else {
            resetSegment()
            return nil
        }

        let startIdx: Int
        if let firstAudible = firstInspectAudible ?? firstAudibleFrameIndex {
            startIdx = max(0, firstAudible - preRollFrames)
        } else {
            startIdx = 0
        }

        // Anchor trailing trim on `lastStrongIdx` (whenever strong frames exist)
        // and only extend across contiguous weak runs (capped at maxFinishHangoverFrames)
        // so isolated ambient spikes cannot drag seconds of silence into the chunk.
        let speechEndIdx: Int
        if let anchorStrong = lastStrongIdx {
            var extended = anchorStrong
            let hangoverCap = min(inspectEnd, anchorStrong + 1 + maxFinishHangoverFrames)
            var cursor = anchorStrong + 1
            while cursor < hangoverCap {
                if !Self.isIsolatedClickAt(cursor, limit: inspectEnd, in: refined)
                    && refined[cursor].isWeakAudible {
                    var runEnd = cursor
                    while runEnd < hangoverCap
                            && !Self.isIsolatedClickAt(runEnd, limit: inspectEnd, in: refined)
                            && refined[runEnd].isWeakAudible {
                        runEnd += 1
                    }
                    if (runEnd - cursor) >= minFinishConsecutiveWeakFrames {
                        extended = runEnd - 1
                    }
                    cursor = runEnd
                } else {
                    cursor += 1
                }
            }
            speechEndIdx = extended
        } else {
            speechEndIdx = lastInspectAudible ?? (inspectEnd - 1)
        }

        let endIdx = min(bufferedFrames.count, speechEndIdx + 1 + tailKeepFrames)
        guard endIdx > startIdx else {
            resetSegment()
            return nil
        }

        let emittedInspectEnd = min(endIdx, inspectEnd)
        let emittedStrongStats = Self.strongFrameStats(in: startIdx..<emittedInspectEnd, decisions: refined)
        let emittedWeakCount = Self.countAudibleFrames(in: startIdx..<emittedInspectEnd, decisions: refined)
        let emittedFrameCount = max(1, endIdx - startIdx)
        let strongDensity = Float(emittedStrongStats.count) / Float(emittedFrameCount)
        let isHotwordEligible = emittedStrongStats.count >= minHotwordStrongFrames
            && strongDensity >= configuration.minHotwordStrongDensity
            && emittedStrongStats.maxConsecutive >= minHotwordConsecutiveStrongFrames
        let strength: SpeechStrength = isHotwordEligible ? .strong : .weak
        let decisionName: String
        if emittedStrongStats.count >= minFinishStrongFrames {
            decisionName = strength == .strong ? "finish_strong" : "finish_short_weak"
        } else {
            decisionName = "finish_weak"
        }

        var chunk = flatten(bufferedFrames[startIdx..<endIdx])
        if endIdx == bufferedFrames.count && !unclassifiedTailSamples.isEmpty {
            chunk.append(contentsOf: unclassifiedTailSamples)
        }
        let chunkDurationMS = (chunk.count * 1_000) / sampleRate
        let zeroPadMS = max(0, 1_000 - chunkDurationMS)
        let trailingNonSpeechFrames: Int
        let rawTrailingNonSpeechFrames: Int
        if let anchorStrong = lastStrongIdx {
            trailingNonSpeechFrames = max(0, (endIdx - 1) - anchorStrong)
            rawTrailingNonSpeechFrames = max(0, (bufferedFrames.count - 1) - anchorStrong)
        } else {
            trailingNonSpeechFrames = max(0, endIdx - startIdx)
            rawTrailingNonSpeechFrames = max(0, bufferedFrames.count - startIdx)
        }
        let rawTrailingMS = durationMS(forFrames: rawTrailingNonSpeechFrames) + zeroPadMS

        resetSegment()
        guard !chunk.isEmpty else { return nil }
        return EmittedChunk(
            samples: chunk,
            strength: strength,
            noiseFloorRMS: currentNoise,
            strongFrames: emittedStrongStats.count,
            weakFrames: emittedWeakCount,
            strongDurationMS: durationMS(forFrames: emittedStrongStats.count),
            weakDurationMS: durationMS(forFrames: emittedWeakCount),
            trailingNonSpeechMS: durationMS(forFrames: trailingNonSpeechFrames),
            rawTrailingNonSpeechMS: rawTrailingMS,
            gateDecision: decisionName,
            classifierName: classifier.classifierName
        )
    }

    /// Convenience wrapper returning raw tail samples.
    public func finish() -> [Float]? {
        finishSegment()?.samples
    }

    private func durationMS(forFrames frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        return Int((Double(frames * frameSamples) * 1_000.0 / Double(sampleRate)).rounded())
    }

    private func processFrame(_ frame: [Float]) -> EmittedChunk? {
        let inQuiet = !hasSeenSpeech || trailingSilenceFrames >= quietIntervalSilenceFrames
        let decision = classifier.classify(frame, inQuietInterval: inQuiet)

        let prevAudible: Bool
        if let prev = bufferedDecisions.last {
            prevAudible = classifier.refineDecision(prev).isWeakAudible
        } else {
            prevAudible = false
        }
        let isEffectiveClick = decision.isClickCandidate && !prevAudible
        let isSpeechFrame = !isEffectiveClick && decision.isStrongSpeech
        let isAudibleFrame = !isEffectiveClick && (decision.isWeakAudible || decision.isStrongSpeech)

        bufferedFrames.append(frame)
        bufferedDecisions.append(decision)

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
            let excess = bufferedFrames.count - preRollFrames
            if excess > 0 {
                bufferedFrames.removeFirst(excess)
                bufferedDecisions.removeFirst(excess)
            }
            return nil
        }

        // 1a. Natural pause cut: enough active speech accumulated + normal pause reached.
        let isNormalPauseCut = hasSeenSpeech
            && speechFramesInSegment >= minSpeechFrames
            && trailingSilenceFrames >= pauseSilenceFrames

        // 1b. Long-pause cut: short spoken phrase (>=80ms strong speech) followed by
        //     >=1.5s silence emits cleanly instead of sitting in the buffer.
        let isLongPauseCut = hasSeenSpeech
            && speechFramesInSegment >= minFinishStrongFrames
            && trailingSilenceFrames >= longPauseSilenceFrames

        if isNormalPauseCut || isLongPauseCut {
            let currentNoise = classifier.currentNoiseFloorRMS
            let refined = bufferedDecisions.map { classifier.refineDecision($0) }
            let startIdx: Int
            if let firstAudible = firstAudibleFrameIndex {
                startIdx = max(0, firstAudible - preRollFrames)
            } else {
                startIdx = 0
            }
            let trimmable = max(0, trailingSilenceFrames - tailKeepFrames)
            let keepEnd = max(startIdx + 1, bufferedFrames.count - trimmable)
            let chunk = flatten(bufferedFrames[startIdx..<keepEnd])
            let chunkDurationMS = (chunk.count * 1_000) / sampleRate
            let zeroPadMS = max(0, 1_000 - chunkDurationMS)
            let emittedTrailingNonSpeech = durationMS(forFrames: min(trailingSilenceFrames, tailKeepFrames))
            let rawTrailingMS = durationMS(forFrames: trailingSilenceFrames) + zeroPadMS
            let emittedFrameCount = max(1, keepEnd - startIdx)
            let strongStats = Self.strongFrameStats(in: startIdx..<keepEnd, decisions: refined)
            let weakCount = Self.countAudibleFrames(in: startIdx..<keepEnd, decisions: refined)
            let strongDensity = Float(strongStats.count) / Float(emittedFrameCount)
            let isHotwordEligible = isNormalPauseCut
                && strongStats.count >= minHotwordStrongFrames
                && strongDensity >= configuration.minHotwordStrongDensity
                && strongStats.maxConsecutive >= minHotwordConsecutiveStrongFrames
            let strength: SpeechStrength = isHotwordEligible ? .strong : .weak

            let nextPreRollStart = max(0, bufferedFrames.count - preRollFrames)
            let nextPreRoll = Array(bufferedFrames[nextPreRollStart...])
            let nextPreRollDecisions = Array(bufferedDecisions[nextPreRollStart...])
            resetSegment()
            bufferedFrames = nextPreRoll
            bufferedDecisions = nextPreRollDecisions
            return EmittedChunk(
                samples: chunk,
                strength: strength,
                noiseFloorRMS: currentNoise,
                strongFrames: strongStats.count,
                weakFrames: weakCount,
                strongDurationMS: durationMS(forFrames: strongStats.count),
                weakDurationMS: durationMS(forFrames: weakCount),
                trailingNonSpeechMS: emittedTrailingNonSpeech,
                rawTrailingNonSpeechMS: rawTrailingMS,
                gateDecision: isNormalPauseCut ? "pause_cut" : "long_pause_cut",
                classifierName: classifier.classifierName
            )
        }

        // 2. Nonstop-speech safety cut: require either >=80ms strong speech OR
        //    >=500ms weak speech with a >=60ms contiguous run so 12s of
        //    non-stationary background noise never emits a junk chunk.
        if bufferedFrames.count >= maxChunkFrames {
            let refined = bufferedDecisions.map { classifier.refineDecision($0) }
            let totalWeakStats = Self.weakFrameStats(in: 0..<refined.count, decisions: refined)
            let hasRealSpeech = speechFramesInSegment >= minFinishStrongFrames
                || (totalWeakStats.count >= minMaxChunkWeakFrames
                    && totalWeakStats.maxConsecutive >= minFinishConsecutiveWeakFrames)
            guard hasRealSpeech else {
                let nextPreRollStart = max(0, bufferedFrames.count - preRollFrames)
                let nextPreRoll = Array(bufferedFrames[nextPreRollStart...])
                let nextPreRollDecisions = Array(bufferedDecisions[nextPreRollStart...])
                resetSegment()
                bufferedFrames = nextPreRoll
                bufferedDecisions = nextPreRollDecisions
                return nil
            }

            let currentNoise = classifier.currentNoiseFloorRMS
            let startIdx: Int
            if let firstAudible = firstAudibleFrameIndex {
                startIdx = max(0, firstAudible - preRollFrames)
            } else {
                startIdx = 0
            }
            let searchStart = max(
                startIdx + minSpeechFrames,
                bufferedFrames.count - maxChunkSearchFrames
            )
            let clampedSearchStart = min(searchStart, max(startIdx + 1, bufferedFrames.count - 1))
            var bestIdx = bufferedFrames.count - 1
            var bestRMS = Float.greatestFiniteMagnitude
            for idx in clampedSearchStart..<bufferedFrames.count {
                if refined[idx].rms < bestRMS {
                    bestRMS = refined[idx].rms
                    bestIdx = idx
                }
            }
            let cutIdx = max(startIdx + 1, min(bestIdx + 1, bufferedFrames.count))
            let emittedFrameCount = max(1, cutIdx - startIdx)
            let strongStats = Self.strongFrameStats(in: startIdx..<cutIdx, decisions: refined)
            let weakCountInCut = Self.countAudibleFrames(in: startIdx..<cutIdx, decisions: refined)
            let strongDensity = Float(strongStats.count) / Float(emittedFrameCount)
            let isHotwordEligible = strongStats.count >= minHotwordStrongFrames
                && strongDensity >= configuration.minHotwordStrongDensity
                && strongStats.maxConsecutive >= minHotwordConsecutiveStrongFrames
            let strength: SpeechStrength = isHotwordEligible ? .strong : .weak
            let lastStrongInCut = (startIdx..<cutIdx).last {
                !Self.isIsolatedClickAt($0, limit: cutIdx, in: refined) && refined[$0].isStrongSpeech
            }
            let emittedTrailingNonSpeech: Int
            if let lastStrongInCut {
                emittedTrailingNonSpeech = durationMS(forFrames: max(0, (cutIdx - 1) - lastStrongInCut))
            } else {
                emittedTrailingNonSpeech = durationMS(forFrames: max(0, cutIdx - startIdx))
            }
            let chunk = flatten(bufferedFrames[startIdx..<cutIdx])
            let chunkDurationMS = (chunk.count * 1_000) / sampleRate
            let zeroPadMS = max(0, 1_000 - chunkDurationMS)

            let remainderFrames = Array(bufferedFrames[cutIdx...])
            let remainderDecisions = Array(bufferedDecisions[cutIdx...])
            resetSegment()
            if !remainderFrames.isEmpty {
                bufferedFrames = remainderFrames
                bufferedDecisions = remainderDecisions
                let refinedRemainder = remainderDecisions.map { classifier.refineDecision($0) }
                let remLimit = refinedRemainder.count
                firstAudibleFrameIndex = (0..<remLimit).first {
                    !Self.isIsolatedClickAt($0, limit: remLimit, in: refinedRemainder)
                        && (refinedRemainder[$0].isWeakAudible || refinedRemainder[$0].isStrongSpeech)
                }
                speechFramesInSegment = (0..<remLimit).filter {
                    !Self.isIsolatedClickAt($0, limit: remLimit, in: refinedRemainder)
                        && refinedRemainder[$0].isStrongSpeech
                }.count
                hasSeenSpeech = speechFramesInSegment > 0
                if hasSeenSpeech, let lastSpeech = (0..<remLimit).last(where: {
                    !Self.isIsolatedClickAt($0, limit: remLimit, in: refinedRemainder)
                        && refinedRemainder[$0].isStrongSpeech
                }) {
                    trailingSilenceFrames = remLimit - 1 - lastSpeech
                }
            }
            return EmittedChunk(
                samples: chunk,
                strength: strength,
                noiseFloorRMS: currentNoise,
                strongFrames: strongStats.count,
                weakFrames: weakCountInCut,
                strongDurationMS: durationMS(forFrames: strongStats.count),
                weakDurationMS: durationMS(forFrames: weakCountInCut),
                trailingNonSpeechMS: emittedTrailingNonSpeech,
                rawTrailingNonSpeechMS: emittedTrailingNonSpeech + zeroPadMS,
                gateDecision: strength == .strong ? "max_chunk_strong" : "max_chunk_weak",
                classifierName: classifier.classifierName
            )
        }

        return nil
    }

    private static func weakFrameStats(
        in range: Range<Int>,
        decisions: [VoiceActivityFrameDecision]
    ) -> (count: Int, maxConsecutive: Int) {
        var count = 0
        var run = 0
        var maxRun = 0
        for idx in range {
            if !isIsolatedClickAt(idx, limit: range.upperBound, in: decisions)
                && decisions[idx].isWeakAudible {
                count += 1
                run += 1
                if run > maxRun { maxRun = run }
            } else {
                run = 0
            }
        }
        return (count, maxRun)
    }

    private static func strongFrameStats(
        in range: Range<Int>,
        decisions: [VoiceActivityFrameDecision]
    ) -> (count: Int, maxConsecutive: Int) {
        var count = 0
        var run = 0
        var maxRun = 0
        for idx in range {
            if !isIsolatedClickAt(idx, limit: range.upperBound, in: decisions)
                && decisions[idx].isStrongSpeech {
                count += 1
                run += 1
                if run > maxRun { maxRun = run }
            } else {
                run = 0
            }
        }
        return (count, maxRun)
    }

    private static func isIsolatedClickAt(
        _ idx: Int,
        limit: Int,
        in decisions: [VoiceActivityFrameDecision]
    ) -> Bool {
        guard decisions[idx].isClickCandidate else { return false }
        let prevLoud = idx > 0 && decisions[idx - 1].isWeakAudible
        let nextLoud = (idx + 1) < limit && decisions[idx + 1].isWeakAudible
        return !prevLoud && !nextLoud
    }

    private static func countAudibleFrames(
        in range: Range<Int>,
        decisions: [VoiceActivityFrameDecision]
    ) -> Int {
        var count = 0
        for idx in range {
            if !isIsolatedClickAt(idx, limit: range.upperBound, in: decisions)
                && decisions[idx].isWeakAudible {
                count += 1
            }
        }
        return count
    }

    private func resetSegment() {
        bufferedFrames.removeAll(keepingCapacity: true)
        bufferedDecisions.removeAll(keepingCapacity: true)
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
}
