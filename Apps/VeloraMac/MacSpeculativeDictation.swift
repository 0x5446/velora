import Foundation
import Velora
import VeloraMLX
import VeloraXASR

/// Input-mode speculative path (docs/SPECULATIVE_POLISH_UPGRADE.md §3):
/// in-process X-ASR streaming → RollingComposer → MLXDraftPolisher. On by
/// default; the developer toggle switches input mode back to the legacy
/// SenseVoice + Ollama pipeline. Translate mode always uses the legacy path.
enum MacSpeculativePolishSettings {
    static let enabledKey = "velora.speculativePolish.enabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}

/// The resident recognizer and polisher, loaded once in the background.
/// Sessions are offered only after both finished loading; until then (or if
/// loading failed) dictation uses the legacy pipeline.
final class MacSpeculativeEngines: @unchecked Sendable {
    static let shared = MacSpeculativeEngines()

    private let lock = NSLock()
    private var loadTask: Task<Void, Never>?
    private var recognizer: XASRRecognizer?
    private var polisher: MLXDraftPolisher?

    /// Both models are installed (file checks only, nothing is loaded).
    static var assetsAvailable: Bool {
        XASRRecognizer.Configuration.resolvedDefault() != nil
            && SpeculativePolishAssets.resolvedModelDirectory() != nil
    }

    /// Loads X-ASR and the polisher, then prefills the system prompt.
    /// Idempotent; after a failed load the next call retries.
    func prewarm() {
        lock.lock()
        defer { lock.unlock() }
        guard loadTask == nil else { return }
        loadTask = Task.detached(priority: .utility) { [self] in
            do {
                guard let asrConfiguration = XASRRecognizer.Configuration.resolvedDefault(),
                      let polishConfiguration = MLXDraftPolisher.Configuration.resolvedDefault() else {
                    await MacLearningDebugLog.log("speculative: models missing, legacy path stays active")
                    lock.withLock { loadTask = nil }
                    return
                }
                let recognizer = try XASRRecognizer(configuration: asrConfiguration)
                let polisher = MLXDraftPolisher(configuration: polishConfiguration)
                let start = Date()
                try await polisher.prewarm()
                await MacLearningDebugLog.log("speculative: ready, polisher prewarm \(Int(Date().timeIntervalSince(start) * 1_000))ms")
                lock.withLock {
                    self.recognizer = recognizer
                    self.polisher = polisher
                }
            } catch {
                await MacLearningDebugLog.log("speculative: load failed \(error)")
                lock.withLock { loadTask = nil }
            }
        }
    }

    /// A new dictation session, or nil while the engines are not ready.
    func makeSession() -> MacSpeculativeSession? {
        let engines = lock.withLock { (recognizer, polisher) }
        guard let recognizer = engines.0, let polisher = engines.1 else { return nil }
        return MacSpeculativeSession(recognizer: recognizer, polisher: polisher)
    }
}

/// One dictation on the speculative path: recognizer endpoints feed the
/// composer while the user speaks; `finish` is the key release.
final class MacSpeculativeSession: @unchecked Sendable {
    struct Outcome: Sendable {
        /// Final transcript; empty when nothing was recognized.
        var transcript: String
        /// Polished text, nil when the composer failed or missed the deadline.
        var polished: String?
        var failure: String?
        var releaseToTranscriptMS: Int
        var commitMS: Int
        var trace: RollingComposer.Trace?
    }

    private let recognizer: XASRRecognizer
    private let composer: RollingComposer
    private let feeder: Task<Void, Never>
    private let lock = NSLock()
    private var released: (at: Date, transcript: Task<String, Never>)?

    init(recognizer: XASRRecognizer, polisher: any DraftPolisher) {
        self.recognizer = recognizer
        let composer = RollingComposer(polisher: polisher)
        self.composer = composer
        let events = recognizer.start(sampleRate: 16_000)
        feeder = Task {
            for await event in events {
                if case .endpoint(_, let text) = event { await composer.onEndpoint(text) }
            }
        }
    }

    /// 16 kHz mono frames from `MacAudioCaptureService` (audio thread).
    func accept(_ samples: [Float]) {
        recognizer.accept(samples: samples)
    }

    /// Key release, right after the capture service delivered its last
    /// frames: ends recognizer input now, so the tail decodes while the
    /// pipeline is still being set up. Idempotent.
    func release() {
        lock.withLock {
            guard released == nil else { return }
            let recognizer = recognizer
            released = (Date(), Task { await recognizer.finish() })
        }
    }

    /// Final transcript and committed polish. Never throws for engine
    /// failures: those come back as `failure` so the caller can fall back.
    /// Throws only when the calling task is cancelled.
    func finish(deadlineMS: Int) async throws -> Outcome {
        release()
        let (releasedAt, transcriptTask) = lock.withLock { released! }
        let transcript = await transcriptTask.value
        await feeder.value
        let releaseToTranscriptMS = Self.elapsedMS(since: releasedAt)
        var outcome = Outcome(
            transcript: transcript,
            failure: nil,
            releaseToTranscriptMS: releaseToTranscriptMS,
            commitMS: 0
        )
        guard !transcript.isEmpty else {
            await composer.cancel()
            outcome.failure = "empty_transcript"
            return outcome
        }

        let commitStart = Date()
        do {
            let composer = composer
            if let output = try await DeadlineRunner.run(deadlineMS: deadlineMS, operation: {
                try await composer.commit(transcript)
            }) {
                outcome.polished = output.text
                outcome.trace = output.trace
            } else {
                await composer.cancel()
                outcome.failure = "deadline:\(deadlineMS)ms"
            }
        } catch is CancellationError {
            await composer.cancel()
            throw CancellationError()
        } catch {
            outcome.failure = "error:\(VeloraErrorPresenter.message(for: error))"
        }
        try Task.checkCancellation()
        outcome.commitMS = Self.elapsedMS(since: commitStart)
        if outcome.trace == nil {
            outcome.trace = await composer.currentTrace
        }
        return outcome
    }

    /// Recording cancelled: stop regenerations. The recognizer utterance is
    /// left open on purpose — the next session's `start` abandons it, whereas
    /// a late `finish()` here could end that next session instead.
    func cancel() {
        let composer = composer
        Task { await composer.cancel() }
    }

    private static func elapsedMS(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1_000).rounded()))
    }
}
