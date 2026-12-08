#if os(macOS)
import Foundation
import Velora

/// Pseudo-streaming (pause-chunked) recognizer powered purely by native Swift MLX
/// `Qwen3-ASR`. Conforms to the exact same `StreamingRecognizer` contract as
/// `XASRRecognizer`, so it plugs directly into `RollingComposer` for speculative
/// rolling polish during speech.
///
/// While speaking:
/// - `AudioPauseSegmenter` detects natural sentence pauses (~450 ms silence after
///   >=0.9s speech, or a quiet-dip safety cut at 12s of nonstop speech).
/// - Each completed chunk is transcribed immediately by `Qwen3ASRTranscriber`,
///   appended to `StreamingTranscript`, and emitted as `.confirmed` + `.endpoint`,
///   triggering speculative rolling polish on `MLXDraftPolisher` during speech.
///
/// On key release (`finish()`):
/// - Flushes only the final un-transcribed tail chunk through `Qwen3-ASR` (not
///   the entire utterance), appends it, and returns the full transcript.
public final class ChunkedQwenASRRecognizer: StreamingRecognizer, @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        public var chunkCount: Int = 0
        public var tailASRMS: Int = 0
        public var totalChunkASRMS: Int = 0
    }

    private enum WorkItem: Sendable {
        case chunk([Float])
        case finish([Float]?, CheckedContinuation<String, Never>)
    }

    private final class Session: @unchecked Sendable {
        var segmenter: AudioPauseSegmenter
        let hotwords: [String]
        let eventsContinuation: AsyncStream<StreamingRecognizerEvent>.Continuation
        let workContinuation: AsyncStream<WorkItem>.Continuation
        var workerTask: Task<Void, Never>?
        var finished = false
        var stats = Stats()

        init(
            segmenter: AudioPauseSegmenter,
            hotwords: [String],
            eventsContinuation: AsyncStream<StreamingRecognizerEvent>.Continuation,
            workContinuation: AsyncStream<WorkItem>.Continuation
        ) {
            self.segmenter = segmenter
            self.hotwords = hotwords
            self.eventsContinuation = eventsContinuation
            self.workContinuation = workContinuation
        }
    }

    public let transcriber: Qwen3ASRTranscriber
    public let segmenterConfiguration: AudioPauseSegmenter.Configuration
    private let lock = NSLock()
    private var session: Session?
    private var lastCompletedStats = Stats()

    public init(
        transcriber: Qwen3ASRTranscriber,
        segmenterConfiguration: AudioPauseSegmenter.Configuration = .init()
    ) {
        self.transcriber = transcriber
        self.segmenterConfiguration = segmenterConfiguration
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
        let nextSession = Session(
            segmenter: AudioPauseSegmenter(configuration: config),
            hotwords: hotwords,
            eventsContinuation: eventsContinuation,
            workContinuation: workContinuation
        )

        let transcriber = self.transcriber
        let lock = self.lock
        nextSession.workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            var transcript = StreamingTranscript()
            for await item in workStream {
                if Task.isCancelled { break }
                switch item {
                case .chunk(let samples):
                    let t0 = Date()
                    do {
                        let res = try await transcriber.transcribe(samples: samples, hotwords: hotwords)
                        let ms = max(0, Int((Date().timeIntervalSince(t0) * 1_000).rounded()))
                        let cleaned = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
                case .finish(let tailSamples, let done):
                    let t0 = Date()
                    var tailText = ""
                    if let tailSamples, !tailSamples.isEmpty {
                        do {
                            let res = try await transcriber.transcribe(samples: tailSamples, hotwords: hotwords)
                            tailText = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
                        if tailSamples != nil && !(tailSamples?.isEmpty ?? true) {
                            nextSession.stats.chunkCount += 1
                            nextSession.stats.totalChunkASRMS += tailMS
                        }
                        self?.lastCompletedStats = nextSession.stats
                        if self?.session === nextSession {
                            self?.session = nil
                        }
                    }
                    eventsContinuation.finish()
                    done.resume(returning: final)
                    return
                }
            }
            eventsContinuation.finish()
        }

        let previous: Session? = lock.withLock {
            let old = self.session
            self.session = nextSession
            return old
        }
        if let previous {
            abandon(previous)
        }
        return events
    }

    public func accept(samples: [Float]) {
        guard !samples.isEmpty else { return }
        let emitted: (Session, [[Float]])? = lock.withLock {
            guard let session, !session.finished else { return nil }
            let chunks = session.segmenter.accept(samples)
            return chunks.isEmpty ? nil : (session, chunks)
        }
        guard let (session, chunks) = emitted else { return }
        for chunk in chunks {
            session.workContinuation.yield(.chunk(chunk))
        }
    }

    public func finish() async -> String {
        let active: (Session, [Float]?)? = lock.withLock {
            guard let session, !session.finished else { return nil }
            session.finished = true
            let tail = session.segmenter.finish()
            return (session, tail)
        }
        guard let (session, tail) = active else { return "" }
        return await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            session.workContinuation.yield(.finish(tail, done))
            session.workContinuation.finish()
        }
    }

    public func cancel() {
        let active: Session? = lock.withLock {
            let old = self.session
            self.session = nil
            return old
        }
        if let active {
            abandon(active)
        }
    }

    private func abandon(_ session: Session) {
        session.finished = true
        session.workContinuation.finish()
        session.workerTask?.cancel()
        session.eventsContinuation.finish()
    }
}
#endif
