import Foundation
import Velora
import VeloraMLX
import VeloraQwenASR
import VeloraSherpaVAD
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
        case .xasr: return MacL10n.tr("asr.mode.xasr")
        case .qwen3Chunked: return MacL10n.tr("asr.mode.qwen3")
        case .abCompare: return MacL10n.tr("asr.mode.ab")
        }
    }

    var shortBadge: String {
        switch self {
        case .xasr: return "X-ASR"
        case .qwen3Chunked: return MacL10n.tr("asr.badge.qwen3")
        case .abCompare: return MacL10n.tr("asr.badge.ab")
        }
    }

    var descriptionText: String {
        switch self {
        case .xasr:
            return MacL10n.tr("asr.desc.xasr")
        case .qwen3Chunked:
            return MacL10n.tr("asr.desc.qwen3")
        case .abCompare:
            return MacL10n.tr("asr.desc.ab")
        }
    }

    var needsQwenASR: Bool {
        self != .xasr
    }

    static var recommendedDefault: MacASRArchitectureMode {
        let rec = VeloraHardwareRecommendation.recommend(languagePreset: MacLanguagePresetSettings.current)
        return rec.prefersQwenASR ? .qwen3Chunked : .xasr
    }

    static var current: MacASRArchitectureMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let parsed = MacASRArchitectureMode(rawValue: raw) else {
                return recommendedDefault
            }
            // Keep developer-only A/B split mode gated behind Developer Mode.
            if parsed == .abCompare && !MacDeveloperModeStore.isEnabledPersisted {
                return recommendedDefault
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
                return VeloraHardwareRecommendation.recommend(
                    languagePreset: MacLanguagePresetSettings.current
                ).polishProfile
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: modelProfileKey)
        }
    }

    static var idleUnloadPolicy: VeloraIdleUnloadPolicy {
        get {
            guard UserDefaults.standard.object(forKey: VeloraIdleUnloadPolicy.defaultsKey) != nil else {
                return VeloraIdleUnloadPolicy.defaultPolicy
            }
            let raw = UserDefaults.standard.integer(forKey: VeloraIdleUnloadPolicy.defaultsKey)
            return VeloraIdleUnloadPolicy(rawValue: raw) ?? VeloraIdleUnloadPolicy.defaultPolicy
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: VeloraIdleUnloadPolicy.defaultsKey)
        }
    }
}

/// Resident recognizers (X-ASR & optional Qwen3-ASR) and MLX polisher.
final class MacSpeculativeEngines: @unchecked Sendable {
    static let shared = MacSpeculativeEngines()
    static let didChangeNotification = Notification.Name("velora.speculativeEngines.didChange")

    private enum VADBackend: Sendable {
        case silero(SileroVADClassifier)
        case dspForced
        case dspFallback(reason: String)
    }

    private let lock = NSLock()
    private var loadTask: Task<Void, Never>?
    private var qwenLoadTask: Task<Void, Never>?
    private var recognizer: XASRRecognizer?
    private var qwenASR: Qwen3ASRTranscriber?
    private var vadBackend: VADBackend?
    private var polisher: MLXDraftPolisher?
    /// Isolated per-track KV caches used only in A/B comparison mode so Track A
    /// and Track B share model weights without evicting each other's prefix cache.
    private var abPolisherA: (any DraftPolisher)?
    private var abPolisherB: (any DraftPolisher)?
    private var abRoundCounter: Int = 0
    private var lastNoiseFloorRMS: Float?
    private var loadedProfile: SpeculativePolishProfile?

    func recordNoiseFloorRMS(_ value: Float) {
        guard value.isFinite, value > 0 else { return }
        lock.withLock {
            lastNoiseFloorRMS = value
        }
    }
    private var isReloading = false
    private var isLoadingQwen = false
    private var qwenPrewarmed = false
    private var qwenLoadGeneration: Int = 0
    private var isWeightsUnloadedForIdle = false
    private var activeSessionCount = 0
    private var lastMLXActivityAt: Date = Date()
    private var idleCacheTrimTask: Task<Void, Never>?
    private var idleWeightUnloadTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?

    private enum EngineError: LocalizedError {
        case polisherUnavailable

        var errorDescription: String? {
            MacL10n.tr("engine.polisher_unavailable")
        }
    }

    /// DraftPolisher proxy used when MLX weights were unloaded for idle (or are
    /// mid-reload): starts prewarm immediately and awaits readiness while X-ASR
    /// continues streaming live speech with zero startup delay.
    private struct LazyReloadingDraftPolisher: DraftPolisher {
        let engines: MacSpeculativeEngines

        func polish(transcript: String, draft: [Int]?) async throws -> PolishResult {
            let polisher = try await engines.waitForPolisherReady()
            return try await polisher.polish(transcript: transcript, draft: draft)
        }

        func polish(transcript: String, draft: [Int]?, context: PolishContext) async throws -> PolishResult {
            let polisher = try await engines.waitForPolisherReady()
            return try await polisher.polish(transcript: transcript, draft: draft, context: context)
        }
    }

    func beginActiveSession() {
        lock.withLock {
            activeSessionCount += 1
            idleWeightUnloadTask?.cancel()
            idleWeightUnloadTask = nil
            idleCacheTrimTask?.cancel()
            idleCacheTrimTask = nil
        }
    }

    func endActiveSession() {
        let shouldReschedule: Bool = lock.withLock {
            activeSessionCount = max(0, activeSessionCount - 1)
            lastMLXActivityAt = Date()
            return activeSessionCount == 0
        }
        if shouldReschedule {
            scheduleIdleCacheTrim()
            scheduleIdleWeightUnload()
        }
    }

    func waitForPolisherReady(timeoutSeconds: TimeInterval = 15) async throws -> MLXDraftPolisher {
        if let existing = lock.withLock({ polisher }) {
            return existing
        }
        prewarm()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            try Task.checkCancellation()
            let state: (MLXDraftPolisher?, Bool) = lock.withLock {
                (polisher, loadTask != nil || isReloading)
            }
            if let ready = state.0 {
                return ready
            }
            if !state.1 {
                throw EngineError.polisherUnavailable
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if let ready = lock.withLock({ polisher }) {
            return ready
        }
        throw EngineError.polisherUnavailable
    }

    static var assetsAvailable: Bool {
        let hasASR = XASRRecognizer.Configuration.resolvedDefault() != nil
            || Qwen3ASRTranscriber.Configuration.resolvedDefault() != nil
        return hasASR
            && SpeculativePolishAssets.resolvedModelDirectory(profile: MacSpeculativePolishSettings.modelProfile) != nil
    }

    static var qwenASRAssetsAvailable: Bool {
        Qwen3ASRTranscriber.Configuration.resolvedDefault() != nil
    }

    private var shouldUseQwenASR: Bool {
        MacSpeculativePolishSettings.asrArchitectureMode.needsQwenASR
            || XASRRecognizer.Configuration.resolvedDefault() == nil
    }

    func prewarm() {
        let targetProfile = MacSpeculativePolishSettings.modelProfile
        lock.lock()
        let alreadyLoaded = polisher != nil && loadedProfile == targetProfile && loadTask == nil
        if alreadyLoaded || loadTask != nil {
            lock.unlock()
            if alreadyLoaded {
                ensureRecognizerLoadedIfPresent()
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

    /// Loads or releases Qwen3-ASR / X-ASR live when the user switches the ASR architecture mode
    /// or installs/deletes an ASR model bundle.
    func reloadASRArchitectureMode() {
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        let resolvedQwenDir = Qwen3ASRTranscriber.Configuration.resolvedDefault()?
            .modelDirectory
            .resolvingSymlinksInPath()
            .standardizedFileURL
        if mode != .abCompare {
            lock.withLock {
                abPolisherA = nil
                abPolisherB = nil
            }
        }
        ensureRecognizerLoadedIfPresent()
        if shouldUseQwenASR {
            let needsReset = lock.withLock { () -> Bool in
                guard let currentQwen = qwenASR else { return false }
                let currentDir = currentQwen.configuration.modelDirectory
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                if resolvedQwenDir == nil || currentDir != resolvedQwenDir {
                    qwenLoadGeneration &+= 1
                    qwenLoadTask?.cancel()
                    qwenLoadTask = nil
                    qwenASR = nil
                    qwenPrewarmed = false
                    isLoadingQwen = false
                    return true
                }
                return false
            }
            if needsReset {
                MLXDraftPolisher.clearGPUCache()
            }
            prewarmQwenASRIfNeeded()
        } else {
            lock.withLock {
                qwenLoadGeneration &+= 1
                qwenLoadTask?.cancel()
                qwenLoadTask = nil
                qwenASR = nil
                qwenPrewarmed = false
                isLoadingQwen = false
            }
            MLXDraftPolisher.clearGPUCache()
        }
        postDidChange()
    }

    private func ensureRecognizerLoadedIfPresent() {
        guard let asrConfig = XASRRecognizer.Configuration.resolvedDefault() else {
            lock.withLock { recognizer = nil }
            return
        }
        let needsLoad = lock.withLock { recognizer == nil }
        guard needsLoad else { return }
        Task.detached(priority: .utility) { [self] in
            if let loaded = try? XASRRecognizer(configuration: asrConfig) {
                lock.withLock {
                    if self.recognizer == nil, XASRRecognizer.Configuration.resolvedDefault() != nil {
                        self.recognizer = loaded
                    }
                }
                postDidChange()
            }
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
                guard let polishConfiguration = MLXDraftPolisher.Configuration.resolvedDefault(profile: targetProfile) else {
                    await MacLearningDebugLog.log("speculative: polisher missing for profile=\(targetProfile.rawValue), legacy path stays active")
                    lock.withLock {
                        loadTask = nil
                        isReloading = false
                    }
                    postDidChange()
                    return
                }
                let hasQwenASRAssets = Qwen3ASRTranscriber.Configuration.resolvedDefault() != nil
                let asrConfiguration = XASRRecognizer.Configuration.resolvedDefault()
                guard asrConfiguration != nil || hasQwenASRAssets else {
                    await MacLearningDebugLog.log("speculative: no ASR model installed for profile=\(targetProfile.rawValue)")
                    lock.withLock {
                        loadTask = nil
                        isReloading = false
                    }
                    postDidChange()
                    return
                }
                let loadedRecognizer: XASRRecognizer?
                if let existingRecognizer {
                    loadedRecognizer = existingRecognizer
                } else if let asrConfiguration {
                    loadedRecognizer = try XASRRecognizer(configuration: asrConfiguration)
                } else {
                    loadedRecognizer = nil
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
                    self.isWeightsUnloadedForIdle = false
                    self.lastMLXActivityAt = Date()
                }
                scheduleIdleCacheTrim()
                scheduleIdleWeightUnload()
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
        guard shouldUseQwenASR else { return }
        guard let config = Qwen3ASRTranscriber.Configuration.resolvedDefault() else { return }
        let launch: (transcriber: Qwen3ASRTranscriber, generation: Int)? = lock.withLock {
            if qwenPrewarmed || qwenLoadTask != nil { return nil }
            let resolvedDir = config.modelDirectory.resolvingSymlinksInPath().standardizedFileURL
            qwenLoadGeneration &+= 1
            let generation = qwenLoadGeneration
            if let existing = qwenASR,
               existing.configuration.modelDirectory.resolvingSymlinksInPath().standardizedFileURL == resolvedDir {
                isLoadingQwen = true
                return (existing, generation)
            }
            let created = Qwen3ASRTranscriber(configuration: config)
            qwenASR = created
            qwenPrewarmed = false
            isLoadingQwen = true
            return (created, generation)
        }
        guard let launch else { return }
        let transcriber = launch.transcriber
        let generation = launch.generation
        postDidChange()

        let task = Task.detached(priority: .utility) { [self] in
            let start = Date()
            do {
                let loadedVAD = await loadVADBackendIfNeeded()
                try await transcriber.prewarm()
                try Task.checkCancellation()
                await MacLearningDebugLog.log(
                    "qwen3-asr: ready model=\(config.modelDirectory.lastPathComponent) prewarm=\(Int(Date().timeIntervalSince(start) * 1_000))ms"
                )
                let stillCurrent: Bool = lock.withLock {
                    if self.vadBackend == nil {
                        self.vadBackend = loadedVAD
                    }
                    guard self.qwenLoadGeneration == generation else { return false }
                    if self.shouldUseQwenASR {
                        self.qwenASR = transcriber
                        self.qwenPrewarmed = true
                    } else if self.qwenASR === transcriber {
                        self.qwenASR = nil
                        self.qwenPrewarmed = false
                    }
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                    self.lastMLXActivityAt = Date()
                    return true
                }
                if stillCurrent {
                    scheduleIdleCacheTrim()
                    postDidChange()
                }
            } catch is CancellationError {
                lock.withLock {
                    guard self.qwenLoadGeneration == generation else { return }
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                }
            } catch {
                await MacLearningDebugLog.log("qwen3-asr: load failed error=\(error)")
                let stillCurrent: Bool = lock.withLock {
                    guard self.qwenLoadGeneration == generation else { return false }
                    if self.qwenASR === transcriber && !self.qwenPrewarmed {
                        self.qwenASR = nil
                    }
                    self.qwenLoadTask = nil
                    self.isLoadingQwen = false
                    return true
                }
                if stillCurrent {
                    postDidChange()
                }
            }
        }
        lock.withLock {
            if qwenLoadGeneration == generation {
                qwenLoadTask = task
            } else {
                task.cancel()
            }
        }
    }

    private func loadVADBackendIfNeeded() async -> VADBackend {
        if let existing = lock.withLock({ vadBackend }) {
            return existing
        }
        let env = ProcessInfo.processInfo.environment
        if env["VELORA_VAD_BACKEND"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "dsp" {
            await MacLearningDebugLog.log("vad: backend=dsp_energy (VELORA_VAD_BACKEND=dsp)")
            return .dspForced
        }
        let threshold = env["VELORA_VAD_THRESHOLD"]
            .flatMap { Float($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ?? SileroVADClassifier.defaultThreshold
        let t0 = Date()
        do {
            let cfg = try SileroVADClassifier.Configuration.bundled(threshold: threshold, environment: env)
            let silero = try SileroVADClassifier(configuration: cfg)
            let ms = max(0, Int((Date().timeIntervalSince(t0) * 1_000).rounded()))
            await MacLearningDebugLog.log(
                "vad: backend=\(silero.classifierName) threshold=\(String(format: "%.2f", threshold)) load=\(ms)ms"
            )
            return .silero(silero)
        } catch {
            let reason = String(describing: error)
            await MacLearningDebugLog.log("vad: backend=dsp_fallback reason=\(reason)")
            return .dspFallback(reason: reason)
        }
    }

    /// Resolves the per-session classifier from the warmed `vadBackend`:
    /// - `.silero`: returns the single pooled `SileroVADClassifier` (0 ms alloc;
    ///   cross-session safety enforced by `VoiceActivityClassifierLeaseRegistry`).
    /// - `.dspForced`: returns `nil` (`ChunkedQwenASRRecognizer` uses `"dsp_energy"`).
    /// - `.dspFallback` / uninitialized: returns a fresh `"dsp_fallback"` energy
    ///   classifier carrying `carriedNoiseFloor` so telemetry stays explicit.
    private func resolveVoiceActivityClassifierLocked(
        carriedNoiseFloor: Float?
    ) -> (any VoiceActivityClassifier)? {
        switch vadBackend {
        case .silero(let pooled):
            return pooled
        case .dspForced:
            return nil
        case .dspFallback, nil:
            return EnergyActivityClassifier(
                initialNoiseFloorRMS: carriedNoiseFloor,
                classifierName: "dsp_fallback"
            )
        }
    }

    private func postDidChange() {
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    /// Marks recent MLX GPU usage and schedules both the deferred GPU scratch
    /// trim (~20s) and the optional idle weight auto-unload timer (default 10m).
    func recordMLXActivity() {
        lock.withLock {
            lastMLXActivityAt = Date()
        }
        scheduleIdleCacheTrim()
        scheduleIdleWeightUnload()
    }

    func rescheduleIdleWeightUnload() {
        scheduleIdleWeightUnload()
        if MacSpeculativePolishSettings.idleUnloadPolicy.timeoutSeconds == nil && isIdleUnloaded {
            prewarm()
        }
    }

    var isIdleUnloaded: Bool {
        lock.withLock { isWeightsUnloadedForIdle && polisher == nil && !isReloading }
    }

    private func scheduleIdleWeightUnload() {
        let timeout = MacSpeculativePolishSettings.idleUnloadPolicy.timeoutSeconds
        lock.withLock {
            idleWeightUnloadTask?.cancel()
            idleWeightUnloadTask = nil
        }
        guard let timeout else { return }
        let delayNS = UInt64(timeout * 1_000_000_000)
        let task = Task.detached(priority: .utility) { [self] in
            do {
                try await Task.sleep(nanoseconds: delayNS)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let unloaded: Bool = lock.withLock {
                guard activeSessionCount == 0, loadTask == nil, qwenLoadTask == nil, wakeTask == nil else { return false }
                let idle = Date().timeIntervalSince(lastMLXActivityAt)
                guard idle >= timeout - 1 else { return false }
                guard polisher != nil || qwenASR != nil else { return false }
                polisher = nil
                abPolisherA = nil
                abPolisherB = nil
                qwenASR = nil
                qwenPrewarmed = false
                loadedProfile = nil
                isWeightsUnloadedForIdle = true
                return true
            }
            guard unloaded else { return }
            try? await MLXExecutionGate.shared.withExclusiveAccess(priority: .background) {
                MLXDraftPolisher.clearGPUCache()
            }
            await MacLearningDebugLog.log("mlx_idle_unload: released MLX GPU weights after \(Int(timeout))s idle")
            postDidChange()
        }
        lock.withLock {
            idleWeightUnloadTask = task
        }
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

    /// Triggered on Fn-press (recording start). When MLX weights were unloaded
    /// for idle, kicks off background prewarm immediately so loading overlaps
    /// with speaking. Otherwise, if idle >= threshold, runs minimal 1-token
    /// touches to page weights back in from SSD.
    func wakeIfIdle(thresholdSeconds: TimeInterval = 180) {
        let needsReload: Bool = lock.withLock {
            idleCacheTrimTask?.cancel()
            idleCacheTrimTask = nil
            idleWeightUnloadTask?.cancel()
            idleWeightUnloadTask = nil
            return isWeightsUnloadedForIdle && (polisher == nil || (shouldUseQwenASR && qwenASR == nil)) && loadTask == nil
        }
        if needsReload {
            prewarm()
            return
        }
        let snapshot: (idleSeconds: TimeInterval, qwen: Qwen3ASRTranscriber?, polisher: MLXDraftPolisher?)? = lock.withLock {
            let idle = Date().timeIntervalSince(lastMLXActivityAt)
            guard idle >= thresholdSeconds, wakeTask == nil else { return nil }
            let needsQwen = shouldUseQwenASR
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
        lock.withLock { qwenASR != nil && shouldUseQwenASR }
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
        let state: (MLXDraftPolisher?, Bool) = lock.withLock {
            (polisher, isWeightsUnloadedForIdle || isReloading)
        }
        if let polisher = state.0 {
            return polisher.supportsV6Modes
        }
        if state.1,
           let dir = SpeculativePolishAssets.resolvedModelDirectory(profile: MacSpeculativePolishSettings.modelProfile) {
            return SpeculativePolishAssets.promptFormat(modelDirectory: dir) != .v53
        }
        return false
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
        qwenHotwords: [String]? = nil,
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacSpeculativeSession? {
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        let fallbackQwenConfig = Qwen3ASRTranscriber.Configuration.resolvedDefault()
        let engines: (XASRRecognizer?, Qwen3ASRTranscriber?, MLXDraftPolisher?, Bool, Float?, (any VoiceActivityClassifier)?, Bool) = lock.withLock {
            let nf = lastNoiseFloorRMS
            let canColdWake = (isWeightsUnloadedForIdle || isReloading)
            let preferQwen = (mode != .xasr) || (recognizer == nil)
            var createdColdQwen = false
            if preferQwen && qwenASR == nil, let qwenConfig = fallbackQwenConfig {
                qwenASR = Qwen3ASRTranscriber(configuration: qwenConfig)
                qwenPrewarmed = false
                createdColdQwen = true
            }
            return (recognizer, qwenASR, polisher, canColdWake, nf, resolveVoiceActivityClassifierLocked(carriedNoiseFloor: nf), createdColdQwen)
        }
        let activePolisher: any DraftPolisher
        let preparePolisher: (@Sendable () async throws -> Void)?
        if let readyPolisher = engines.2 {
            activePolisher = readyPolisher
            preparePolisher = nil
        } else if engines.3 {
            prewarm()
            activePolisher = LazyReloadingDraftPolisher(engines: self)
            preparePolisher = { [self] in
                _ = try await self.waitForPolisherReady(timeoutSeconds: 12)
            }
        } else {
            return nil
        }
        if engines.6 {
            prewarmQwenASRIfNeeded()
        }
        let effectiveQwenHotwords = qwenHotwords ?? []
        if (mode != .xasr || engines.0 == nil), let qwen = engines.1 {
            let chunked = ChunkedQwenASRRecognizer(
                transcriber: qwen,
                initialNoiseFloorRMS: engines.4,
                voiceActivityClassifier: engines.5,
                onChunkTelemetry: Self.logChunkTelemetry,
                onNoiseFloorUpdated: { [weak self] nf in self?.recordNoiseFloorRMS(nf) }
            )
            let session = MacSpeculativeSession(
                engineLabel: "qwen3_chunked",
                startStream: { chunked.start(sampleRate: 16_000, hotwords: effectiveQwenHotwords) },
                acceptSamples: { chunked.accept(samples: $0) },
                finishASR: { await chunked.finish() },
                cancelASR: { chunked.cancel() },
                polisher: activePolisher,
                preparePolisher: preparePolisher,
                context: context,
                onPartial: onPartial
            )
            chunked.setOnTailPending { [weak session] in
                session?.cancelInFlightDraft()
            }
            return session
        }
        guard let xasr = engines.0 else { return nil }
        return MacSpeculativeSession(
            engineLabel: "xasr",
            startStream: { xasr.start(sampleRate: 16_000, hotwords: hotwords) },
            acceptSamples: { xasr.accept(samples: $0) },
            finishASR: { await xasr.finish() },
            cancelASR: {},
            polisher: activePolisher,
            preparePolisher: preparePolisher,
            context: context,
            onPartial: onPartial
        )
    }

    /// Dual-pipeline side-by-side A/B session comparing pure Streaming X-ASR
    /// against pure Pause-Chunked Qwen3-ASR (both with speculative rolling polish,
    /// isolated KV caches, and alternating release order for fair latency readings).
    func makeABComparisonSession(
        hotwords: [String] = [],
        qwenHotwords: [String]? = nil,
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacABComparisonSession? {
        let resolved: (XASRRecognizer, Qwen3ASRTranscriber, any DraftPolisher, any DraftPolisher, MacABSide, Float?, (any VoiceActivityClassifier)?)? = lock.withLock {
            guard let xasr = recognizer, let qwen = qwenASR, let polisher = polisher else { return nil }
            let pA = abPolisherA ?? polisher.makeIsolatedPolisher()
            let pB = abPolisherB ?? polisher.makeIsolatedPolisher()
            abPolisherA = pA
            abPolisherB = pB
            abRoundCounter += 1
            let firstSide: MacABSide = (abRoundCounter % 2 == 1) ? .trackA : .trackB
            let nf = lastNoiseFloorRMS
            let vad = resolveVoiceActivityClassifierLocked(carriedNoiseFloor: nf)
            return (xasr, qwen, pA, pB, firstSide, nf, vad)
        }
        guard let (xasr, qwen, polisherA, polisherB, firstSide, carriedNoiseFloor, vadClassifier) = resolved else { return nil }
        return MacABComparisonSession(
            xasr: xasr,
            qwenASR: qwen,
            polisherA: polisherA,
            polisherB: polisherB,
            firstSide: firstSide,
            hotwords: hotwords,
            qwenHotwords: qwenHotwords ?? [],
            initialNoiseFloorRMS: carriedNoiseFloor,
            voiceActivityClassifier: vadClassifier,
            onNoiseFloorUpdated: { [weak self] nf in self?.recordNoiseFloorRMS(nf) },
            context: context,
            onPartial: onPartial
        )
    }

    /// Command-mode session (uses pause-chunked Qwen3-ASR when active, else X-ASR).
    func makeCommandSession(
        selection: String,
        hotwords: [String] = [],
        qwenHotwords: [String]? = nil,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) -> MacCommandSession? {
        let mode = MacSpeculativePolishSettings.asrArchitectureMode
        let fallbackQwenConfig = Qwen3ASRTranscriber.Configuration.resolvedDefault()
        let engines: (XASRRecognizer?, Qwen3ASRTranscriber?, MLXDraftPolisher?, Bool, Float?, (any VoiceActivityClassifier)?, Bool) = lock.withLock {
            let nf = lastNoiseFloorRMS
            let preferQwen = (mode != .xasr) || (recognizer == nil)
            var createdColdQwen = false
            if preferQwen && qwenASR == nil, let qwenConfig = fallbackQwenConfig {
                qwenASR = Qwen3ASRTranscriber(configuration: qwenConfig)
                qwenPrewarmed = false
                createdColdQwen = true
            }
            return (recognizer, qwenASR, polisher, isWeightsUnloadedForIdle || isReloading, nf, resolveVoiceActivityClassifierLocked(carriedNoiseFloor: nf), createdColdQwen)
        }
        guard supportsV6Modes else { return nil }
        if engines.2 == nil {
            guard engines.3 else { return nil }
            prewarm()
        }
        if engines.6 {
            prewarmQwenASRIfNeeded()
        }
        let chunked = ((mode != .xasr || engines.0 == nil) ? engines.1.map {
            ChunkedQwenASRRecognizer(
                transcriber: $0,
                initialNoiseFloorRMS: engines.4,
                voiceActivityClassifier: engines.5,
                onChunkTelemetry: Self.logChunkTelemetry,
                onNoiseFloorUpdated: { [weak self] nf in self?.recordNoiseFloorRMS(nf) }
            )
        } : nil)
        guard chunked != nil || engines.0 != nil else { return nil }
        return MacCommandSession(
            xasr: engines.0,
            chunkedQwen: chunked,
            polisher: engines.2,
            selection: selection,
            hotwords: hotwords,
            qwenHotwords: qwenHotwords ?? [],
            onPartial: onPartial
        )
    }

    static let logChunkTelemetry: @Sendable (ChunkedQwenASRRecognizer.ChunkTelemetry) -> Void = { telemetry in
        guard telemetry.wallMS >= 500
                || telemetry.gateWaitMS >= 100
                || telemetry.stoppedByRepetition
                || telemetry.isNoSpeech
                || telemetry.droppedAsEcho
                || telemetry.strippedTrailingEcho
                || telemetry.retriedWithoutHotwords else {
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
        beginActiveSession()
        defer { endActiveSession() }
        let resolvedPolisher: MLXDraftPolisher?
        if let ready = lock.withLock({ self.polisher }) {
            resolvedPolisher = ready
        } else if lock.withLock({ isWeightsUnloadedForIdle || isReloading }) {
            resolvedPolisher = try? await waitForPolisherReady()
        } else {
            resolvedPolisher = nil
        }
        guard let polisher = resolvedPolisher, polisher.supportsV6Modes else { return nil }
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
    private let polisher: MLXDraftPolisher?
    private var feeder: Task<Void, Never>?
    let selection: String
    private let lock = NSLock()
    private var released: (at: Date, transcript: Task<String, Never>)?
    private var sessionClosed = false

    init(
        xasr: XASRRecognizer?,
        chunkedQwen: ChunkedQwenASRRecognizer?,
        polisher: MLXDraftPolisher?,
        selection: String,
        hotwords: [String] = [],
        qwenHotwords: [String]? = nil,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.polisher = polisher
        self.selection = selection
        MacSpeculativeEngines.shared.beginActiveSession()
        let events: AsyncStream<StreamingRecognizerEvent>
        if let chunkedQwen {
            self.acceptSamples = { chunkedQwen.accept(samples: $0) }
            self.finishASR = { await chunkedQwen.finish() }
            self.cancelASR = { chunkedQwen.cancel() }
            events = chunkedQwen.start(sampleRate: 16_000, hotwords: qwenHotwords ?? [])
        } else if let xasr {
            self.acceptSamples = { xasr.accept(samples: $0) }
            self.finishASR = { await xasr.finish() }
            self.cancelASR = {}
            events = xasr.start(sampleRate: 16_000, hotwords: hotwords)
        } else {
            self.acceptSamples = { _ in }
            self.finishASR = { "" }
            self.cancelASR = {}
            events = AsyncStream { $0.finish() }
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

    private func closeSessionOnce() {
        let shouldEnd: Bool = lock.withLock {
            guard !sessionClosed else { return false }
            sessionClosed = true
            return true
        }
        if shouldEnd {
            MacSpeculativeEngines.shared.endActiveSession()
        }
    }

    deinit {
        closeSessionOnce()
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
        defer { closeSessionOnce() }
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
            let activePolisher: MLXDraftPolisher
            if let existing = polisher {
                activePolisher = existing
            } else {
                activePolisher = try await MacSpeculativeEngines.shared.waitForPolisherReady()
            }
            let selection = selection
            if let result = try await DeadlineRunner.run(deadlineMS: deadlineMS, operation: {
                try await activePolisher.runCommand(selection: selection, instruction: instruction, language: nil)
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
        cancelASR()
        closeSessionOnce()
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
    private let preparePolisher: (@Sendable () async throws -> Void)?
    private let composer: RollingComposer
    private var feeder: Task<Void, Never>?
    private let lock = NSLock()
    private var released: (at: Date, transcript: Task<String, Never>)?
    private var sessionClosed = false

    init(
        engineLabel: String,
        startStream: () -> AsyncStream<StreamingRecognizerEvent>,
        acceptSamples: @escaping @Sendable ([Float]) -> Void,
        finishASR: @escaping @Sendable () async -> String,
        cancelASR: @escaping @Sendable () -> Void,
        polisher: any DraftPolisher,
        preparePolisher: (@Sendable () async throws -> Void)? = nil,
        context: PolishContext = PolishContext(),
        onPartial: (@Sendable (String) -> Void)? = nil
    ) {
        self.engineLabel = engineLabel
        self.acceptSamples = acceptSamples
        self.finishASR = finishASR
        self.cancelASR = cancelASR
        self.preparePolisher = preparePolisher
        MacSpeculativeEngines.shared.beginActiveSession()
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

    private func closeSessionOnce() {
        let shouldEnd: Bool = lock.withLock {
            guard !sessionClosed else { return false }
            sessionClosed = true
            return true
        }
        if shouldEnd {
            MacSpeculativeEngines.shared.endActiveSession()
        }
    }

    deinit {
        closeSessionOnce()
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
        defer { closeSessionOnce() }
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
            // Wait for any cold-wake MLX weight reload OUTSIDE DeadlineRunner so
            // short post-idle utterances never trip the 4s inference deadline and
            // fall back to unpolished raw ASR.
            if let preparePolisher {
                try await preparePolisher()
            }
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
        closeSessionOnce()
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
        qwenHotwords: [String]? = nil,
        initialNoiseFloorRMS: Float? = nil,
        voiceActivityClassifier: (any VoiceActivityClassifier)? = nil,
        onNoiseFloorUpdated: (@Sendable (Float) -> Void)? = nil,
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
            initialNoiseFloorRMS: initialNoiseFloorRMS,
            voiceActivityClassifier: voiceActivityClassifier,
            onChunkTelemetry: MacSpeculativeEngines.logChunkTelemetry,
            onNoiseFloorUpdated: onNoiseFloorUpdated
        )
        let effectiveQwenHotwords = qwenHotwords ?? []
        self.trackB = MacSpeculativeSession(
            engineLabel: "qwen3_chunked",
            startStream: { chunked.start(sampleRate: 16_000, hotwords: effectiveQwenHotwords) },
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
