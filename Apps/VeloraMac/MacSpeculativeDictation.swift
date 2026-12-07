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
    static let modelProfileKey = SpeculativePolishProfile.defaultsKey

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static var modelProfile: SpeculativePolishProfile {
        get {
            guard let raw = UserDefaults.standard.string(forKey: modelProfileKey),
                  let parsed = SpeculativePolishProfile(rawValue: raw) else {
                return .quality
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: modelProfileKey)
        }
    }
}

/// The resident recognizer and polisher, loaded once in the background.
/// Sessions are offered only after both finished loading; until then (or if
/// loading failed) dictation uses the legacy pipeline.
final class MacSpeculativeEngines: @unchecked Sendable {
    static let shared = MacSpeculativeEngines()
    static let didChangeNotification = Notification.Name("velora.speculativeEngines.didChange")

    private let lock = NSLock()
    private var loadTask: Task<Void, Never>?
    private var recognizer: XASRRecognizer?
    private var polisher: MLXDraftPolisher?
    private var loadedProfile: SpeculativePolishProfile?
    private var isReloading = false

    /// Both models are installed (file checks only, nothing is loaded).
    static var assetsAvailable: Bool {
        XASRRecognizer.Configuration.resolvedDefault() != nil
            && SpeculativePolishAssets.resolvedModelDirectory(profile: MacSpeculativePolishSettings.modelProfile) != nil
    }

    /// Loads X-ASR and the polisher for the currently selected profile, then prefills the system prompt.
    /// Idempotent for the same profile; after a failed load the next call retries.
    func prewarm() {
        let targetProfile = MacSpeculativePolishSettings.modelProfile
        lock.lock()
        let alreadyLoaded = polisher != nil && loadedProfile == targetProfile && loadTask == nil
        if alreadyLoaded || loadTask != nil {
            lock.unlock()
            return
        }
        startLoadLocked(profile: targetProfile)
        lock.unlock()
    }

    /// Hot-swaps the MLX polish model to match `MacSpeculativePolishSettings.modelProfile`
    /// without restarting the app or reloading X-ASR. Releases the old model's
    /// weights and GPU cache first so 4B + 1.7B never sit resident simultaneously.
    func reloadForCurrentProfile() {
        let targetProfile = MacSpeculativePolishSettings.modelProfile
        lock.lock()
        if polisher != nil && loadedProfile == targetProfile && loadTask == nil {
            lock.unlock()
            return
        }
        loadTask?.cancel()
        loadTask = nil
        polisher = nil
        loadedProfile = nil
        startLoadLocked(profile: targetProfile, clearCacheFirst: true)
        lock.unlock()
    }

    private func startLoadLocked(profile targetProfile: SpeculativePolishProfile, clearCacheFirst: Bool = false) {
        isReloading = true
        postDidChange()
        let existingRecognizer = recognizer
        loadTask = Task.detached(priority: .utility) { [self] in
            do {
                if clearCacheFirst {
                    MLXDraftPolisher.clearGPUCache()
                }
                guard let asrConfiguration = XASRRecognizer.Configuration.resolvedDefault(),
                      let polishConfiguration = MLXDraftPolisher.Configuration.resolvedDefault(profile: targetProfile) else {
                    await MacLearningDebugLog.log("speculative: models missing for profile=\(targetProfile.rawValue), legacy path stays active")
                    lock.withLock {
                        loadTask = nil
                        isReloading = false
                    }
                    postDidChange()
                    return
                }
                let loadedRecognizer: XASRRecognizer
                if let existingRecognizer {
                    loadedRecognizer = existingRecognizer
                } else {
                    loadedRecognizer = try XASRRecognizer(configuration: asrConfiguration)
                }
                try Task.checkCancellation()
                let nextPolisher = MLXDraftPolisher(configuration: polishConfiguration)
                let start = Date()
                try await nextPolisher.prewarm()
                try Task.checkCancellation()
                let resolvedName = polishConfiguration.modelDirectory.resolvingSymlinksInPath().lastPathComponent
                await MacLearningDebugLog.log(
                    "speculative: ready profile=\(targetProfile.rawValue) model=\(resolvedName) prewarm=\(Int(Date().timeIntervalSince(start) * 1_000))ms"
                )
                lock.withLock {
                    self.recognizer = loadedRecognizer
                    self.polisher = nextPolisher
                    self.loadedProfile = targetProfile
                    self.loadTask = nil
                    self.isReloading = false
                }
                postDidChange()
            } catch is CancellationError {
                lock.withLock {
                    if loadTask?.isCancelled == true {
                        isReloading = false
                    }
                }
            } catch {
                await MacLearningDebugLog.log("speculative: load failed profile=\(targetProfile.rawValue) error=\(error)")
                lock.withLock {
                    loadTask = nil
                    isReloading = false
                }
                postDidChange()
            }
        }
    }

    private func postDidChange() {
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    /// True while a model load or profile switch is in flight.
    var isLoadingModel: Bool {
        lock.withLock { isReloading }
    }

    /// Name of the loaded polish model directory (resolved through symlink for observability), or nil while loading.
    var loadedModelName: String? {
        lock.withLock { polisher?.configuration.modelDirectory.resolvingSymlinksInPath().lastPathComponent }
    }

    /// Profile currently resident in memory, or nil while loading.
    var activeProfile: SpeculativePolishProfile? {
        lock.withLock { loadedProfile }
    }

    /// True when the loaded MLX model carries `velora_format.txt = v6` and thus
    /// supports v6 translate and command modes in-process.
    var supportsV6Modes: Bool {
        lock.withLock { polisher?.supportsV6Modes ?? false }
    }

    /// A new dictation / two-step-translate session, or nil while the engines are not ready.
    func makeSession(
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacSpeculativeSession? {
        let engines = lock.withLock { (recognizer, polisher) }
        guard let recognizer = engines.0, let polisher = engines.1 else { return nil }
        return MacSpeculativeSession(
            recognizer: recognizer,
            polisher: polisher,
            hotwords: hotwords,
            context: context,
            onPartial: onPartial
        )
    }

    /// A new command-mode session (streaming X-ASR while speaking, then v6 command call on release).
    func makeCommandSession(
        selection: String,
        hotwords: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacCommandSession? {
        let engines = lock.withLock { (recognizer, polisher) }
        guard let recognizer = engines.0, let polisher = engines.1, polisher.supportsV6Modes else { return nil }
        return MacCommandSession(
            recognizer: recognizer,
            polisher: polisher,
            selection: selection,
            hotwords: hotwords,
            onPartial: onPartial
        )
    }

    /// Step-2 translation on the loaded v6 MLX model (supports live streaming). Returns nil when not ready or not v6.
    func translate(
        text: String,
        sourceLanguage: String,
        targetLanguage: String,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> PolishResult? {
        let polisher = lock.withLock { self.polisher }
        guard let polisher, polisher.supportsV6Modes else { return nil }
        return try await polisher.translateStream(
            text: text,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            onPartial: onPartial
        )
    }
}

/// One command-mode dictation: streams X-ASR during speech (no rolling dictate
/// polish), then runs the v6 command prompt against the captured selection.
final class MacCommandSession: @unchecked Sendable {
    struct Outcome: Sendable {
        var instruction: String
        var result: CommandResult?
        var failure: String?
        var releaseToTranscriptMS: Int
        var commandMS: Int
    }

    private let recognizer: XASRRecognizer
    private let polisher: MLXDraftPolisher
    private let feeder: Task<Void, Never>
    let selection: String
    private let lock = NSLock()
    private var released: (at: Date, transcript: Task<String, Never>)?

    init(
        recognizer: XASRRecognizer,
        polisher: MLXDraftPolisher,
        selection: String,
        hotwords: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.recognizer = recognizer
        self.polisher = polisher
        self.selection = selection
        let events = recognizer.start(sampleRate: 16_000, hotwords: hotwords)
        feeder = Task {
            for await event in events {
                switch event {
                case .partial(let text), .confirmed(let text):
                    onPartial?(text)
                case .endpoint(_, let text):
                    onPartial?(text)
                }
            }
        }
    }

    func accept(_ samples: [Float]) {
        recognizer.accept(samples: samples)
    }

    func release() {
        lock.withLock {
            guard released == nil else { return }
            let recognizer = recognizer
            released = (Date(), Task { await recognizer.finish() })
        }
    }

    func finish(deadlineMS: Int) async throws -> Outcome {
        release()
        let (releasedAt, transcriptTask) = lock.withLock { released! }
        let instruction = (await transcriptTask.value).trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseToTranscriptMS = max(0, Int((Date().timeIntervalSince(releasedAt) * 1_000).rounded()))
        var outcome = Outcome(
            instruction: instruction,
            result: nil,
            failure: nil,
            releaseToTranscriptMS: releaseToTranscriptMS,
            commandMS: 0
        )
        guard !instruction.isEmpty else {
            outcome.failure = "empty_instruction"
            return outcome
        }

        let commandStart = Date()
        do {
            let polisher = polisher
            let selection = selection
            if let result = try await DeadlineRunner.run(deadlineMS: deadlineMS, operation: {
                try await polisher.runCommand(selection: selection, instruction: instruction, language: nil)
            }) {
                outcome.result = result
            } else {
                outcome.failure = "deadline:\(deadlineMS)ms"
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            outcome.failure = "error:\(VeloraErrorPresenter.message(for: error))"
        }
        try Task.checkCancellation()
        outcome.commandMS = max(0, Int((Date().timeIntervalSince(commandStart) * 1_000).rounded()))
        return outcome
    }

    func cancel() {
        feeder.cancel()
        // Recognizer utterance is abandoned by the next start(), matching MacSpeculativeSession.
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

    init(
        recognizer: XASRRecognizer,
        polisher: any DraftPolisher,
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.recognizer = recognizer
        let composer = RollingComposer(polisher: polisher, context: context)
        self.composer = composer
        let events = recognizer.start(sampleRate: 16_000, hotwords: hotwords)
        feeder = Task {
            for await event in events {
                switch event {
                case .partial(let text):
                    onPartial?(text)
                case .confirmed(let text):
                    onPartial?(text)
                case .endpoint(_, let text):
                    onPartial?(text)
                    await composer.onEndpoint(text)
                }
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
        feeder.cancel()
        let composer = composer
        Task { await composer.cancel() }
    }

    private static func elapsedMS(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1_000).rounded()))
    }
}
