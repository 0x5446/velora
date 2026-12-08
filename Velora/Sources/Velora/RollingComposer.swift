import Foundation

/// Endpoint-driven regeneration scheduler (paper §3): every recognizer
/// endpoint that adds words re-polishes the whole confirmed transcript; the
/// previous output is the draft; a running regeneration is cancelled only when
/// a newer endpoint supersedes it; `commit` (key release) produces the final text.
///
/// At most one regeneration is in flight: a superseding one first waits for
/// the cancelled one to stop (it stops between decoding rounds), so the
/// polisher is never used concurrently.
public actor RollingComposer {
    public struct EndpointRecord: Sendable, Codable, Equatable {
        /// Milliseconds since the composer was created.
        public var atMS: Int
        public var characters: Int
        /// False when the endpoint added only punctuation/whitespace (or nothing).
        public var started: Bool
    }

    public struct Trace: Sendable, Codable, Equatable {
        public var endpoints: [EndpointRecord] = []
        public var started = 0
        public var cancelled = 0
        public var finished = 0
        public var failed = 0
        /// How the committed text was obtained: "reused" (a finished
        /// regeneration already covered the final transcript), "awaited" (the
        /// in-flight one did), or "regenerated" (final regeneration at commit).
        public var finalSource = ""
        /// Commit call to polished text ready.
        public var finalWallMS = 0
        /// Stats of the regeneration whose output was committed.
        public var finalStats: PolishStats?
    }

    public struct Output: Sendable, Equatable {
        public var text: String
        public var tokens: [Int]
        public var trace: Trace
    }

    private struct Finished {
        var id: Int
        var transcript: String
        var result: PolishResult
    }

    private struct InFlight {
        var id: Int
        var transcript: String
        var task: Task<PolishResult, Error>
    }

    private let polisher: any DraftPolisher
    private let context: PolishContext
    private let clock = ContinuousClock()
    private let origin: ContinuousClock.Instant
    private var trace = Trace()
    private var nextID = 0
    private var lastStartedKey: String?
    private var latest: Finished?
    private var inFlight: InFlight?
    private var recorded = Set<Int>()
    private var committed = false

    public init(polisher: any DraftPolisher, context: PolishContext = PolishContext()) {
        self.polisher = polisher
        self.context = context
        self.origin = ContinuousClock.now
    }

    /// Recognizer endpoint with the full confirmed transcript.
    public func onEndpoint(_ transcript: String) {
        guard !committed else { return }
        let key = Self.contentKey(transcript)
        let starts = !key.isEmpty && key != lastStartedKey
        trace.endpoints.append(EndpointRecord(atMS: elapsedMS(since: origin), characters: transcript.count, started: starts))
        guard starts else { return }
        lastStartedKey = key
        start(transcript)
    }

    /// Key release: returns the polished text for `finalTranscript`. Throws when
    /// the final regeneration fails or the calling task is cancelled.
    public func commit(_ finalTranscript: String) async throws -> Output {
        committed = true
        let commitStart = clock.now
        defer { trace.finalWallMS = elapsedMS(since: commitStart) }

        if let running = inFlight {
            if running.transcript == finalTranscript {
                if let result = try await awaitInFlight(running), latest?.id == running.id {
                    return finish(result, source: "awaited", since: commitStart)
                }
            } else {
                running.task.cancel()
                _ = try await awaitInFlight(running)
            }
        }
        if let latest, latest.transcript == finalTranscript {
            return finish(latest.result, source: "reused", since: commitStart)
        }

        nextID += 1
        let id = nextID
        trace.started += 1
        do {
            let result = try await MLXExecutionGate.$currentPriority.withValue(.interactive) {
                try await polisher.polish(transcript: finalTranscript, draft: latest?.result.tokens, context: context)
            }
            recorded.insert(id)
            trace.finished += 1
            return finish(result, source: "regenerated", since: commitStart)
        } catch {
            recorded.insert(id)
            if error is CancellationError { trace.cancelled += 1 } else { trace.failed += 1 }
            throw error
        }
    }

    /// Abandons all work (e.g. the dictation was cancelled or timed out).
    public func cancel() {
        committed = true
        inFlight?.task.cancel()
    }

    /// Cancels only the currently running speculative background draft without
    /// marking the composer committed and while keeping any already-finished
    /// `latest` draft intact for subsequent `commit(_:)` reuse.
    /// Used when key release triggers higher-priority GPU work (e.g. final tail
    /// ASR or the peer A/B track finishing first) so stale drafts yield the GPU.
    public func cancelInFlightDraft() {
        guard !committed else { return }
        inFlight?.task.cancel()
    }

    public var currentTrace: Trace { trace }

    /// Transcript content without punctuation and whitespace: endpoints that
    /// leave it unchanged do not start a regeneration.
    public static func contentKey(_ transcript: String) -> String {
        let ignored = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        return String(String.UnicodeScalarView(transcript.unicodeScalars.filter { !ignored.contains($0) }))
    }

    // MARK: - Private

    private func start(_ transcript: String) {
        let previous = inFlight?.task
        previous?.cancel()
        nextID += 1
        let id = nextID
        let draft = latest?.result.tokens
        let polisher = polisher
        let context = context
        let task = Task {
            if let previous { _ = await previous.result }
            try Task.checkCancellation()
            return try await polisher.polish(transcript: transcript, draft: draft, context: context)
        }
        inFlight = InFlight(id: id, transcript: transcript, task: task)
        trace.started += 1
        Task { [weak self] in
            let result = await task.result
            await self?.record(id: id, transcript: transcript, result: result)
        }
    }

    /// Waits for an in-flight regeneration (cancelling it if the caller is
    /// cancelled) and records its outcome. Returns its result on success.
    private func awaitInFlight(_ running: InFlight) async throws -> PolishResult? {
        let result = await withTaskCancellationHandler {
            await running.task.result
        } onCancel: {
            running.task.cancel()
        }
        record(id: running.id, transcript: running.transcript, result: result)
        try Task.checkCancellation()
        return try? result.get()
    }

    /// Idempotent: the completion observer and `commit` may both report a task.
    private func record(id: Int, transcript: String, result: Result<PolishResult, Error>) {
        if inFlight?.id == id { inFlight = nil }
        guard recorded.insert(id).inserted else { return }
        switch result {
        case .success(let output):
            trace.finished += 1
            if (latest?.id ?? 0) < id {
                latest = Finished(id: id, transcript: transcript, result: output)
            }
        case .failure(let error):
            if error is CancellationError { trace.cancelled += 1 } else { trace.failed += 1 }
        }
    }

    private func finish(_ result: PolishResult, source: String, since commitStart: ContinuousClock.Instant) -> Output {
        trace.finalSource = source
        trace.finalWallMS = elapsedMS(since: commitStart)
        trace.finalStats = result.stats
        return Output(text: result.text, tokens: result.tokens, trace: trace)
    }

    private func elapsedMS(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: clock.now)
        return Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
