import Foundation
import Velora
import VeloraMLX
import VeloraQwenASR
import VeloraXASR

/// Input-mode speculative & two-pass hybrid path:
/// - Pass 1 (live HUD captions): in-process X-ASR streaming on CPU
/// - Pass 2 (final high-accuracy ASR on release, when Qwen3-ASR is enabled & installed):
///   native Swift MLX `Qwen3-ASR-0.6B-8bit` on in-memory 16 kHz PCM (skips X-ASR 1.5s tail padding)
/// - Pass 3 (polish / translate / command): resident `MLXDraftPolisher` (v6/v7 4B-6bit or 1.7B-8bit)
/// When Qwen3-ASR is disabled or absent, falls back seamlessly to X-ASR + RollingComposer.
enum MacSpeculativePolishSettings {
    static let enabledKey = "velora.speculativePolish.enabled"
    static let modelProfileKey = SpeculativePolishProfile.defaultsKey
    static let qwenASREnabledKey = "velora.qwenASR.enabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static var isQwenASREnabled: Bool {
        UserDefaults.standard.object(forKey: qwenASREnabledKey) as? Bool ?? true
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

/// The resident recognizer, optional Pass-2 Qwen3-ASR transcriber, and MLX polisher.
/// Loaded once in the background; sessions are offered as soon as X-ASR + polisher
/// finish loading, and automatically upgrade to Two-Pass Hybrid ASR once Qwen3-ASR is warm.
final class MacSpeculativeEngines: @unchecked Sendable {
    static let shared = MacSpeculativeEngines()
    static let didChangeNotification = Notification.Name("velora.speculativeEngines.didChange")

    private let lock = NSLock()
    private var loadTask: Task<Void, Never>?
    private var qwenLoadTask: Task<Void, Never>?
    private var recognizer: XASRRecognizer?
    private var qwenASR: Qwen3ASRTranscriber?
    private var polisher: MLXDraftPolisher?
    private var loadedProfile: SpeculativePolishProfile?
    private var isReloading = false
    private var isLoadingQwen = false

    /// Both core speculative models are installed (file checks only, nothing is loaded).
    static var assetsAvailable: Bool {
        XASRRecognizer.Configuration.resolvedDefault() != nil
            && SpeculativePolishAssets.resolvedModelDirectory(profile: MacSpeculativePolishSettings.modelProfile) != nil
    }

    /// True when local `Qwen3-ASR-0.6B-8bit` MLX weights exist on disk.
    static var qwenASRAssetsAvailable: Bool {
        Qwen3ASRTranscriber.Configuration.resolvedDefault() != nil
    }

    /// Loads X-ASR and the polisher for the currently selected profile, then prefills
    /// the system prompt and warms Qwen3-ASR (if enabled & installed).
    func prewarm() {
        let targetProfile = MacSpeculativePolishSettings.modelProfile
        lock.lock()
        let alreadyLoaded = polisher != nil && loadedProfile == targetProfile && loadTask == nil
        if alreadyLoaded || loadTask != nil {
            lock.unlock()
            if alreadyLoaded {
                prewarmQwenASRIfNeeded()
            }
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

    /// Applies changes to `MacSpeculativePolishSettings.isQwenASREnabled` live.
    func reloadQwenASRSetting() {
        if MacSpeculativePolishSettings.isQwenASREnabled {
            prewarmQwenASRIfNeeded()
        } else {
            lock.withLock {
                qwenLoadTask?.cancel()
                qwenLoadTask = nil
                qwenASR = nil
                isLoadingQwen = false
            }
            MLXDraftPolisher.clearGPUCache()
            postDidChange()
        }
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
                // Sequentially prewarm Pass-2 Qwen3-ASR after polisher prewarm so
                // Metal shader compilation never overlaps.
                prewarmQwenASRIfNeeded()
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

    private func prewarmQwenASRIfNeeded() {
        guard MacSpeculativePolishSettings.isQwenASREnabled else { return }
        guard let config = Qwen3ASRTranscriber.Configuration.resolvedDefault() else { return }
        let shouldStart: Bool = lock.withLock {
            if qwenASR != nil || qwenLoadTask != nil { return false }
            isLoadingQwen = true
            return true
        }
        guard shouldStart else { return }
        postDidChange()

        let task = Task.detached(priority: .utility) { [self] in
            let start = Date()
            do {
                let transcriber = Qwen3ASRTranscriber(configuration: config)
                try await transcriber.prewarm()
                try Task.checkCancellation()
                await MacLearningDebugLog.log(
                    "qwen3-asr: ready model=\(config.modelDirectory.lastPathComponent) prewarm=\(Int(Date().timeIntervalSince(start) * 1_000))ms"
                )
                lock.withLock {
                    if MacSpeculativePolishSettings.isQwenASREnabled {
                        self.qwenASR = transcriber
                    }
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                }
                postDidChange()
            } catch is CancellationError {
                lock.withLock {
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                }
            } catch {
                await MacLearningDebugLog.log("qwen3-asr: load failed error=\(error)")
                lock.withLock {
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                }
                postDidChange()
            }
        }
        lock.withLock { qwenLoadTask = task }
    }

    private func postDidChange() {
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    /// True while a polish model load or profile switch is in flight.
    var isLoadingModel: Bool {
        lock.withLock { isReloading }
    }

    /// True while Pass-2 Qwen3-ASR is loading/prewarming.
    var isLoadingQwenASR: Bool {
        lock.withLock { isLoadingQwen }
    }

    /// True when Pass-2 Qwen3-ASR is resident and active.
    var isQwenASRReady: Bool {
        lock.withLock { qwenASR != nil && MacSpeculativePolishSettings.isQwenASREnabled }
    }

    /// Short display name of the loaded Qwen3-ASR model (e.g. "Qwen3-ASR 1.7B").
    var qwenASRDisplayName: String {
        lock.withLock {
            qwenASR?.configuration.shortDisplayName
                ?? Qwen3ASRTranscriber.Configuration.resolvedDefault()?.shortDisplayName
                ?? "Qwen3-ASR"
        }
    }

    /// Name of the loaded polish model directory (resolved through symlink for observability), or nil while loading.
    var loadedModelName: String? {
        lock.withLock { polisher?.configuration.modelDirectory.resolvingSymlinksInPath().lastPathComponent }
    }

    /// Profile currently resident in memory, or nil while loading.
    var activeProfile: SpeculativePolishProfile? {
        lock.withLock { loadedProfile }
    }

    /// True when the loaded MLX model carries `velora_format.txt = v6` or `v7` and thus
    /// supports translate and command modes in-process.
    var supportsV6Modes: Bool {
        lock.withLock { polisher?.supportsV6Modes ?? false }
    }

    /// A new dictation / two-step-translate session, or nil while the engines are not ready.
    func makeSession(
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacSpeculativeSession? {
        let engines = lock.withLock {
            (recognizer, polisher, MacSpeculativePolishSettings.isQwenASREnabled ? qwenASR : nil)
        }
        guard let recognizer = engines.0, let polisher = engines.1 else { return nil }
        return MacSpeculativeSession(
            recognizer: recognizer,
            qwenASR: engines.2,
            polisher: polisher,
            hotwords: hotwords,
            context: context,
            onPartial: onPartial
        )
    }

    /// A new command-mode session (streaming X-ASR HUD while speaking, then optional
    /// Qwen3-ASR Pass-2 + v6/v7 command call on release).
    func makeCommandSession(
        selection: String,
        hotwords: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacCommandSession? {
        let engines = lock.withLock {
            (recognizer, polisher, MacSpeculativePolishSettings.isQwenASREnabled ? qwenASR : nil)
        }
        guard let recognizer = engines.0, let polisher = engines.1, polisher.supportsV6Modes else { return nil }
        return MacCommandSession(
            recognizer: recognizer,
            qwenASR: engines.2,
            polisher: polisher,
            selection: selection,
            hotwords: hotwords,
            onPartial: onPartial
        )
    }

    /// Step-2 translation on the loaded v6/v7 MLX model (supports live streaming). Returns nil when not ready or not v6/v7.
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

/// One command-mode dictation: streams X-ASR for live HUD captions while speaking,
/// then runs Pass-2 Qwen3-ASR (when ready) + v6/v7 command prompt on release.
final class MacCommandSession: @unchecked Sendable {
    struct Outcome: Sendable {
        var instruction: String
        var result: CommandResult?
        var failure: String?
        var releaseToTranscriptMS: Int
        var commandMS: Int
    }

    /// Max buffered 16 kHz mono audio (120 seconds ≈ 7.6 MB).
    private static let maxBufferedSamples = 16_000 * 120

    private let recognizer: XASRRecognizer
    private let qwenASR: Qwen3ASRTranscriber?
    private let polisher: MLXDraftPolisher
    private let hotwords: [String]
    private var feeder: Task<Void, Never>?
    let selection: String
    private let lock = NSLock()
    private var audioBuffer: [Float] = []
    private var lastXASRText = ""
    private var released: (at: Date, transcript: Task<String, Never>)?

    init(
        recognizer: XASRRecognizer,
        qwenASR: Qwen3ASRTranscriber? = nil,
        polisher: MLXDraftPolisher,
        selection: String,
        hotwords: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.recognizer = recognizer
        self.qwenASR = qwenASR
        self.polisher = polisher
        self.selection = selection
        self.hotwords = hotwords
        if qwenASR != nil {
            self.audioBuffer.reserveCapacity(16_000 * 10)
        }
        let events = recognizer.start(sampleRate: 16_000, hotwords: hotwords)
        let lock = self.lock
        feeder = Task { [weak self] in
            for await event in events {
                let text: String
                switch event {
                case .partial(let t), .confirmed(let t), .endpoint(_, let t):
                    text = t
                }
                if let self, !text.isEmpty {
                    lock.withLock { self.lastXASRText = text }
                }
                onPartial?(text)
            }
        }
    }

    func accept(_ samples: [Float]) {
        recognizer.accept(samples: samples)
        if qwenASR != nil {
            lock.withLock {
                let remaining = Self.maxBufferedSamples - audioBuffer.count
                if remaining > 0 {
                    if samples.count <= remaining {
                        audioBuffer.append(contentsOf: samples)
                    } else {
                        audioBuffer.append(contentsOf: samples.prefix(remaining))
                    }
                }
            }
        }
    }

    func release() {
        lock.withLock {
            guard released == nil else { return }
            if let qwenASR {
                let samples = audioBuffer
                audioBuffer.removeAll(keepingCapacity: false)
                let hotwords = self.hotwords
                let fallbackText = self.lastXASRText
                feeder?.cancel()
                released = (Date(), Task {
                    do {
                        let res = try await qwenASR.transcribe(samples: samples, hotwords: hotwords)
                        let trimmed = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { return trimmed }
                    } catch {
                        await MacLearningDebugLog.log("command qwen3-asr fallback: \(error)")
                    }
                    return fallbackText
                })
            } else {
                let recognizer = recognizer
                released = (Date(), Task { await recognizer.finish() })
            }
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
        feeder?.cancel()
        lock.withLock {
            audioBuffer.removeAll(keepingCapacity: false)
        }
    }
}

/// One dictation on the speculative / two-pass hybrid path:
/// - With Pass-2 Qwen3-ASR active: X-ASR streams live HUD captions on CPU while
///   16 kHz PCM buffers in RAM; on release, Qwen3-ASR transcribes immediately
///   (zero 1.5s tail padding wait!) and passes the clean transcript to MLX polish.
/// - Without Pass-2 Qwen3-ASR: X-ASR endpoints drive rolling MLX regenerations
///   while speaking and `recognizer.finish()` commits with speculative draft reuse.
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

    /// Max buffered 16 kHz mono audio (120 seconds ≈ 7.6 MB).
    private static let maxBufferedSamples = 16_000 * 120

    private let recognizer: XASRRecognizer
    private let qwenASR: Qwen3ASRTranscriber?
    private let composer: RollingComposer
    private let hotwords: [String]
    private var feeder: Task<Void, Never>?
    private let lock = NSLock()
    private var audioBuffer: [Float] = []
    private var lastXASRText = ""
    private var released: (at: Date, transcript: Task<String, Never>)?

    init(
        recognizer: XASRRecognizer,
        qwenASR: Qwen3ASRTranscriber? = nil,
        polisher: any DraftPolisher,
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.recognizer = recognizer
        self.qwenASR = qwenASR
        self.hotwords = hotwords
        let composer = RollingComposer(polisher: polisher, context: context)
        self.composer = composer
        let twoPass = qwenASR != nil
        if twoPass {
            self.audioBuffer.reserveCapacity(16_000 * 15)
        }
        let events = recognizer.start(sampleRate: 16_000, hotwords: hotwords)
        let lock = self.lock
        feeder = Task { [weak self] in
            for await event in events {
                switch event {
                case .partial(let text):
                    if let self, !text.isEmpty { lock.withLock { self.lastXASRText = text } }
                    onPartial?(text)
                case .confirmed(let text):
                    if let self, !text.isEmpty { lock.withLock { self.lastXASRText = text } }
                    onPartial?(text)
                case .endpoint(_, let text):
                    if let self, !text.isEmpty { lock.withLock { self.lastXASRText = text } }
                    onPartial?(text)
                    // Only run rolling MLX polish during speech when Pass-2 Qwen3-ASR
                    // is NOT active (prevents Metal contention & wasted GPU work).
                    if !twoPass {
                        await composer.onEndpoint(text)
                    }
                }
            }
        }
    }

    /// 16 kHz mono frames from `MacAudioCaptureService` (audio thread).
    func accept(_ samples: [Float]) {
        recognizer.accept(samples: samples)
        if qwenASR != nil {
            lock.withLock {
                let remaining = Self.maxBufferedSamples - audioBuffer.count
                if remaining > 0 {
                    if samples.count <= remaining {
                        audioBuffer.append(contentsOf: samples)
                    } else {
                        audioBuffer.append(contentsOf: samples.prefix(remaining))
                    }
                }
            }
        }
    }

    /// Key release, right after the capture service delivered its last
    /// frames: kicks Pass-2 Qwen3-ASR immediately (0 ms tail padding) or
    /// finishes X-ASR streaming. Idempotent.
    func release() {
        lock.withLock {
            guard released == nil else { return }
            if let qwenASR {
                let samples = audioBuffer
                audioBuffer.removeAll(keepingCapacity: false)
                let hotwords = self.hotwords
                let fallbackText = self.lastXASRText
                feeder?.cancel()
                released = (Date(), Task {
                    do {
                        let res = try await qwenASR.transcribe(samples: samples, hotwords: hotwords)
                        let trimmed = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        await MacLearningDebugLog.log(
                            "qwen3-asr: dur=\(String(format: "%.2f", Double(samples.count) / 16_000))s total=\(Int(res.totalMS))ms (mel=\(Int(res.melMS)) enc=\(Int(res.encodeMS)) pre=\(Int(res.prefillMS)) dec=\(Int(res.decodeMS))) lang=\(res.language ?? "-")"
                        )
                        if !trimmed.isEmpty {
                            return trimmed
                        }
                    } catch {
                        await MacLearningDebugLog.log("qwen3-asr failed, falling back to X-ASR: \(error)")
                    }
                    return fallbackText
                })
            } else {
                let recognizer = recognizer
                released = (Date(), Task { await recognizer.finish() })
            }
        }
    }

    /// Final transcript and committed polish. Never throws for engine
    /// failures: those come back as `failure` so the caller can fall back.
    /// Throws only when the calling task is cancelled.
    func finish(deadlineMS: Int) async throws -> Outcome {
        release()
        let (releasedAt, transcriptTask) = lock.withLock { released! }
        let transcript = await transcriptTask.value
        if qwenASR == nil {
            await feeder?.value
        }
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
        // Scale the polish deadline with transcript length so long 30-90s
        // monologues (200-600+ chars) never time out 400ms before 4B finishes
        // and fall back to raw unpolished ASR.
        let effectiveDeadlineMS = max(deadlineMS, min(20_000, 3_000 + transcript.count * 25))
        do {
            let composer = composer
            if let output = try await DeadlineRunner.run(deadlineMS: effectiveDeadlineMS, operation: {
                try await composer.commit(transcript)
            }) {
                outcome.polished = output.text
                outcome.trace = output.trace
            } else {
                await composer.cancel()
                outcome.failure = "deadline:\(effectiveDeadlineMS)ms"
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

    /// Recording cancelled: stop regenerations and release buffered PCM.
    func cancel() {
        feeder?.cancel()
        lock.withLock {
            audioBuffer.removeAll(keepingCapacity: false)
        }
        let composer = composer
        Task { await composer.cancel() }
    }

    private static func elapsedMS(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1_000).rounded()))
    }
}
