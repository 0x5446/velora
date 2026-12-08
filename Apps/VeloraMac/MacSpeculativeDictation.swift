import Foundation
import Velora
import VeloraMLX
import VeloraQwenASR
import VeloraXASR

/// User-selectable ASR + Speculative Polish architecture mode:
/// - `xasr`: Pure streaming X-ASR + rolling speculative polish (v7 4B/1.7B).
/// - `qwen3Chunked`: Pure pause-chunked (pseudo-streaming) Qwen3-ASR + rolling speculative polish.
/// - `abCompare`: Runs both pure pipelines side-by-side on every dictation and opens
///   a split A/B comparison card so the user can compare quality & latency directly.
enum MacASRArchitectureMode: String, CaseIterable, Identifiable, Sendable {
    case xasr
    case qwen3Chunked
    case abCompare

    var id: String { rawValue }

    static let defaultsKey = "velora.asr.architectureMode.v1"

    var displayName: String {
        switch self {
        case .xasr: return "X-ASR 流式"
        case .qwen3Chunked: return "Qwen3-ASR 分句"
        case .abCompare: return "A/B 分屏对比"
        }
    }

    var shortBadge: String {
        switch self {
        case .xasr: return "X-ASR"
        case .qwen3Chunked: return "Qwen3 分句"
        case .abCompare: return "A/B 对比"
        }
    }

    var descriptionText: String {
        switch self {
        case .xasr:
            return "纯流式 X-ASR 实时识别 + 说话期投机抢跑润色，延迟最低，质量主要靠 v7 润色模型纠错。"
        case .qwen3Chunked:
            return "纯 Qwen3-ASR 按停顿自动分句转写 + 说话期投机抢跑润色，兼顾高精度与分句低延迟。"
        case .abCompare:
            return "同时运行「X-ASR 流式」与「Qwen3-ASR 分句」两套独立方案，松手后左右分屏对比成稿与耗时，并记录你的偏好选择。"
        }
    }

    var needsQwenASR: Bool {
        self != .xasr
    }

    static var current: MacASRArchitectureMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let parsed = MacASRArchitectureMode(rawValue: raw) else {
                return .abCompare
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}

/// Speculative polish & ASR engine settings.
enum MacSpeculativePolishSettings {
    static let enabledKey = "velora.speculativePolish.enabled"
    static let modelProfileKey = SpeculativePolishProfile.defaultsKey
    static let asrModeKey = MacASRArchitectureMode.defaultsKey

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static var asrArchitectureMode: MacASRArchitectureMode {
        get { MacASRArchitectureMode.current }
        set { MacASRArchitectureMode.current = newValue }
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

/// Resident recognizers (X-ASR & optional Qwen3-ASR) and MLX polisher.
final class MacSpeculativeEngines: @unchecked Sendable {
    static let shared = MacSpeculativeEngines()
    static let didChangeNotification = Notification.Name("velora.speculativeEngines.didChange")

    private let lock = NSLock()
    private var loadTask: Task<Void, Never>?
    private var qwenLoadTask: Task<Void, Never>?
    private var recognizer: XASRRecognizer?
    private var qwenASR: Qwen3ASRTranscriber?
    private var polisher: MLXDraftPolisher?
    /// Isolated per-track KV caches used only in A/B comparison mode so Track A
    /// and Track B share model weights without evicting each other's prefix cache.
    private var abPolisherA: (any DraftPolisher)?
    private var abPolisherB: (any DraftPolisher)?
    private var abRoundCounter: Int = 0
    private var loadedProfile: SpeculativePolishProfile?
    private var isReloading = false
    private var isLoadingQwen = false
    private var lastMLXActivityAt: Date = Date()
    private var idleCacheTrimTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?

    static var assetsAvailable: Bool {
        XASRRecognizer.Configuration.resolvedDefault() != nil
            && SpeculativePolishAssets.resolvedModelDirectory(profile: MacSpeculativePolishSettings.modelProfile) != nil
    }

    static var qwenASRAssetsAvailable: Bool {
        Qwen3ASRTranscriber.Configuration.resolvedDefault() != nil
    }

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

    func reloadForCurrentProfile() {
        let targetProfile = MacSpeculativePolishSettings.modelProfile
        let resolvedNext = SpeculativePolishAssets.resolvedModelDirectory(profile: targetProfile)?
            .resolvingSymlinksInPath()
            .standardizedFileURL
        lock.lock()
        let currentResolved = polisher?.configuration.modelDirectory
            .resolvingSymlinksInPath()
            .standardizedFileURL
        if polisher != nil && loadTask == nil && (loadedProfile == targetProfile || (resolvedNext != nil && resolvedNext == currentResolved)) {
            loadedProfile = targetProfile
            lock.unlock()
            postDidChange()
            return
        }
        loadTask?.cancel()
        loadTask = nil
        polisher = nil
        abPolisherA = nil
        abPolisherB = nil
        loadedProfile = nil
        startLoadLocked(profile: targetProfile, clearCacheFirst: true)
        lock.unlock()
    }

    /// Loads or releases Qwen3-ASR live when the user switches the 3-way ASR architecture mode.
    func reloadASRArchitectureMode() {
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        if mode != .abCompare {
            lock.withLock {
                abPolisherA = nil
                abPolisherB = nil
            }
        }
        if mode.needsQwenASR {
            prewarmQwenASRIfNeeded()
        } else {
            lock.withLock {
                qwenLoadTask?.cancel()
                qwenLoadTask = nil
                qwenASR = nil
                isLoadingQwen = false
            }
            MLXDraftPolisher.clearGPUCache()
        }
        postDidChange()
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
                    self.abPolisherA = nil
                    self.abPolisherB = nil
                    self.loadedProfile = targetProfile
                    self.loadTask = nil
                    self.isReloading = false
                    self.lastMLXActivityAt = Date()
                }
                scheduleIdleCacheTrim()
                postDidChange()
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
        guard MacSpeculativePolishSettings.asrArchitectureMode.needsQwenASR else { return }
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
                    if MacSpeculativePolishSettings.asrArchitectureMode.needsQwenASR {
                        self.qwenASR = transcriber
                    }
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                    self.lastMLXActivityAt = Date()
                }
                scheduleIdleCacheTrim()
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

    /// Marks recent MLX GPU usage and schedules a deferred GPU scratch-buffer
    /// trim (~20s after inactivity) to shrink idle memory footprint (~1 GB
    /// saved) without evicting model weights or resident KV prefix caches.
    func recordMLXActivity() {
        lock.withLock {
            lastMLXActivityAt = Date()
        }
        scheduleIdleCacheTrim()
    }

    private func scheduleIdleCacheTrim(delaySeconds: UInt64 = 20) {
        let task = Task.detached(priority: .utility) {
            do {
                try await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            try? await MLXExecutionGate.shared.withExclusiveAccess(priority: .background) {
                MLXDraftPolisher.clearGPUCache()
            }
        }
        lock.withLock {
            idleCacheTrimTask?.cancel()
            idleCacheTrimTask = task
        }
    }

    /// Triggered on Fn-press (recording start). When MLX has been idle long
    /// enough that macOS may have compressed/swapped Metal weight buffers to
    /// SSD, runs minimal 1-token background touches immediately so page-in
    /// overlaps with the user's speaking time instead of stalling key release.
    func wakeIfIdle(thresholdSeconds: TimeInterval = 180) {
        let snapshot: (idleSeconds: TimeInterval, qwen: Qwen3ASRTranscriber?, polisher: MLXDraftPolisher?)? = lock.withLock {
            idleCacheTrimTask?.cancel()
            idleCacheTrimTask = nil
            let idle = Date().timeIntervalSince(lastMLXActivityAt)
            guard idle >= thresholdSeconds, wakeTask == nil else { return nil }
            let needsQwen = MacSpeculativePolishSettings.asrArchitectureMode.needsQwenASR
            return (idle, needsQwen ? qwenASR : nil, polisher)
        }
        guard let snapshot, snapshot.qwen != nil || snapshot.polisher != nil else { return }

        let task = Task.detached(priority: .userInitiated) { [self] in
            defer {
                lock.withLock {
                    wakeTask = nil
                    lastMLXActivityAt = Date()
                }
            }
            let qwenMS: Int
            if let qwen = snapshot.qwen {
                qwenMS = (try? await qwen.wakeTouch()) ?? -1
            } else {
                qwenMS = 0
            }
            let polishMS: Int
            if let polisher = snapshot.polisher {
                polishMS = (try? await polisher.wakeTouch()) ?? -1
            } else {
                polishMS = 0
            }
            await MacLearningDebugLog.log(
                "mlx_wake: idle=\(Int(snapshot.idleSeconds))s qwen=\(qwenMS)ms polish=\(polishMS)ms"
            )
        }
        lock.withLock { wakeTask = task }
    }

    var isLoadingModel: Bool {
        lock.withLock { isReloading }
    }

    var isLoadingQwenASR: Bool {
        lock.withLock { isLoadingQwen }
    }

    var isQwenASRReady: Bool {
        lock.withLock { qwenASR != nil && MacSpeculativePolishSettings.asrArchitectureMode.needsQwenASR }
    }

    var qwenASRDisplayName: String {
        lock.withLock {
            qwenASR?.configuration.shortDisplayName
                ?? Qwen3ASRTranscriber.Configuration.resolvedDefault()?.shortDisplayName
                ?? "Qwen3-ASR"
        }
    }

    var loadedModelName: String? {
        lock.withLock { polisher?.configuration.modelDirectory.resolvingSymlinksInPath().lastPathComponent }
    }

    var activeProfile: SpeculativePolishProfile? {
        lock.withLock { loadedProfile }
    }

    var supportsV6Modes: Bool {
        lock.withLock { polisher?.supportsV6Modes ?? false }
    }

    /// True when dictation should launch the side-by-side A/B comparison session.
    var shouldUseABCompareForDictation: Bool {
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        guard mode == .abCompare else { return false }
        return lock.withLock { recognizer != nil && qwenASR != nil && polisher != nil }
    }

    /// Single-pipeline session (used for `.xasr`, `.qwen3Chunked`, and Translate Step-1).
    func makeSession(
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacSpeculativeSession? {
        let engines = lock.withLock { (recognizer, qwenASR, polisher) }
        guard let xasr = engines.0, let polisher = engines.2 else { return nil }
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        if mode != .xasr, let qwen = engines.1 {
            let chunked = ChunkedQwenASRRecognizer(
                transcriber: qwen,
                onChunkTelemetry: Self.logChunkTelemetry
            )
            let session = MacSpeculativeSession(
                engineLabel: "qwen3_chunked",
                startStream: { chunked.start(sampleRate: 16_000, hotwords: hotwords) },
                acceptSamples: { chunked.accept(samples: $0) },
                finishASR: { await chunked.finish() },
                cancelASR: { chunked.cancel() },
                polisher: polisher,
                context: context,
                onPartial: onPartial
            )
            chunked.setOnTailPending { [weak session] in
                session?.cancelInFlightDraft()
            }
            return session
        }
        return MacSpeculativeSession(
            engineLabel: "xasr",
            startStream: { xasr.start(sampleRate: 16_000, hotwords: hotwords) },
            acceptSamples: { xasr.accept(samples: $0) },
            finishASR: { await xasr.finish() },
            cancelASR: {},
            polisher: polisher,
            context: context,
            onPartial: onPartial
        )
    }

    /// Dual-pipeline side-by-side A/B session comparing pure Streaming X-ASR
    /// against pure Pause-Chunked Qwen3-ASR (both with speculative rolling polish,
    /// isolated KV caches, and alternating release order for fair latency readings).
    func makeABComparisonSession(
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacABComparisonSession? {
        let resolved: (XASRRecognizer, Qwen3ASRTranscriber, any DraftPolisher, any DraftPolisher, MacABSide)? = lock.withLock {
            guard let xasr = recognizer, let qwen = qwenASR, let polisher = polisher else { return nil }
            let pA = abPolisherA ?? polisher.makeIsolatedPolisher()
            let pB = abPolisherB ?? polisher.makeIsolatedPolisher()
            abPolisherA = pA
            abPolisherB = pB
            abRoundCounter += 1
            let firstSide: MacABSide = (abRoundCounter % 2 == 1) ? .trackA : .trackB
            return (xasr, qwen, pA, pB, firstSide)
        }
        guard let (xasr, qwen, polisherA, polisherB, firstSide) = resolved else { return nil }
        return MacABComparisonSession(
            xasr: xasr,
            qwenASR: qwen,
            polisherA: polisherA,
            polisherB: polisherB,
            firstSide: firstSide,
            hotwords: hotwords,
            context: context,
            onPartial: onPartial
        )
    }

    /// Command-mode session (uses pause-chunked Qwen3-ASR when active, else X-ASR).
    func makeCommandSession(
        selection: String,
        hotwords: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacCommandSession? {
        let engines = lock.withLock { (recognizer, qwenASR, polisher) }
        guard let xasr = engines.0, let polisher = engines.2, polisher.supportsV6Modes else { return nil }
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        let chunked = (mode != .xasr ? engines.1.map {
            ChunkedQwenASRRecognizer(transcriber: $0, onChunkTelemetry: Self.logChunkTelemetry)
        } : nil)
        return MacCommandSession(
            xasr: xasr,
            chunkedQwen: chunked,
            polisher: polisher,
            selection: selection,
            hotwords: hotwords,
            onPartial: onPartial
        )
    }

    static let logChunkTelemetry: @Sendable (ChunkedQwenASRRecognizer.ChunkTelemetry) -> Void = { telemetry in
        guard telemetry.wallMS >= 500 || telemetry.gateWaitMS >= 100 || telemetry.stoppedByRepetition else {
            return
        }
        Task {
            await MacLearningDebugLog.log(telemetry.summaryLine)
        }
    }

    /// Step-2 translation on the loaded v6/v7 MLX model (supports live streaming).
    func translate(
        text: String,
        sourceLanguage: String,
        targetLanguage: String,
        terms: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> PolishResult? {
        let polisher = lock.withLock { self.polisher }
        guard let polisher, polisher.supportsV6Modes else { return nil }
        defer { recordMLXActivity() }
        return try await polisher.translateStream(
            text: text,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            terms: terms,
            onPartial: onPartial
        )
    }
}

/// Command-mode dictation backed by either pure X-ASR or pure pause-chunked Qwen3-ASR.
final class MacCommandSession: @unchecked Sendable {
    struct Outcome: Sendable {
        var instruction: String
        var result: CommandResult?
        var failure: String?
        var releaseToTranscriptMS: Int
        var commandMS: Int
    }

    private let acceptSamples: @Sendable ([Float]) -> Void
    private let finishASR: @Sendable () async -> String
    private let cancelASR: @Sendable () -> Void
    private let polisher: MLXDraftPolisher
    private var feeder: Task<Void, Never>?
    let selection: String
    private let lock = NSLock()
    private var released: (at: Date, transcript: Task<String, Never>)?

    init(
        xasr: XASRRecognizer,
        chunkedQwen: ChunkedQwenASRRecognizer?,
        polisher: MLXDraftPolisher,
        selection: String,
        hotwords: [String] = [],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.polisher = polisher
        self.selection = selection
        let events: AsyncStream<StreamingRecognizerEvent>
        if let chunkedQwen {
            self.acceptSamples = { chunkedQwen.accept(samples: $0) }
            self.finishASR = { await chunkedQwen.finish() }
            self.cancelASR = { chunkedQwen.cancel() }
            events = chunkedQwen.start(sampleRate: 16_000, hotwords: hotwords)
        } else {
            self.acceptSamples = { xasr.accept(samples: $0) }
            self.finishASR = { await xasr.finish() }
            self.cancelASR = {}
            events = xasr.start(sampleRate: 16_000, hotwords: hotwords)
        }
        feeder = Task {
            for await event in events {
                switch event {
                case .partial(let t), .confirmed(let t), .endpoint(_, let t):
                    onPartial?(t)
                }
            }
        }
    }

    func accept(_ samples: [Float]) {
        acceptSamples(samples)
    }

    func release() {
        lock.withLock {
            guard released == nil else { return }
            let finishASR = self.finishASR
            released = (Date(), Task { await finishASR() })
        }
    }

    func finish(deadlineMS: Int) async throws -> Outcome {
        release()
        let (releasedAt, transcriptTask) = lock.withLock { released! }
        let instruction = (await transcriptTask.value).trimmingCharacters(in: .whitespacesAndNewlines)
        await feeder?.value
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
        MacSpeculativeEngines.shared.recordMLXActivity()
        return outcome
    }

    func cancel() {
        feeder?.cancel()
        cancelASR()
    }
}

/// Pure single-pipeline speculative dictation session: works identically for
/// either `XASRRecognizer` (streaming) or `ChunkedQwenASRRecognizer` (pause-chunked).
/// Both drive `RollingComposer` speculative polish during speech and verify drafts on release.
final class MacSpeculativeSession: @unchecked Sendable {
    struct Outcome: Sendable {
        var asrEngine: String
        var transcript: String
        var polished: String?
        var failure: String?
        var releaseToTranscriptMS: Int
        var commitMS: Int
        var trace: RollingComposer.Trace?
    }

    let engineLabel: String
    private let acceptSamples: @Sendable ([Float]) -> Void
    private let finishASR: @Sendable () async -> String
    private let cancelASR: @Sendable () -> Void
    private let composer: RollingComposer
    private var feeder: Task<Void, Never>?
    private let lock = NSLock()
    private var released: (at: Date, transcript: Task<String, Never>)?

    init(
        engineLabel: String,
        startStream: () -> AsyncStream<StreamingRecognizerEvent>,
        acceptSamples: @escaping @Sendable ([Float]) -> Void,
        finishASR: @escaping @Sendable () async -> String,
        cancelASR: @escaping @Sendable () -> Void,
        polisher: any DraftPolisher,
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.engineLabel = engineLabel
        self.acceptSamples = acceptSamples
        self.finishASR = finishASR
        self.cancelASR = cancelASR
        let composer = RollingComposer(polisher: polisher, context: context)
        self.composer = composer
        let events = startStream()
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

    func accept(_ samples: [Float]) {
        acceptSamples(samples)
    }

    func release() {
        lock.withLock {
            guard released == nil else { return }
            let finishASR = self.finishASR
            released = (Date(), Task { await finishASR() })
        }
    }

    func finish(deadlineMS: Int) async throws -> Outcome {
        release()
        let (releasedAt, transcriptTask) = lock.withLock { released! }
        let transcript = await transcriptTask.value
        await feeder?.value
        let releaseToTranscriptMS = Self.elapsedMS(since: releasedAt)
        var outcome = Outcome(
            asrEngine: engineLabel,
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
        MacSpeculativeEngines.shared.recordMLXActivity()
        return outcome
    }

    /// Cancels only the currently running speculative draft (if any) without
    /// marking the session committed, freeing `MLXExecutionGate` for higher-priority
    /// tail ASR or peer A/B track completion.
    func cancelInFlightDraft() {
        let composer = composer
        Task { await composer.cancelInFlightDraft() }
    }

    func cancel() {
        feeder?.cancel()
        cancelASR()
        let composer = composer
        Task { await composer.cancel() }
    }

    private static func elapsedMS(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1_000).rounded()))
    }
}

/// Runs Track A (pure Streaming X-ASR + RollingComposer) and Track B (pure
/// Pause-Chunked Qwen3-ASR + RollingComposer) on the exact same live audio stream.
///
/// Fairness guarantees:
/// 1. Each track gets its own isolated KV `DecodeState` (`polisherA` / `polisherB`)
///    sharing the same model weights, so Track A and Track B never evict each other's
///    prefilled prompt/draft cache.
/// 2. Release finish order alternates every round (`firstSide`: A -> B -> A -> B) so
///    neither side systematically enjoys extra background drain time.
final class MacABComparisonSession: @unchecked Sendable {
    let firstSide: MacABSide
    var secondSide: MacABSide { firstSide == .trackA ? .trackB : .trackA }

    private let trackA: MacSpeculativeSession
    private let trackB: MacSpeculativeSession

    init(
        xasr: XASRRecognizer,
        qwenASR: Qwen3ASRTranscriber,
        polisherA: any DraftPolisher,
        polisherB: any DraftPolisher,
        firstSide: MacABSide = .trackA,
        hotwords: [String] = [],
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.firstSide = firstSide
        self.trackA = MacSpeculativeSession(
            engineLabel: "xasr",
            startStream: { xasr.start(sampleRate: 16_000, hotwords: hotwords) },
            acceptSamples: { xasr.accept(samples: $0) },
            finishASR: { await xasr.finish() },
            cancelASR: {},
            polisher: polisherA,
            context: context,
            onPartial: onPartial
        )
        let chunked = ChunkedQwenASRRecognizer(
            transcriber: qwenASR,
            onChunkTelemetry: MacSpeculativeEngines.logChunkTelemetry
        )
        self.trackB = MacSpeculativeSession(
            engineLabel: "qwen3_chunked",
            startStream: { chunked.start(sampleRate: 16_000, hotwords: hotwords) },
            acceptSamples: { chunked.accept(samples: $0) },
            finishASR: { await chunked.finish() },
            cancelASR: { chunked.cancel() },
            polisher: polisherB,
            context: context,
            onPartial: nil
        )
        let trackBRef = self.trackB
        chunked.setOnTailPending { [weak trackBRef] in
            trackBRef?.cancelInFlightDraft()
        }
    }

    func accept(_ samples: [Float]) {
        trackA.accept(samples)
        trackB.accept(samples)
    }

    /// Starts release on whichever track is scheduled first this round, while
    /// immediately cancelling any in-flight speculative draft on the second track
    /// so it yields `MLXExecutionGate` without blocking `firstSide`.
    func releaseFirst() {
        session(for: secondSide).cancelInFlightDraft()
        session(for: firstSide).release()
    }

    func finishFirst(deadlineMS: Int) async throws -> MacSpeculativeSession.Outcome {
        try await session(for: firstSide).finish(deadlineMS: deadlineMS)
    }

    func finishSecond(deadlineMS: Int) async throws -> MacSpeculativeSession.Outcome {
        let second = session(for: secondSide)
        second.release()
        return try await second.finish(deadlineMS: deadlineMS)
    }

    private func session(for side: MacABSide) -> MacSpeculativeSession {
        side == .trackA ? trackA : trackB
    }

    func cancel() {
        trackA.cancel()
        trackB.cancel()
    }
}
