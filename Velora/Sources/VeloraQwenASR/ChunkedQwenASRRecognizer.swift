#if os(macOS)
import Foundation
import Velora

/// Pseudo-streaming (pause-chunked) recognizer powered purely by native Swift MLX
/// `Qwen3-ASR`. Conforms to the exact same `StreamingRecognizer` contract as
/// `XASRRecognizer`, so it plugs directly into `RollingComposer` for speculative
/// rolling polish during speech.
///
/// While speaking:
/// - `SpeechSegmenter` (backed by a pluggable `VoiceActivityClassifier`, e.g.,
///   pure-Swift `EnergyActivityClassifier` or neural `SileroVADClassifier`)
///   runs on a dedicated serial queue off the audio callback thread and cuts
///   speech at natural pauses (~550 ms silence after >=1.0s speech, 1.5s long
///   pause for short phrases, or a quiet-dip safety cut at 12s nonstop speech).
/// - Each completed chunk is transcribed immediately by `Qwen3ASRTranscriber`,
///   appended to `StreamingTranscript`, and emitted as `.confirmed` + `.endpoint`,
///   triggering speculative rolling polish on `MLXDraftPolisher` during speech.
///
/// On key release (`finish()`):
/// - Flushes only the final un-transcribed tail chunk through `Qwen3-ASR` (not
///   the entire utterance), appends it, and returns the full transcript.
public final class ChunkedQwenASRRecognizer: StreamingRecognizer, @unchecked Sendable {
    public struct ChunkTelemetry: Sendable, Equatable {
        public var isTail: Bool
        public var isWeak: Bool
        public var audioSeconds: Double
        public var wallMS: Int
        public var gateWaitMS: Int
        public var melMS: Int
        public var encodeMS: Int
        public var prefillMS: Int
        public var decodeMS: Int
        public var generatedTokens: Int
        public var effectiveMaxTokens: Int
        public var stoppedByRepetition: Bool
        public var language: String?
        public var isNoSpeech: Bool
        public var droppedAsEcho: Bool
        public var strippedTrailingEcho: Bool
        public var retriedWithoutHotwords: Bool
        public var usedHotwords: Bool
        public var noiseFloorRMS: Float?
        public var strongFrames: Int
        public var weakFrames: Int
        public var trailingNonSpeechMS: Int
        public var rawTrailingNonSpeechMS: Int
        public var gateDecision: String
        public var classifierName: String

        public var summaryLine: String {
            let langTag = language ?? (isNoSpeech ? "None" : "nil")
            let nfTag = noiseFloorRMS.map { String(format: "%.4f", $0) } ?? "na"
            return "qwen3_chunk: tail=\(isTail) seg=\(classifierName) gate_dec=\(gateDecision) audio=\(String(format: "%.2f", audioSeconds))s lang=\(langTag) no_speech=\(isNoSpeech) echo_drop=\(droppedAsEcho) echo_strip=\(strippedTrailingEcho) retry_no_hw=\(retriedWithoutHotwords) hw=\(usedHotwords) nf=\(nfTag) sf=\(strongFrames) wf=\(weakFrames) trail_ns=\(trailingNonSpeechMS)ms raw_trail_ns=\(rawTrailingNonSpeechMS)ms wall=\(wallMS)ms gate=\(gateWaitMS)ms mel=\(melMS)ms enc=\(encodeMS)ms prefill=\(prefillMS)ms dec=\(decodeMS)ms tok=\(generatedTokens)/\(effectiveMaxTokens) rep=\(stoppedByRepetition)"
        }
    }

    public struct Stats: Sendable, Equatable {
        public var chunkCount: Int = 0
        public var tailASRMS: Int = 0
        public var totalChunkASRMS: Int = 0
    }

    private enum WorkItem: Sendable {
        case chunk(SpeechSegmenter.EmittedChunk)
        case finish(SpeechSegmenter.EmittedChunk?)
    }

    private final class Session: @unchecked Sendable {
        let segmenter: SpeechSegmenter
        let leaseToken = UUID()
        let finishGate = AsyncFinishGate<String>()
        let hotwords: [String]
        let eventsContinuation: AsyncStream<StreamingRecognizerEvent>.Continuation
        let workContinuation: AsyncStream<WorkItem>.Continuation
        var workerTask: Task<Void, Never>?
        /// Guarded by `lock`: prevents duplicate `finish()` invocations.
        var finishRequested = false
        /// Accessed exclusively on `segmenterQueue`: prevents post-finish/cancel
        /// `accept` calls from touching a finished or pooled classifier.
        var segmenterClosed = false
        var stats = Stats()

        init(
            segmenter: SpeechSegmenter,
            hotwords: [String],
            eventsContinuation: AsyncStream<StreamingRecognizerEvent>.Continuation,
            workContinuation: AsyncStream<WorkItem>.Continuation
        ) {
            self.segmenter = segmenter
            self.hotwords = hotwords
            self.eventsContinuation = eventsContinuation
            self.workContinuation = workContinuation
        }

        deinit {
            VoiceActivityClassifierLeaseRegistry.shared.release(segmenter.classifier, token: leaseToken)
        }
    }

    /// Default shared serial queue keeping VAD/segmentation work off CoreAudio's
    /// real-time tap thread and strictly serializing pooled classifier reuse
    /// across back-to-back sessions.
    public static let defaultSegmenterQueue = DispatchQueue(
        label: "com.velora.qwen3.segmenter",
        qos: .userInitiated
    )

    public let transcriber: Qwen3ASRTranscriber
    public let segmenterConfiguration: AudioPauseSegmenter.Configuration
    public let initialNoiseFloorRMS: Float?
    public let voiceActivityClassifier: (any VoiceActivityClassifier)?
    public let segmenterQueue: DispatchQueue
    public let onChunkTelemetry: (@Sendable (ChunkTelemetry) -> Void)?
    public let onNoiseFloorUpdated: (@Sendable (Float) -> Void)?
    private let lock = NSLock()
    private var onTailPendingHandler: (@Sendable () -> Void)?
    private var session: Session?
    private var lastCompletedStats = Stats()

    public init(
        transcriber: Qwen3ASRTranscriber,
        segmenterConfiguration: AudioPauseSegmenter.Configuration = .init(),
        initialNoiseFloorRMS: Float? = nil,
        voiceActivityClassifier: (any VoiceActivityClassifier)? = nil,
        segmenterQueue: DispatchQueue = ChunkedQwenASRRecognizer.defaultSegmenterQueue,
        onTailPending: (@Sendable () -> Void)? = nil,
        onChunkTelemetry: (@Sendable (ChunkTelemetry) -> Void)? = nil,
        onNoiseFloorUpdated: (@Sendable (Float) -> Void)? = nil
    ) {
        self.transcriber = transcriber
        self.segmenterConfiguration = segmenterConfiguration
        self.initialNoiseFloorRMS = initialNoiseFloorRMS
        self.voiceActivityClassifier = voiceActivityClassifier
        self.segmenterQueue = segmenterQueue
        self.onTailPendingHandler = onTailPending
        self.onChunkTelemetry = onChunkTelemetry
        self.onNoiseFloorUpdated = onNoiseFloorUpdated
    }

    public func setOnTailPending(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { onTailPendingHandler = handler }
    }

    public var latestStats: Stats {
        lock.withLock { session?.stats ?? lastCompletedStats }
    }

    public func start(sampleRate: Int) -> AsyncStream<StreamingRecognizerEvent> {
        start(sampleRate: sampleRate, hotwords: [])
    }

    public func start(sampleRate: Int, hotwords: [String]) -> AsyncStream<StreamingRecognizerEvent> {
        var config = segmenterConfiguration
        config.sampleRate = sampleRate
        let (events, eventsContinuation) = AsyncStream<StreamingRecognizerEvent>.makeStream()
        let (workStream, workContinuation) = AsyncStream<WorkItem>.makeStream()
        let activeClassifier: any VoiceActivityClassifier = self.voiceActivityClassifier
            ?? EnergyActivityClassifier(
                configuration: config.makeEnergyClassifierConfiguration(),
                initialNoiseFloorRMS: initialNoiseFloorRMS
            )
        if sampleRate != activeClassifier.sampleRate {
            fputs("[Velora][ChunkedQwenASR] warning: start(sampleRate: \(sampleRate)) differs from classifier '\(activeClassifier.classifierName)' sampleRate \(activeClassifier.sampleRate)\n", stderr)
        }
        let nextSegmenter = SpeechSegmenter(
            classifier: activeClassifier,
            configuration: config.makeSegmenterConfiguration()
        )
        let nextSession = Session(
            segmenter: nextSegmenter,
            hotwords: hotwords,
            eventsContinuation: eventsContinuation,
            workContinuation: workContinuation
        )

        let transcriber = self.transcriber
        let lock = self.lock
        let onChunkTelemetry = self.onChunkTelemetry
        nextSession.workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                eventsContinuation.finish()
                nextSession.finishGate.resume(returning: "")
            }
            var transcript = StreamingTranscript()
            var chineseChunks = 0
            var englishChunks = 0
            func dominantSessionLanguage() -> String? {
                if chineseChunks >= 2 && chineseChunks > englishChunks { return "Chinese" }
                if englishChunks >= 2 && englishChunks > chineseChunks { return "English" }
                return nil
            }
            for await item in workStream {
                switch item {
                case .chunk(let emittedChunk):
                    if Task.isCancelled { continue }
                    let t0 = Date()
                    do {
                        // Weak-speech chunks still get transcribed so soft tails are
                        // never lost, but with empty hotword context to eliminate
                        // prompt-echo hallucinations when acoustic signal is faint.
                        let effectiveHotwords = emittedChunk.strength == .strong ? hotwords : []
                        var usedHotwords = !effectiveHotwords.isEmpty
                        var res = try await transcriber.transcribe(
                            samples: emittedChunk.samples,
                            hotwords: effectiveHotwords,
                            priority: .speculative
                        )
                        var cleaned = res.isNoSpeech ? "" : res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        var droppedAsEcho = false
                        var strippedTrailingEcho = false
                        var retriedWithoutHotwords = false

                        if !cleaned.isEmpty, !effectiveHotwords.isEmpty {
                            let wholeEcho = ASRDecodeGuard.isHotwordPromptEcho(cleaned, hotwords: effectiveHotwords)
                            let trailingStrip = wholeEcho
                                ? (transcript: "", strippedEcho: false)
                                : ASRDecodeGuard.stripTrailingHotwordPromptEcho(
                                    cleaned,
                                    hotwords: effectiveHotwords,
                                    trailingNonSpeechMS: emittedChunk.rawTrailingNonSpeechMS
                                )
                            if wholeEcho || trailingStrip.strippedEcho {
                                // On speculative mid-chunks, retry once with empty context.
                                // P0-2: Empty-context decode CANNOT echo a prompt — trust any
                                // non-empty retry text unconditionally so real read-aloud terms
                                // are never dropped!
                                retriedWithoutHotwords = true
                                usedHotwords = false
                                let retry = try await transcriber.transcribe(
                                    samples: emittedChunk.samples,
                                    hotwords: [],
                                    priority: .speculative
                                )
                                res = retry
                                let retryText = retry.isNoSpeech ? "" : retry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if retryText.isEmpty {
                                    if trailingStrip.strippedEcho && !trailingStrip.transcript.isEmpty {
                                        cleaned = trailingStrip.transcript
                                        strippedTrailingEcho = true
                                    } else {
                                        cleaned = ""
                                        droppedAsEcho = true
                                    }
                                } else {
                                    cleaned = retryText
                                    strippedTrailingEcho = trailingStrip.strippedEcho
                                }
                            }
                        }
                        if !cleaned.isEmpty,
                           ASRDecodeGuard.shouldDropWeakChunkDecode(
                               isWeak: emittedChunk.strength == .weak,
                               stoppedByRepetition: res.stoppedByRepetition,
                               detectedLanguage: res.language,
                               dominantSessionLanguage: dominantSessionLanguage(),
                               transcript: cleaned,
                               strongDurationMS: emittedChunk.strongDurationMS
                           ) {
                            cleaned = ""
                            droppedAsEcho = true
                        }
                        if !cleaned.isEmpty, emittedChunk.strength == .strong {
                            if res.language == "Chinese" { chineseChunks += 1 }
                            else if res.language == "English" { englishChunks += 1 }
                        }
                        let ms = max(0, Int((Date().timeIntervalSince(t0) * 1_000).rounded()))
                        onChunkTelemetry?(ChunkTelemetry(
                            isTail: false,
                            isWeak: emittedChunk.strength == .weak,
                            audioSeconds: res.audioSeconds,
                            wallMS: ms,
                            gateWaitMS: res.gateWaitMS,
                            melMS: Int(res.melMS.rounded()),
                            encodeMS: Int(res.encodeMS.rounded()),
                            prefillMS: Int(res.prefillMS.rounded()),
                            decodeMS: Int(res.decodeMS.rounded()),
                            generatedTokens: res.generatedTokens.count,
                            effectiveMaxTokens: res.effectiveMaxTokens,
                            stoppedByRepetition: res.stoppedByRepetition,
                            language: res.language,
                            isNoSpeech: res.isNoSpeech,
                            droppedAsEcho: droppedAsEcho,
                            strippedTrailingEcho: strippedTrailingEcho,
                            retriedWithoutHotwords: retriedWithoutHotwords,
                            usedHotwords: usedHotwords,
                            noiseFloorRMS: emittedChunk.noiseFloorRMS,
                            strongFrames: emittedChunk.strongFrames,
                            weakFrames: emittedChunk.weakFrames,
                            trailingNonSpeechMS: emittedChunk.trailingNonSpeechMS,
                            rawTrailingNonSpeechMS: emittedChunk.rawTrailingNonSpeechMS,
                            gateDecision: emittedChunk.gateDecision,
                            classifierName: emittedChunk.classifierName
                        ))
                        lock.withLock {
                            nextSession.stats.chunkCount += 1
                            nextSession.stats.totalChunkASRMS += ms
                        }
                        if !cleaned.isEmpty {
                            let emitted = transcript.endpoint(cleaned)
                            for event in emitted {
                                eventsContinuation.yield(event)
                            }
                        }
                    } catch {
                        fputs("[Velora][ChunkedQwenASR] chunk transcribe failed: \(error)\n", stderr)
                    }
                case .finish(let tailChunk):
                    if Task.isCancelled {
                        nextSession.finishGate.resume(returning: "")
                        return
                    }
                    let t0 = Date()
                    var tailText = ""
                    if let tailChunk, !tailChunk.samples.isEmpty {
                        do {
                            let effectiveHotwords = tailChunk.strength == .strong ? hotwords : []
                            var usedHotwords = !effectiveHotwords.isEmpty
                            var res = try await transcriber.transcribe(
                                samples: tailChunk.samples,
                                hotwords: effectiveHotwords,
                                priority: .interactive
                            )
                            var cleaned = res.isNoSpeech ? "" : res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            var droppedAsEcho = false
                            var strippedTrailingEcho = false
                            var retriedWithoutHotwords = false
                            if !cleaned.isEmpty, !effectiveHotwords.isEmpty {
                                if ASRDecodeGuard.isHotwordPromptEcho(cleaned, hotwords: effectiveHotwords) {
                                    // Whole-tail echo: retry once with empty context and trust
                                    // any non-empty result unconditionally (P0-2).
                                    retriedWithoutHotwords = true
                                    usedHotwords = false
                                    let retry = try await transcriber.transcribe(
                                        samples: tailChunk.samples,
                                        hotwords: [],
                                        priority: .interactive
                                    )
                                    res = retry
                                    let retryText = retry.isNoSpeech ? "" : retry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if retryText.isEmpty {
                                        cleaned = ""
                                        droppedAsEcho = true
                                    } else {
                                        cleaned = retryText
                                    }
                                } else {
                                    // Interactive tail: 0ms deterministic trailing-echo strip
                                    // when acoustic trailing non-speech >= 800ms.
                                    let stripped = ASRDecodeGuard.stripTrailingHotwordPromptEcho(
                                        cleaned,
                                        hotwords: effectiveHotwords,
                                        trailingNonSpeechMS: tailChunk.rawTrailingNonSpeechMS
                                    )
                                    if stripped.strippedEcho {
                                        cleaned = stripped.transcript
                                        strippedTrailingEcho = true
                                    }
                                }
                            }
                            if !cleaned.isEmpty,
                               ASRDecodeGuard.shouldDropWeakChunkDecode(
                                   isWeak: tailChunk.strength == .weak,
                                   stoppedByRepetition: res.stoppedByRepetition,
                                   detectedLanguage: res.language,
                                   dominantSessionLanguage: dominantSessionLanguage(),
                                   transcript: cleaned,
                                   strongDurationMS: tailChunk.strongDurationMS
                               ) {
                                cleaned = ""
                                droppedAsEcho = true
                            }
                            let tailWallMS = max(0, Int((Date().timeIntervalSince(t0) * 1_000).rounded()))
                            onChunkTelemetry?(ChunkTelemetry(
                                isTail: true,
                                isWeak: tailChunk.strength == .weak,
                                audioSeconds: res.audioSeconds,
                                wallMS: tailWallMS,
                                gateWaitMS: res.gateWaitMS,
                                melMS: Int(res.melMS.rounded()),
                                encodeMS: Int(res.encodeMS.rounded()),
                                prefillMS: Int(res.prefillMS.rounded()),
                                decodeMS: Int(res.decodeMS.rounded()),
                                generatedTokens: res.generatedTokens.count,
                                effectiveMaxTokens: res.effectiveMaxTokens,
                                stoppedByRepetition: res.stoppedByRepetition,
                                language: res.language,
                                isNoSpeech: res.isNoSpeech,
                                droppedAsEcho: droppedAsEcho,
                                strippedTrailingEcho: strippedTrailingEcho,
                                retriedWithoutHotwords: retriedWithoutHotwords,
                                usedHotwords: usedHotwords,
                                noiseFloorRMS: tailChunk.noiseFloorRMS,
                                strongFrames: tailChunk.strongFrames,
                                weakFrames: tailChunk.weakFrames,
                                trailingNonSpeechMS: tailChunk.trailingNonSpeechMS,
                                rawTrailingNonSpeechMS: tailChunk.rawTrailingNonSpeechMS,
                                gateDecision: tailChunk.gateDecision,
                                classifierName: tailChunk.classifierName
                            ))
                            tailText = cleaned
                        } catch {
                            fputs("[Velora][ChunkedQwenASR] tail transcribe failed: \(error)\n", stderr)
                        }
                    }
                    let tailMS = max(0, Int((Date().timeIntervalSince(t0) * 1_000).rounded()))
                    for event in transcript.finish(tailText) {
                        eventsContinuation.yield(event)
                    }
                    let final = transcript.confirmed
                    lock.withLock {
                        nextSession.stats.tailASRMS = tailMS
                        if tailChunk != nil && !(tailChunk?.samples.isEmpty ?? true) {
                            nextSession.stats.chunkCount += 1
                            nextSession.stats.totalChunkASRMS += tailMS
                        }
                        self?.lastCompletedStats = nextSession.stats
                        if self?.session === nextSession {
                            self?.session = nil
                        }
                    }
                    eventsContinuation.finish()
                    nextSession.finishGate.resume(returning: final)
                    return
                }
            }
        }

        let previous: Session? = lock.withLock {
            let old = self.session
            if let old {
                old.finishRequested = true
                segmenterQueue.async {
                    old.segmenterClosed = true
                    VoiceActivityClassifierLeaseRegistry.shared.release(
                        old.segmenter.classifier,
                        token: old.leaseToken
                    )
                    old.workContinuation.finish()
                }
            }
            self.session = nextSession
            // Claim classifier lease & reset strictly after closing any prior
            // session and strictly before any accept(samples:) for nextSession so
            // pooled classifiers stay isolated even across multiple recognizer instances.
            segmenterQueue.async {
                if !nextSession.segmenterClosed {
                    VoiceActivityClassifierLeaseRegistry.shared.claim(
                        nextSession.segmenter.classifier,
                        token: nextSession.leaseToken
                    )
                    nextSession.segmenter.reset()
                }
            }
            return old
        }
        if let previous {
            previous.workerTask?.cancel()
            previous.eventsContinuation.finish()
            previous.finishGate.resume(returning: "")
        }
        return events
    }

    public func accept(samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.withLock {
            guard let active = session, !active.finishRequested else { return }
            segmenterQueue.async {
                guard !active.segmenterClosed,
                      VoiceActivityClassifierLeaseRegistry.shared.isOwner(
                          active.segmenter.classifier,
                          token: active.leaseToken
                      ) else {
                    return
                }
                let chunks = active.segmenter.acceptSegments(samples)
                for chunk in chunks {
                    active.workContinuation.yield(.chunk(chunk))
                }
            }
        }
    }

    public func finish() async -> String {
        let onNoiseFloorUpdated = self.onNoiseFloorUpdated
        return await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            let enqueued: Bool = lock.withLock {
                guard let active = session, !active.finishRequested else { return false }
                active.finishRequested = true
                active.finishGate.install(done)
                segmenterQueue.async { [weak self] in
                    guard !active.segmenterClosed,
                          VoiceActivityClassifierLeaseRegistry.shared.isOwner(
                              active.segmenter.classifier,
                              token: active.leaseToken
                          ) else {
                        active.segmenterClosed = true
                        active.workContinuation.finish()
                        active.finishGate.resume(returning: "")
                        return
                    }
                    active.segmenterClosed = true
                    let tail = active.segmenter.finishSegment()
                    let finalNoiseFloor = active.segmenter.currentNoiseFloorRMS
                    VoiceActivityClassifierLeaseRegistry.shared.release(
                        active.segmenter.classifier,
                        token: active.leaseToken
                    )
                    if let finalNoiseFloor {
                        onNoiseFloorUpdated?(finalNoiseFloor)
                    }
                    if let tail, !tail.samples.isEmpty {
                        let handler = self?.lock.withLock { self?.onTailPendingHandler }
                        handler?()
                    }
                    if case .terminated = active.workContinuation.yield(.finish(tail)) {
                        active.finishGate.resume(returning: "")
                        return
                    }
                    active.workContinuation.finish()
                }
                return true
            }
            if !enqueued {
                done.resume(returning: "")
            }
        }
    }

    public func cancel() {
        let active: Session? = lock.withLock {
            guard let old = self.session else { return nil }
            self.session = nil
            old.finishRequested = true
            segmenterQueue.async {
                old.segmenterClosed = true
                VoiceActivityClassifierLeaseRegistry.shared.release(
                    old.segmenter.classifier,
                    token: old.leaseToken
                )
                old.workContinuation.finish()
            }
            return old
        }
        if let active {
            active.workerTask?.cancel()
            active.eventsContinuation.finish()
            active.finishGate.resume(returning: "")
        }
    }
}
#endif
