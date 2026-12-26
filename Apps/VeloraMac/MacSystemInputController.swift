import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Velora
import SwiftUI

enum MacControllerCopy {
    static let name = "Velora"
    static var subtitle: String { MacL10n.tr("app.subtitle") }
    static var hotKey: String {
        MacHotKeyStore.shared.load().captureDisplayName
    }
    static var translateHotKey: String {
        MacHotKeyStore.shared.load().translateDisplayName
    }
}

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let dictationController = MacDictationController()
    private let hotKeyCenter = MacGlobalHotKeyCenter()
    private var statusItem: NSStatusItem?
    private var workspaceWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var debugBridge: MacDebugBridge?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar utility: no Dock icon, no main menu. The status item plus
        // the global hotkeys are the entire product surface.
        NSApp.setActivationPolicy(.accessory)
        seedFirstRunLanguageSettingsIfNeeded()
        configureStatusItem()
        registerHotKeys()
        // Prewarm at launch so the resident SenseVoice model and Ollama are
        // warm before the first Fn press — the whole point of the sidecar.
        dictationController.prewarmModelMode()
        // Always installed, but every event re-checks developer mode — the
        // bridge is inert for regular users.
        debugBridge = MacDebugBridge(controller: dictationController)

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: MacHotKeyStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerHotKeys()
            }
        })
        observers.append(center.addObserver(
            forName: MacDictationController.captureStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatusIcon()
            }
        })

        // Present onboarding if first-run setup is incomplete or core permissions/models
        // are missing. Otherwise, if launched manually (Spotlight / Finder / `open`),
        // bring the Workspace window forward so launching never feels unresponsive;
        // silent Login Item launches stay discreetly in the menu bar.
        if shouldShowOnboardingOnLaunch {
            showOnboardingWindow()
        } else if !isLaunchedAsLoginItem() {
            showSettingsWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let onboarding = onboardingWindow, onboarding.isVisible {
            showOnboardingWindow()
        } else if shouldShowOnboardingOnLaunch {
            showOnboardingWindow()
        } else {
            showSettingsWindow()
        }
        return true
    }

    private var shouldShowOnboardingOnLaunch: Bool {
        !MacOnboardingState.isCompleted
            || !AXIsProcessTrusted()
            || !MacSpeculativeEngines.assetsAvailable
    }

    private func isLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication),
              let prop = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
            return false
        }
        return prop.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
    }

    func applicationWillTerminate(_ notification: Notification) {
        dictationController.invalidate()
        hotKeyCenter.unregister()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func seedFirstRunLanguageSettingsIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "velora.runtime.sourceLanguage") == nil,
              defaults.string(forKey: "velora.runtime.targetLanguage") == nil else {
            return
        }
        let preset = MacLanguagePresetSettings.current
        let seeded = VeloraRuntimeSettings.defaults(languagePreset: preset)
        VeloraSettingsStore.shared.save(seeded)
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.toolTip = "\(MacControllerCopy.name) · \(MacControllerCopy.subtitle)"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        refreshStatusIcon()
    }

    private func refreshStatusIcon() {
        guard let button = statusItem?.button else {
            return
        }
        let symbol = dictationController.isRecordingActive ? "record.circle" : "waveform"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: MacControllerCopy.name) {
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = MacControllerCopy.name
        }
    }

    private func registerHotKeys() {
        let preferences = MacHotKeyStore.shared.load()
        // While a capture flow is active, bare Fn stops it immediately instead
        // of waiting out the Fn⇧ disambiguation delay — that delay would be
        // charged straight to release-to-insert.
        hotKeyCenter.prefersImmediateBareFunction = { [weak self] in
            MainActor.assumeIsolated {
                self?.dictationController.isCaptureBusy ?? false
            }
        }
        do {
            try hotKeyCenter.register(preferences: preferences) { [weak self] event in
                Task { @MainActor in
                    self?.dictationController.handleHotKeyEvent(event)
                }
            }
            if let conflict = MacHotKeyConflictDetector.functionKeyConflict(for: preferences) {
                dictationController.updateStatus(conflict.statusLine)
            } else if MacDeveloperModeStore.shared.isEnabled {
                dictationController.updateStatus("ready hotkey=\(preferences.capture.rawValue) translate=\(preferences.translate.rawValue) command=\(preferences.command.rawValue)")
            }
        } catch {
            dictationController.updateStatus("hotkey_error=\(error)")
        }
    }

    /// The status menu is rebuilt on every open: items are contextual
    /// (recording / pending review / missing permission), so static wiring
    /// would immediately go stale.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let hotKeys = MacHotKeyStore.shared.load()

        if !AXIsProcessTrusted() {
            let warning = menuItem(MacL10n.tr("menu.need_accessibility"), #selector(openAccessibilitySettings))
            warning.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: nil
            )
            menu.addItem(warning)
            menu.addItem(.separator())
        }

        if dictationController.hasPendingReview {
            menu.addItem(menuItem(MacL10n.tr("menu.confirm_insert", hotKeys.captureDisplayName), #selector(confirmPendingReview)))
            menu.addItem(menuItem(MacL10n.tr("menu.discard_result"), #selector(cancelPendingReview)))
        } else if dictationController.isRecordingActive {
            menu.addItem(menuItem(MacL10n.tr("menu.finish_insert", hotKeys.captureDisplayName), #selector(toggleRecording)))
            menu.addItem(menuItem(MacL10n.tr("menu.cancel_recording"), #selector(cancelActiveCapture)))
        } else {
            menu.addItem(menuItem(MacL10n.tr("menu.start_dictate", hotKeys.captureDisplayName), #selector(toggleRecording)))
            menu.addItem(menuItem(MacL10n.tr("menu.start_translate", hotKeys.translateDisplayName), #selector(toggleTranslation)))
            menu.addItem(menuItem(MacL10n.tr("menu.voice_command", hotKeys.commandDisplayName), #selector(toggleCommand)))
            let repaste = menuItem(MacL10n.tr("menu.repaste_last"), #selector(repasteLastDictation))
            repaste.isEnabled = dictationController.hasLastInsertion
            menu.addItem(repaste)
        }

        menu.addItem(.separator())
        menu.addItem(menuItem(MacL10n.tr("menu.open_workspace"), #selector(showSettingsWindow), key: ","))
        menu.addItem(menuItem(MacL10n.tr("menu.check_updates"), #selector(checkForUpdates)))
        if MacDeveloperModeStore.shared.isEnabled {
            menu.addItem(developerMenuItem())
        }
        menu.addItem(menuItem(MacL10n.tr("menu.quit", MacControllerCopy.name), #selector(quitVelora), key: "q"))
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func developerMenuItem() -> NSMenuItem {
        let settings = VeloraSettingsStore.shared.load()
        let submenu = NSMenu()

        let input = menuItem("输入模式", #selector(useInputMode))
        input.state = settings.mode == .input ? .on : .off
        let translate = menuItem("翻译模式", #selector(useTranslateMode))
        translate.state = settings.mode == .translate ? .on : .off
        submenu.addItem(input)
        submenu.addItem(translate)
        submenu.addItem(.separator())

        let fast = menuItem("ASR 快速模型", #selector(useFastASRModel))
        fast.state = settings.asrModelMode == .fast ? .on : .off
        let accurate = menuItem("ASR 准确模型", #selector(useAccurateASRModel))
        accurate.state = settings.asrModelMode == .accurate ? .on : .off
        let fallback = menuItem("ASR 兜底模型", #selector(useFallbackASRModel))
        fallback.state = settings.asrModelMode == .fallback ? .on : .off
        submenu.addItem(fast)
        submenu.addItem(accurate)
        submenu.addItem(fallback)
        submenu.addItem(.separator())

        submenu.addItem(menuItem("插入探针文本", #selector(insertProbeText)))
        submenu.addItem(menuItem("检查无障碍权限", #selector(checkAccessibilityPermission)))

        let item = NSMenuItem(title: "开发者", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func toggleRecording() {
        Task { @MainActor in
            dictationController.toggleRecordingFromHotKey()
        }
    }

    @objc private func toggleTranslation() {
        Task { @MainActor in
            dictationController.toggleTranslationFromHotKey()
        }
    }

    @objc private func toggleCommand() {
        Task { @MainActor in
            dictationController.toggleCommandFromHotKey()
        }
    }

    @objc private func repasteLastDictation() {
        dictationController.repasteLastDictation()
    }

    @objc private func confirmPendingReview() {
        dictationController.confirmPendingReview()
    }

    @objc private func cancelPendingReview() {
        dictationController.cancelPendingReview()
    }

    @objc private func useInputMode() {
        dictationController.setMode(.input)
    }

    @objc private func useTranslateMode() {
        dictationController.setMode(.translate)
    }

    @objc private func useFastASRModel() {
        dictationController.setASRModelMode(.fast)
    }

    @objc private func useAccurateASRModel() {
        dictationController.setASRModelMode(.accurate)
    }

    @objc private func useFallbackASRModel() {
        dictationController.setASRModelMode(.fallback)
    }

    @objc private func openAccessibilitySettings() {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        )
    }

    @objc private func insertProbeText() {
        dictationController.insertProbeText()
    }

    @objc private func checkAccessibilityPermission() {
        dictationController.checkAccessibilityPermission()
    }

    @objc private func cancelActiveCapture() {
        dictationController.cancelActiveCapture()
    }

    @objc private func checkForUpdates() {
        Task { @MainActor in
            await MacUpdatePresenter.checkAndPresent()
        }
    }

    @objc private func quitVelora() {
        NSApp.terminate(nil)
    }

    @objc private func showSettingsWindow() {
        if workspaceWindow == nil {
            let root = MacWorkspaceView(onOpenOnboarding: { [weak self] in
                self?.showOnboardingWindow()
            })
            let hosting = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: hosting)
            window.title = MacControllerCopy.name
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.minSize = NSSize(width: 760, height: 540)
            window.setContentSize(NSSize(width: 860, height: 620))
            window.isReleasedWhenClosed = false
            window.center()
            workspaceWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        if workspaceWindow?.isMiniaturized == true {
            workspaceWindow?.deminiaturize(nil)
        }
        workspaceWindow?.makeKeyAndOrderFront(nil)
    }

    private func showOnboardingWindow() {
        if onboardingWindow == nil {
            let root = MacOnboardingView(onComplete: { [weak self] in
                self?.onboardingWindow?.close()
            })
            let hosting = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: hosting)
            window.title = MacL10n.tr("onboarding.window_title", MacControllerCopy.name)
            window.styleMask = [.titled, .closable]
            window.setContentSize(NSSize(width: 660, height: 560))
            window.isReleasedWhenClosed = false
            window.center()
            onboardingWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        if onboardingWindow?.isMiniaturized == true {
            onboardingWindow?.deminiaturize(nil)
        }
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class MacDictationController {
    /// Posted whenever recording starts or stops so the status-bar icon can
    /// mirror capture state without polling.
    static let captureStateDidChangeNotification = Notification.Name("app.velora.captureState.didChange")

    private let settingsStore = VeloraSettingsStore.shared
    private let audioService = MacAudioCaptureService()
    private let floatingPanel = MacFloatingStatusPanelController()
    private lazy var reviewPanel = MacTranslationReviewPanelController(
        onConfirm: { [weak self] selection in
            self?.confirmPendingReview(selection: selection)
        },
        onCancel: { [weak self] in
            self?.cancelPendingReview()
        },
        onRetranslate: { [weak self] in
            self?.retranslatePendingReview()
        },
        onSwapLanguages: { [weak self] in
            self?.swapPendingReviewLanguages()
        }
    )
    private lazy var commandResultPanel = MacCommandResultPanelController(
        onCopy: { [weak self] text in
            self?.copyCommandResult(text)
        },
        onInsert: { [weak self] text in
            self?.insertCommandResult(text)
        },
        onDismiss: { [weak self] in
            self?.dismissCommandResult()
        }
    )
    private lazy var abComparisonPanel = MacABComparisonPanelController(
        onSelect: { [weak self] side, text in
            self?.confirmABComparison(side: side, text: text)
        },
        onCancel: { [weak self] in
            self?.dismissABComparison()
        }
    )
    private var isRecording = false {
        didSet {
            guard oldValue != isRecording else {
                return
            }
            NotificationCenter.default.post(name: Self.captureStateDidChangeNotification, object: nil)
        }
    }
    private var currentClipStartedAt: Date?
    private var activeSettings: VeloraRuntimeSettings?
    private var pendingReview: MacPendingTranslationReview?
    private var pendingCommandResult: MacPendingCommandResult?
    private var pendingABComparison: MacPendingABComparison?
    private var translationStepTask: Task<Void, Never>?
    private var abTrackBTask: Task<Void, Never>?
    private var recordingStartTask: Task<Void, Never>?
    private var pipelineTask: Task<Void, Never>?
    private var pipelineGeneration = 0
    private var recordingGeneration = 0
    private var recordingStartedByCurrentKeyPress = false
    private var pendingReleaseStop = false
    private var lastInsertion: MacLastInsertionRecord?
    private let postInsertObserver = MacPostInsertObserver()
    private var undoMonitor: Any?
    private var undoWatchExpiry: Task<Void, Never>?
    private var contextPrepTask: Task<MacPreparedPipelineContext?, Never>?
    /// Speculative-path session of the current recording (input & two-step translate).
    private var speculativeSession: MacSpeculativeSession?
    /// Dual-track A/B comparison session (X-ASR vs Chunked Qwen3-ASR).
    private var abComparisonSession: MacABComparisonSession?
    /// Active command-mode session (streaming X-ASR + v6 command runner).
    private var commandSession: MacCommandSession?
    /// Target app captured when command recording starts (selection stays in this app).
    private var commandTarget: MacInsertionTarget?
    /// Persistent hotword memory (Phase 2). Runs one-time v2 gate hygiene migration
    /// on open (soft-disabling single-char noise & untouched legacy demo seeds without
    /// touching user manual entries). Nil only if the store cannot open.
    private let memoryStore: SQLiteMemoryStore? = {
        let store = SQLiteMemoryStore.defaultStore()
        store?.migrateTermGateIfNeeded()
        return store
    }()

    private var activeMemoryStore: any MemoryStore {
        memoryStore ?? InMemoryHotwordStore()
    }

    private func ingestJournalIncrementally() async {
        guard let memoryStore,
              let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let journal = directory.appendingPathComponent("Velora/corrections.jsonl")
        _ = await Task.detached(priority: .utility) {
            memoryStore.ingestCorrectionJournal(at: journal)
        }.value
    }
    private var globalEscapeMonitor: Any?
    private var localEscapeMonitor: Any?
    private lazy var escapeHotKeyCenter = MacEscapeHotKeyCenter { [weak self] in
        Task { @MainActor in
            self?.cancelActiveFlow()
        }
    }
    private lazy var escapeEventTap = MacEscapeEventTap { [weak self] in
        Task { @MainActor in
            self?.cancelActiveFlow()
        }
    }

    init() {
        installEscapeMonitors()
    }

    func invalidate() {
        if let globalEscapeMonitor {
            NSEvent.removeMonitor(globalEscapeMonitor)
            self.globalEscapeMonitor = nil
        }
        if let localEscapeMonitor {
            NSEvent.removeMonitor(localEscapeMonitor)
            self.localEscapeMonitor = nil
        }
        escapeHotKeyCenter.invalidate()
        escapeEventTap.invalidate()
        recordingStartTask?.cancel()
        pipelineTask?.cancel()
        translationStepTask?.cancel()
        abTrackBTask?.cancel()
        contextPrepTask?.cancel()
        detachSpeculativeSession()?.cancel()
        detachABComparisonSession()?.cancel()
        detachCommandSession()?.cancel()
        stopUndoWatch()
        postInsertObserver.invalidate()
    }

    var isCaptureBusy: Bool {
        isRecording || recordingStartTask != nil
    }

    var isRecordingActive: Bool {
        isRecording
    }

    var hasPendingReview: Bool {
        pendingReview != nil
    }

    var hasLastInsertion: Bool {
        lastInsertion != nil
    }

    func repasteLastDictation() {
        guard let record = lastInsertion, !record.finalText.isEmpty else {
            return
        }
        let outcome = MacPasteboardInserter.insert(record.finalText)
        switch outcome {
        case .inserted:
            MacSoundCue.inserted()
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .inserted,
                    title: MacL10n.tr("hud.repasted"),
                    detail: record.finalText.oneLinePreview(maxLength: 96),
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 1.0)
        case .copiedNeedsAccessibility:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .review,
                    title: MacL10n.tr("hud.copied_need_ax"),
                    detail: MacL10n.tr("hud.enable_ax_retry", MacControllerCopy.name),
                    startedAt: nil
                )
            )
        case .targetUnavailable:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .review,
                    title: MacL10n.tr("hud.copied_clipboard"),
                    detail: record.finalText.oneLinePreview(maxLength: 72),
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 1.5)
        case .failedToWrite:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: MacL10n.tr("hud.repaste_failed"),
                    detail: MacL10n.tr("hud.pasteboard_write_failed"),
                    startedAt: nil
                )
            )
        }
    }

    func cancelActiveCapture() {
        _ = cancelActiveFlow()
    }

    func handleHotKeyEvent(_ event: MacHotKeyEvent) {
        switch event {
        case .press(let invocation):
            let wasBusy = isRecording || recordingStartTask != nil
            let hadPendingReview = pendingReview != nil
            let hadPendingCommand = pendingCommandResult != nil
            switch invocation {
            case .capture:
                toggleRecordingFromHotKey()
            case .translate:
                toggleTranslationFromHotKey()
            case .command:
                toggleCommandFromHotKey()
            }
            let startedRecording = !wasBusy && (isRecording || recordingStartTask != nil)
            recordingStartedByCurrentKeyPress = startedRecording && (invocation == .command ? !hadPendingCommand : (!hadPendingReview && !hadPendingCommand))
            pendingReleaseStop = false
        case .release(_, let heldDuration):
            guard recordingStartedByCurrentKeyPress else {
                return
            }
            recordingStartedByCurrentKeyPress = false
            let style = MacHotKeyTriggerStyle.current
            let shouldStopOnRelease = (style == .hold)
                || (style == .hybrid && heldDuration >= MacHotKeyTriggerStyle.holdThresholdSeconds)
            guard shouldStopOnRelease else {
                return
            }
            if isRecording {
                stopAndRunPipeline()
            } else if recordingStartTask != nil {
                pendingReleaseStop = true
            }
        }
    }

    func toggleRecordingFromHotKey() {
        if pendingABComparison != nil {
            dismissABComparison()
        }
        if pendingReview != nil {
            confirmPendingReview()
            return
        }

        if isRecording {
            stopAndRunPipeline()
        } else {
            settingsStore.update { settings in
                settings.mode = .input
            }
            startRecording()
        }
    }

    func toggleTranslationFromHotKey() {
        if pendingABComparison != nil {
            dismissABComparison()
        }
        if pendingReview != nil {
            confirmPendingReview()
            return
        }

        if isRecording {
            stopAndRunPipeline()
            return
        }

        settingsStore.update { settings in
            settings.mode = .translate
        }
        startRecording()
    }

    func toggleCommandFromHotKey() {
        if pendingABComparison != nil {
            dismissABComparison()
        }
        if pendingCommandResult != nil {
            dismissCommandResult()
            return
        }

        if pendingReview != nil {
            cancelPendingReview()
        }

        if isRecording {
            stopAndRunPipeline()
            return
        }

        startCommandRecording()
    }

    @discardableResult
    func cancelActiveFlow() -> Bool {
        if pendingABComparison != nil {
            dismissABComparison()
            return true
        }

        if pendingCommandResult != nil {
            dismissCommandResult()
            return true
        }

        if pendingReview != nil {
            cancelPendingReview()
            return true
        }

        if isRecording || recordingStartTask != nil {
            cancelRecording()
            return true
        }

        if pipelineTask != nil {
            pipelineTask?.cancel()
            pipelineTask = nil
            refreshEscapeCancellationState()
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .idle,
                    title: "已取消",
                    detail: "processing_cancelled",
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 0.8)
            return true
        }

        return false
    }

    func setMode(_ mode: DictationMode) {
        settingsStore.update { settings in
            settings.mode = mode
        }
        updateStatus(settingsStore.load().displaySummary)
    }

    func setASRModelMode(_ modelMode: WhisperModelMode) {
        settingsStore.update { settings in
            settings.asrModelMode = modelMode
        }
        prewarmModelMode(modelMode)
        updateStatus(settingsStore.load().displaySummary)
    }

    func updateStatus(_ message: String) {
        floatingPanel.show(
                MacFloatingStatus(
                    phase: .idle,
                    title: MacControllerCopy.name,
                    detail: message,
                    startedAt: nil
                )
        )
        floatingPanel.hide(after: 1.2)
    }

    /// SenseVoice is the legacy ASR engine, initialized lazily only if the
    /// speculative in-process path is disabled or unavailable (avoids ~1.15 GB
    /// Python sidecar RSS when X-ASR + MLX is active).
    private lazy var senseVoiceEngine: SenseVoiceASREngine? = SenseVoiceASREngine.Configuration
        .resolvedDefault()
        .map(SenseVoiceASREngine.init)

    func prewarmModelMode(_ mode: WhisperModelMode? = nil) {
        let mode = mode ?? settingsStore.load().asrModelMode
        // With the speculative path active, all three modes (dictate, two-step
        // translate, command) run in-process via X-ASR + MLX — do not spawn
        // SenseVoice sidecar or touch Ollama/whisper caches.
        let speculative = Self.speculativePathAvailable
        if speculative {
            MacSpeculativeEngines.shared.prewarm()
            return
        }
        let engine = senseVoiceEngine
        Task {
            if let engine {
                try? await engine.prewarm()
            }
            _ = await LocalModelPrewarmer.prewarmForMac(
                whisper: .configuration(for: mode)
            )
        }
    }

    /// Speculative path enabled in settings and its models installed.
    static var speculativePathAvailable: Bool {
        MacSpeculativePolishSettings.isEnabled && MacSpeculativeEngines.assetsAvailable
    }

    /// Clears the speculative session and the audio frame handler feeding it.
    private func detachSpeculativeSession() -> MacSpeculativeSession? {
        let session = speculativeSession
        speculativeSession = nil
        audioService.setSpeechFrameHandler(nil)
        return session
    }

    private func detachABComparisonSession() -> MacABComparisonSession? {
        let session = abComparisonSession
        abComparisonSession = nil
        audioService.setSpeechFrameHandler(nil)
        return session
    }

    private func detachCommandSession() -> MacCommandSession? {
        let session = commandSession
        commandSession = nil
        commandTarget = nil
        audioService.setSpeechFrameHandler(nil)
        return session
    }

    func insertProbeText() {
        let text = "\(MacControllerCopy.name) app insert probe \(Int(Date().timeIntervalSince1970))"
        let outcome = MacPasteboardInserter.insert(text)
        switch outcome {
        case .inserted:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .inserted,
                    title: "App 插入探针已发送",
                    detail: text,
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 1.2)
        case .copiedNeedsAccessibility:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .review,
                    title: "已复制，等待授权",
                    detail: "给 \(MacControllerCopy.name) 开启无障碍权限后重启 App，再试一次。",
                    startedAt: nil
                )
            )
        case .targetUnavailable:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .review,
                    title: "目标应用不可用，已复制",
                    detail: "结果已在剪贴板，请手动粘贴。",
                    startedAt: nil
                )
            )
        case .failedToWrite:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: "探针失败",
                    detail: "pasteboard_write_failed",
                    startedAt: nil
                )
            )
        }
    }

    func checkAccessibilityPermission() {
        let trusted = AXIsProcessTrusted()
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? Bundle.main.bundleURL.lastPathComponent
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown_bundle"
        floatingPanel.show(
            MacFloatingStatus(
                phase: trusted ? .inserted : .review,
                title: trusted ? "无障碍权限可用" : "无障碍权限未生效",
                detail: "trusted=\(trusted) app=\(appName) bundle=\(bundleID) pid=\(ProcessInfo.processInfo.processIdentifier)",
                startedAt: nil
            )
        )
        if trusted {
            floatingPanel.hide(after: 2.0)
        }
    }

    func confirmPendingReview() {
        // Plain confirm (hotkey / menu) honors the side the user picked in
        // settings; the overlay buttons remain a per-utterance override.
        confirmPendingReview(selection: pendingReview?.preferredSelection ?? .target)
    }

    func confirmPendingReview(selection: MacTranslationReviewSelection) {
        guard let review = pendingReview else {
            updateStatus("no_pending_review")
            return
        }

        let insertText = reviewPanel.editedText(for: selection)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !insertText.isEmpty else {
            let title = (selection == .target && reviewPanel.isAwaitingInitialTranslation)
                ? "译文仍在生成中"
                : "内容为空，未上屏"
            floatingPanel.show(
                MacFloatingStatus(phase: .error, title: title, detail: "", startedAt: nil)
            )
            return
        }

        // User edits in the overlay are the highest-quality learning signal:
        // capture the diff locally so the memory layer (Phase 2) can grow
        // hotwords and glossary pairs from real corrections — unless this
        // utterance came from a privacy-blocked target.
        if !review.learnBlocked {
            MacCorrectionJournal.recordIfEdited(
                review: review,
                editedSource: reviewPanel.editedSource,
                editedTarget: reviewPanel.editedTarget,
                insertedSelection: selection
            )
        }

        translationStepTask?.cancel()
        translationStepTask = nil
        pendingReview = nil
        reviewPanel.hide()
        refreshEscapeCancellationState()
        let outcome = MacPasteboardInserter.insert(insertText, target: review.target)
        switch outcome {
        case .inserted:
            lastInsertion = MacLastInsertionRecord(
                finalText: insertText,
                asrText: review.asrText,
                appliedEdits: review.appliedEdits,
                targetBundleID: review.target?.bundleIdentifier,
                mode: .translate,
                at: Date()
            )
            startUndoWatch()
            if !review.learnBlocked {
                let insertedLanguage = selection == .source ? review.sourceLanguage : review.targetLanguage
                memoryStore?.touchRecalledTerms(in: insertText)
                MacCorrectionJournal.recordInsertion(
                    sessionID: review.sessionID,
                    mode: .translate,
                    asrText: review.asrText,
                    polishedText: review.polishedText,
                    finalText: insertText,
                    appliedEdits: review.appliedEdits,
                    targetBundleID: review.target?.bundleIdentifier,
                    language: insertedLanguage,
                    audioRef: review.audioRef,
                    composeObservability: review.composeObservability
                )
                if let target = review.target {
                    postInsertObserver.begin(
                        MacPostInsertObserver.PendingObservation(
                            sessionID: review.sessionID,
                            mode: .translate,
                            insertedText: insertText,
                            asrText: review.asrText,
                            polishedText: review.polishedText,
                            appliedEdits: review.appliedEdits,
                            targetPID: target.processIdentifier,
                            targetBundleID: target.bundleIdentifier,
                            language: insertedLanguage
                        )
                    )
                }
            }
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .inserted,
                    title: "已上屏",
                    detail: "\(selection == .source ? "原文" : "译文") · \(insertText.oneLinePreview(maxLength: 96))",
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 1.0)
        case .copiedNeedsAccessibility:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .review,
                    title: "已复制，等待授权",
                    detail: "给 \(MacControllerCopy.name) 开启无障碍权限后重启 App，再试一次。",
                    startedAt: nil
                )
            )
        case .targetUnavailable:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .review,
                    title: "目标应用不可用，已复制",
                    detail: "原目标窗口无法唤回。结果已在剪贴板，请手动粘贴。",
                    startedAt: nil
                )
            )
        case .failedToWrite:
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: "上屏失败",
                    detail: "pasteboard_write_failed",
                    startedAt: nil
                )
            )
        }
    }

    func cancelPendingReview() {
        guard let review = pendingReview else {
            updateStatus("no_pending_review")
            return
        }

        // A cancelled utterance leaves no trace: the vaulted clip goes too.
        if let audioRef = review.audioRef {
            MacAudioClipVault.remove(reference: audioRef)
        }
        translationStepTask?.cancel()
        translationStepTask = nil
        pendingReview = nil
        reviewPanel.hide()
        refreshEscapeCancellationState()
        floatingPanel.show(
            MacFloatingStatus(
                phase: .idle,
                title: "已取消",
                detail: "pending_review_cancelled",
                startedAt: nil
            )
        )
        floatingPanel.hide(after: 1.0)
    }

    private func installEscapeMonitors() {
        let mask: NSEvent.EventTypeMask = [.keyDown]
        globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else {
                return
            }
            Task { @MainActor in
                self?.cancelActiveFlow()
            }
        }
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else {
                return event
            }
            return self?.cancelActiveFlow() == true ? nil : event
        }
    }

    private func refreshEscapeCancellationState() {
        let enabled = pendingReview != nil
            || pendingCommandResult != nil
            || pendingABComparison != nil
            || isRecording
            || recordingStartTask != nil
            || pipelineTask != nil
        escapeHotKeyCenter.setEnabled(enabled)
        escapeEventTap.setEnabled(enabled)
    }

    private func cancelRecording() {
        recordingStartTask?.cancel()
        recordingStartTask = nil
        recordingStartedByCurrentKeyPress = false
        pendingReleaseStop = false
        contextPrepTask?.cancel()
        contextPrepTask = nil
        isRecording = false
        activeSettings = nil
        audioService.setLevelHandler(nil)
        if let clip = audioService.stop() {
            try? FileManager.default.removeItem(at: clip.url)
        }
        detachSpeculativeSession()?.cancel()
        detachABComparisonSession()?.cancel()
        detachCommandSession()?.cancel()
        MacSoundCue.cancelled()
        refreshEscapeCancellationState()
        floatingPanel.show(
            MacFloatingStatus(
                phase: .idle,
                title: "已取消",
                detail: "recording_cancelled",
                startedAt: nil
            )
        )
        floatingPanel.hide(after: 0.8)
    }

    private func startRecording() {
        let settings = settingsStore.load()
        recordingStartTask?.cancel()
        recordingGeneration += 1
        let generation = recordingGeneration
        activeSettings = settings
        refreshEscapeCancellationState()
        floatingPanel.show(
            MacFloatingStatus(
                phase: .requestingPermission,
                title: "请求麦克风权限",
                detail: "音频只保存在本机临时文件",
                startedAt: nil
            )
        )

        // Input mode & two-step translate on the speculative path: stream
        // 16 kHz frames into X-ASR (with screen + dictionary hotword biasing)
        // while recording; endpoints drive rolling dictate regenerations and
        // partial hypotheses stream to the HUD.
        detachSpeculativeSession()?.cancel()
        detachABComparisonSession()?.cancel()
        detachCommandSession()?.cancel()
        let quickContext = quickASRAndPolishContext()
        if MacSpeculativePolishSettings.isEnabled {
            MacSpeculativeEngines.shared.wakeIfIdle()
        }
        if settings.mode == .input,
           MacSpeculativePolishSettings.isEnabled,
           MacSpeculativeEngines.shared.shouldUseABCompareForDictation,
           let abSession = MacSpeculativeEngines.shared.makeABComparisonSession(
               hotwords: quickContext.xasrHotwords,
               qwenHotwords: quickContext.qwenHotwords,
               context: quickContext.polishContext,
               onPartial: { [weak self] text in
                   Task { @MainActor in
                       self?.floatingPanel.updateLiveTranscript(text)
                   }
               }
           ) {
            abComparisonSession = abSession
            audioService.setSpeechFrameHandler { samples in abSession.accept(samples) }
        } else if (settings.mode == .input || settings.mode == .translate),
                  MacSpeculativePolishSettings.isEnabled,
                  let session = MacSpeculativeEngines.shared.makeSession(
                      hotwords: quickContext.xasrHotwords,
                      qwenHotwords: quickContext.qwenHotwords,
                      context: quickContext.polishContext,
                      onPartial: { [weak self] text in
                          Task { @MainActor in
                              self?.floatingPanel.updateLiveTranscript(text)
                          }
                      }
                  ) {
            speculativeSession = session
            audioService.setSpeechFrameHandler { samples in session.accept(samples) }
            // When v5.3 is loaded, step 2 of two-step translate falls back to
            // Ollama — warm it while the user speaks.
            if settings.mode == .translate, !MacSpeculativeEngines.shared.supportsV6Modes {
                Task {
                    try? await OllamaLocalClient().prewarm()
                }
            }
        } else {
            // The compose model may have been evicted by Ollama's keep_alive
            // after a long idle; kick the reload now so its ~4s cost hides
            // inside the user's own speaking time instead of stalling the first
            // insert. Cheap no-op when the model is already warm.
            Task {
                try? await OllamaLocalClient().prewarm()
            }
        }

        // Settle any live post-insert observation and lazy-diff the previous
        // span BEFORE ingesting, so this dictation ranks hotwords against the
        // freshest corrections. Bounded main-thread work (AX timeout 0.3s).
        postInsertObserver.harvestBeforeNextDictation()

        // Latency-budget contract: context capture and hotword ranking run
        // DURING recording (the user is still speaking — this time is free),
        // so the after-release critical path starts straight at ASR.
        contextPrepTask?.cancel()
        let memoryStore = activeMemoryStore
        let injectedTermKeys = Set(quickContext.polishContext.terms.map { $0.lowercased() })
        contextPrepTask = Task {
            // Ingest must finish before the snapshot is built. The previous
            // fire-and-forget task raced hotword ranking and also meant freshly
            // captured correction examples regularly missed the next request.
            await ingestJournalIncrementally()
            let probeRequest = PipelineRunRequest(
                platform: .macOS,
                mode: settings.mode,
                sampleText: "",
                sourceLanguage: settings.sourceLanguage,
                targetLanguage: settings.effectiveTargetLanguage
            )
            let snapshot = await MacContextProvider().currentSnapshot(for: probeRequest)
            guard !Task.isCancelled else {
                return nil
            }
            let ranked = (try? await memoryStore.rankHotwords(for: snapshot, limit: 20)) ?? []
            // Align compose guardrail glossary with the exact terms actually injected
            // into `PolishContext.terms` (while always keeping explicit hard-replace terms).
            let hotwords: [HotwordCandidate]
            if injectedTermKeys.isEmpty {
                hotwords = Array(ranked.prefix(12))
            } else {
                hotwords = ranked.filter { candidate in
                    candidate.reasons.contains(HotwordCorrector.hardReplaceReason)
                        || injectedTermKeys.contains(candidate.replacement.lowercased())
                }
            }
            let correctionExamples = memoryStore.recentCorrectionExamples(limit: 200)
            return MacPreparedPipelineContext(
                snapshot: snapshot,
                hotwords: hotwords,
                correctionExamples: correctionExamples
            )
        }

        recordingStartTask = Task {
            do {
                audioService.setLevelHandler { [weak self] level in
                    DispatchQueue.main.async {
                        self?.floatingPanel.updateAudioLevel(level)
                    }
                }
                let url = try await audioService.start()
                guard !Task.isCancelled, generation == recordingGeneration else {
                    if let clip = audioService.stop() {
                        try? FileManager.default.removeItem(at: clip.url)
                    }
                    if generation == recordingGeneration {
                        detachSpeculativeSession()?.cancel()
                        detachABComparisonSession()?.cancel()
                    }
                    return
                }
                recordingStartTask = nil
                isRecording = true
                currentClipStartedAt = Date()
                MacSoundCue.startRecording()
                refreshEscapeCancellationState()
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .listening,
                        title: modeTitle(for: settings),
                        detail: "\(MacControllerCopy.hotKey) 结束 · Esc 取消",
                        startedAt: Date()
                    )
                )
                if pendingReleaseStop {
                    pendingReleaseStop = false
                    stopAndRunPipeline()
                }
                _ = url
            } catch {
                guard generation == recordingGeneration else {
                    return
                }
                recordingStartTask = nil
                isRecording = false
                activeSettings = nil
                audioService.setLevelHandler(nil)
                detachSpeculativeSession()?.cancel()
                detachABComparisonSession()?.cancel()
                refreshEscapeCancellationState()
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .error,
                        title: "录音失败",
                        detail: "\(error)",
                        startedAt: nil
                    )
                )
            }
        }
        refreshEscapeCancellationState()
    }

    private func startCommandRecording() {
        guard MacSpeculativePolishSettings.isEnabled,
              MacSpeculativeEngines.shared.supportsV6Modes else {
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: MacL10n.tr("hud.command_unavailable"),
                    detail: MacL10n.tr("hud.command_unavailable_detail"),
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 2.5)
            return
        }

        let target = MacInsertionTarget.captureFrontmost()
        let selection = VeloraTextSanitizer.contextText(
            MacContextProvider.captureSelectedTextForCommand(),
            maxLength: 4_000
        )
        let quickContext = quickASRAndPolishContext()
        guard let session = MacSpeculativeEngines.shared.makeCommandSession(
            selection: selection,
            hotwords: quickContext.xasrHotwords,
            qwenHotwords: quickContext.qwenHotwords,
            onPartial: { [weak self] text in
                Task { @MainActor in
                    self?.floatingPanel.updateLiveTranscript(text)
                }
            }
        ) else {
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: "模型加载中",
                    detail: "请稍候再试语音指令",
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 1.8)
            return
        }

        recordingStartTask?.cancel()
        contextPrepTask?.cancel()
        contextPrepTask = nil
        recordingGeneration += 1
        let generation = recordingGeneration
        activeSettings = nil
        detachSpeculativeSession()?.cancel()
        detachCommandSession()?.cancel()
        commandSession = session
        commandTarget = target
        audioService.setSpeechFrameHandler { samples in session.accept(samples) }
        MacSpeculativeEngines.shared.wakeIfIdle()
        refreshEscapeCancellationState()

        let title = selection.isEmpty
            ? "语音指令 · 起草/问答"
            : "语音指令 · 已选 \(selection.count) 字"
        floatingPanel.show(
            MacFloatingStatus(
                phase: .requestingPermission,
                title: "请求麦克风权限",
                detail: "音频只保存在本机临时文件",
                startedAt: nil
            )
        )

        recordingStartTask = Task {
            do {
                audioService.setLevelHandler { [weak self] level in
                    DispatchQueue.main.async {
                        self?.floatingPanel.updateAudioLevel(level)
                    }
                }
                _ = try await audioService.start()
                guard !Task.isCancelled, generation == recordingGeneration else {
                    if let clip = audioService.stop() {
                        try? FileManager.default.removeItem(at: clip.url)
                    }
                    if generation == recordingGeneration {
                        detachCommandSession()?.cancel()
                    }
                    return
                }
                recordingStartTask = nil
                isRecording = true
                currentClipStartedAt = Date()
                MacSoundCue.startRecording()
                refreshEscapeCancellationState()
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .listening,
                        title: title,
                        detail: "\(MacHotKeyStore.shared.load().commandDisplayName) 结束 · Esc 取消",
                        startedAt: Date()
                    )
                )
                if pendingReleaseStop {
                    pendingReleaseStop = false
                    stopAndRunPipeline()
                }
            } catch {
                guard generation == recordingGeneration else {
                    return
                }
                recordingStartTask = nil
                isRecording = false
                audioService.setLevelHandler(nil)
                detachCommandSession()?.cancel()
                refreshEscapeCancellationState()
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .error,
                        title: "录音失败",
                        detail: "\(error)",
                        startedAt: nil
                    )
                )
            }
        }
        refreshEscapeCancellationState()
    }

    private func stopAndRunPipeline() {
        recordingStartTask?.cancel()
        recordingStartTask = nil
        recordingStartedByCurrentKeyPress = false
        pendingReleaseStop = false
        MacSoundCue.stopRecording()
        // stop() delivers the resampler tail to the session before returning.
        let clipOrNil = audioService.stop()
        if commandSession != nil {
            let capturedTarget = commandTarget ?? MacInsertionTarget.captureFrontmost()
            let cmd = detachCommandSession()
            if let error = audioService.speechFrameError {
                MacLearningDebugLog.log("command: frame delivery failed (\(error))")
                cmd?.cancel()
                isRecording = false
                audioService.setLevelHandler(nil)
                refreshEscapeCancellationState()
                if let clip = clipOrNil { try? FileManager.default.removeItem(at: clip.url) }
                floatingPanel.show(
                    MacFloatingStatus(phase: .error, title: "指令录音异常", detail: "\(error)", startedAt: nil)
                )
                return
            }
            cmd?.release()
            guard let clip = clipOrNil, let cmd else {
                cmd?.cancel()
                isRecording = false
                refreshEscapeCancellationState()
                return
            }
            runCommandPipeline(with: clip, session: cmd, target: capturedTarget)
            return
        }
        if abComparisonSession != nil {
            let ab = detachABComparisonSession()
            if let error = audioService.speechFrameError {
                MacLearningDebugLog.log("ab: frame delivery failed (\(error))")
                ab?.cancel()
                isRecording = false
                audioService.setLevelHandler(nil)
                refreshEscapeCancellationState()
                if let clip = clipOrNil { try? FileManager.default.removeItem(at: clip.url) }
                floatingPanel.show(
                    MacFloatingStatus(phase: .error, title: "录音异常", detail: "\(error)", startedAt: nil)
                )
                return
            }
            ab?.releaseFirst()
            guard let clip = clipOrNil, let ab else {
                ab?.cancel()
                isRecording = false
                refreshEscapeCancellationState()
                return
            }
            runABComparisonPipeline(with: clip, session: ab)
            return
        }
        var speculative = detachSpeculativeSession()
        if let error = audioService.speechFrameError {
            // Frames stopped mid-recording: the streamed transcript is partial,
            // so this dictation goes through the legacy path on the .caf.
            MacLearningDebugLog.log("speculative: frame delivery failed (\(error)), legacy path")
            speculative?.cancel()
            speculative = nil
        }
        speculative?.release()
        guard let clip = clipOrNil else {
            speculative?.cancel()
            isRecording = false
            refreshEscapeCancellationState()
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: "没有录音",
                    detail: "audio_clip_missing",
                    startedAt: nil
                )
            )
            return
        }
        runPipeline(with: clip, speculative: speculative)
    }

    /// Developer-mode automation entry: run a prepared wav through the EXACT
    /// production path — including the pre-roll that fn-press would do
    /// (settle previous observation, ingest the journal) — so an automated
    /// harness can verify the whole learning loop without a microphone.
    ///
    /// `targetPID` pins the insertion target explicitly: a harness window
    /// launched from a background shell may be DENIED self-activation by
    /// macOS, so "whatever is frontmost" would paste into the user's app.
    /// The production activate-verify-paste protection still applies.
    func debugInjectClip(at url: URL, targetPID: pid_t?) {
        guard MacDeveloperModeStore.shared.isEnabled else {
            return
        }
        MacLearningDebugLog.log("debug inject clip=\(url.lastPathComponent) pid=\(targetPID.map(String.init) ?? "frontmost")")
        var targetOverride: MacInsertionTarget?
        if let targetPID {
            guard let app = NSRunningApplication(processIdentifier: targetPID), !app.isTerminated else {
                return
            }
            targetOverride = MacInsertionTarget(
                processIdentifier: targetPID,
                bundleIdentifier: app.bundleIdentifier ?? "",
                localizedName: app.localizedName ?? ""
            )
        }
        postInsertObserver.harvestBeforeNextDictation()
        let duration: TimeInterval
        if let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 {
            duration = Double(file.length) / file.fileFormat.sampleRate
        } else {
            duration = 0
        }
        let now = Date()
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.ingestJournalIncrementally()
            self.runPipeline(
                with: MacRecordedAudioClip(
                    url: url,
                    startedAt: now.addingTimeInterval(-duration),
                    endedAt: now
                ),
                targetOverride: targetOverride
            )
        }
    }

    /// Everything downstream of "we have a finished recording". Split from
    /// stopAndRunPipeline so the debug bridge can inject a prepared clip.
    private func runPipeline(
        with clip: MacRecordedAudioClip,
        targetOverride: MacInsertionTarget? = nil,
        speculative: MacSpeculativeSession? = nil
    ) {
        let settings = activeSettings ?? settingsStore.load()
        let insertionTarget = targetOverride ?? MacInsertionTarget.captureFrontmost()
        // Single privacy verdict for the whole learning loop, taken NOW while
        // the user's target field is still focused (before the paste moves
        // focus). Reused by audio retention, journal writes and the observer so
        // a password field is refused everywhere, not just in the observer.
        let learnBlocked = MacLearningPrivacy.focusedBlockReason(
            bundleID: insertionTarget?.bundleIdentifier
        ) != nil
        activeSettings = nil
        isRecording = false
        audioService.setLevelHandler(nil)
        refreshEscapeCancellationState()
        floatingPanel.show(
            MacFloatingStatus(
                phase: .transcribing,
                title: MacL10n.tr("hud.processing_local"),
                detail: MacDeveloperModeStore.shared.isEnabled
                    ? "duration=\(String(format: "%.2f", clip.durationSeconds))s"
                    : MacL10n.tr("hud.polishing_text"),
                startedAt: nil
            )
        )

        let contextTask = contextPrepTask
        contextPrepTask = nil
        pipelineTask?.cancel()
        pipelineGeneration += 1
        let generation = pipelineGeneration
        pipelineTask = Task {
            let releaseTime = ContinuousClock.now
            // Harvest the during-recording preparation; falls back to live
            // capture inside the pipeline when unavailable (e.g. instant stop).
            let prepared = await contextTask?.value
            defer {
                // Only the newest pipeline may clear shared state; a cancelled
                // predecessor finishing late must not wipe its successor.
                if generation == pipelineGeneration {
                    pipelineTask = nil
                }
                refreshEscapeCancellationState()
                try? FileManager.default.removeItem(at: clip.url)
            }
            do {
                // Insertion is driven here (not inside the pipeline) so both
                // modes get target-app protection: we re-activate the app the
                // user was in at release time before posting Cmd+V.
                var pipeline = makePipeline(for: settings, prepared: prepared)
                let loadedEngineName = "mlx:\(MacSpeculativeEngines.shared.loadedModelName ?? SpeculativePolishAssets.modelName)"
                if let speculative {
                    // Release → final transcript → committed polish. In input
                    // mode, the rest of the pipeline (hotwords, rule floor,
                    // guards, journal, paste) runs unchanged. In two-step
                    // translate mode, step 1 polishes the source here and opens
                    // the review card immediately while step 2 translates.
                    let outcome = try await speculative.finish(deadlineMS: ComposeRequest.defaultInputDeadlineMS)
                    let trace = outcome.trace
                    MacLearningDebugLog.log(
                        "speculative: mode=\(settings.mode.rawValue) t_asr=\(outcome.releaseToTranscriptMS)ms commit=\(outcome.commitMS)ms final=\(trace?.finalSource ?? "-") endpoints=\(trace?.endpoints.count ?? 0) started=\(trace?.started ?? 0) cancelled=\(trace?.cancelled ?? 0) failure=\(outcome.failure ?? "none")"
                    )
                    if !outcome.transcript.isEmpty {
                        pipeline.asrEngine = StreamedTranscriptASREngine(transcript: outcome.transcript)
                        pipeline.textEngine = SpeculativeComposeEngine(
                            polishedText: outcome.polished,
                            unavailableReason: outcome.failure ?? "unavailable",
                            engineName: loadedEngineName
                        )

                        if settings.mode == .translate {
                            let step1Result = try await pipeline.run(
                                PipelineRunRequest(
                                    platform: .macOS,
                                    mode: .input,
                                    sampleText: "",
                                    audioPath: clip.url.path,
                                    sourceLanguage: settings.sourceLanguage,
                                    targetLanguage: nil,
                                    insertPolicy: settings.insertPolicy,
                                    preferredInsertLanguage: settings.preferredInsertLanguage,
                                    insertionStrategy: .none
                                )
                            )
                            guard !Task.isCancelled else {
                                return
                            }
                            let historyPool = prepared?.correctionExamples
                                ?? activeMemoryStore.recentCorrectionExamples(limit: 200)
                            let composeObservability = MacComposeObservability(
                                engine: step1Result.compose.engine,
                                durationMS: step1Result.trace.stages.first { $0.name == "compose" }?.durationMS ?? 0,
                                warnings: step1Result.compose.warnings,
                                contextSource: prepared == nil ? "release_live" : "recording_prepared",
                                historyHitCount: OllamaTextIntelligenceEngine.relevantCorrectionExampleCount(
                                    text: step1Result.correction.correctedText,
                                    examples: historyPool
                                )
                            )
                            let direction = TranslationLanguageResolver.resolvedDirection(
                                text: step1Result.compose.polishedText,
                                configuredSourceLanguage: settings.sourceLanguage,
                                configuredTargetLanguage: settings.effectiveTargetLanguage ?? settings.targetLanguage
                            )
                            let elapsedMS = releaseTime.duration(to: ContinuousClock.now).milliseconds
                            let audioRef = learnBlocked ? nil : MacAudioClipVault.store(
                                clipAt: clip.url,
                                sessionID: step1Result.session.id.uuidString
                            )
                            presentTwoStepTranslationReview(
                                step1Result: step1Result,
                                sourceLanguage: direction.sourceLanguage,
                                targetLanguage: direction.targetLanguage,
                                elapsedMS: elapsedMS,
                                preferredInsertLanguage: settings.preferredInsertLanguage,
                                target: insertionTarget,
                                audioRef: audioRef,
                                learnBlocked: learnBlocked,
                                composeObservability: composeObservability
                            )
                            return
                        }
                    }
                }
                let result = try await pipeline.run(
                    PipelineRunRequest(
                        platform: .macOS,
                        mode: settings.mode,
                        sampleText: "",
                        audioPath: clip.url.path,
                        sourceLanguage: settings.sourceLanguage,
                        targetLanguage: settings.effectiveTargetLanguage,
                        insertPolicy: settings.insertPolicy,
                        preferredInsertLanguage: settings.preferredInsertLanguage,
                        insertionStrategy: .none
                    )
                )
                let historyPool = prepared?.correctionExamples
                    ?? activeMemoryStore.recentCorrectionExamples(limit: 200)
                let composeObservability = MacComposeObservability(
                    engine: result.compose.engine,
                    durationMS: result.trace.stages.first {
                        $0.name == "compose" || $0.name == "compose_bilingual"
                    }?.durationMS ?? 0,
                    warnings: result.compose.warnings,
                    contextSource: prepared == nil ? "release_live" : "recording_prepared",
                    historyHitCount: OllamaTextIntelligenceEngine.relevantCorrectionExampleCount(
                        text: result.correction.correctedText,
                        examples: historyPool
                    )
                )
                guard !Task.isCancelled else {
                    return
                }

                // Retry-redictation detection: quick re-recording of highly
                // similar content within the window is negative feedback on
                // the previous output. Deterministic (time + mode + edit
                // distance) — no model in this loop, misses are acceptable,
                // false positives are not.
                if let previous = lastInsertion,
                   Date().timeIntervalSince(previous.at) <= 30,
                   previous.mode == settings.mode {
                    let similarity = VeloraTextSimilarity.normalizedSimilarity(result.asr.text, previous.asrText)
                    if similarity >= 0.55 {
                        MacCorrectionJournal.recordRetryRedictation(
                            previous: previous,
                            newASRText: result.asr.text,
                            similarity: similarity
                        )
                        lastInsertion = nil
                    }
                }

                // Translate mode with no translation at all (compose and the
                // fallback engine both failed): never auto-paste source-only
                // text into the target app — copy it and say why.
                if settings.mode == .translate, result.translation == nil {
                    MacClipboard.write(result.finalText)
                    floatingPanel.show(
                        MacFloatingStatus(
                            phase: .error,
                            title: "译文不可用，原文已复制",
                            detail: result.compose.warnings.joined(separator: ","),
                            startedAt: nil
                        )
                    )
                    return
                }

                // Translate ALWAYS goes through the confirmation overlay
                // (product decision 2026-07-05): translated output cannot be
                // self-checked by the user mid-flight, so the user decides —
                // not model confidence. Input mode stays direct-insert.
                if settings.mode == .translate {
                    let elapsedMS = releaseTime.duration(to: ContinuousClock.now).milliseconds
                    // Vault the clip before the deferred cleanup deletes it;
                    // a cancelled review removes it again. Skipped entirely for
                    // privacy-blocked targets.
                    let audioRef = learnBlocked ? nil : MacAudioClipVault.store(
                        clipAt: clip.url,
                        sessionID: result.session.id.uuidString
                    )
                    presentTranslationReview(
                        result: result,
                        elapsedMS: elapsedMS,
                        preferredInsertLanguage: settings.preferredInsertLanguage,
                        target: insertionTarget,
                        audioRef: audioRef,
                        learnBlocked: learnBlocked,
                        composeObservability: composeObservability
                    )
                    return
                }

                let matchedSnippet: VeloraSnippet? = settings.mode == .input
                    ? (MacSnippetModel.shared.match(utterance: result.finalText)
                        ?? MacSnippetModel.shared.match(utterance: result.asr.text))
                    : nil
                let textToInsert = matchedSnippet?.expansion ?? result.finalText

                let insertStart = ContinuousClock.now
                let outcome = MacPasteboardInserter.insert(textToInsert, target: insertionTarget)
                let insertMS = insertStart.duration(to: ContinuousClock.now).milliseconds
                // wall_ms is release-to-insert including the real paste work;
                // computing it before insertion would hide the protection cost.
                let elapsedMS = releaseTime.duration(to: ContinuousClock.now).milliseconds
                switch outcome {
                case .inserted:
                    lastInsertion = MacLastInsertionRecord(
                        finalText: textToInsert,
                        asrText: result.asr.text,
                        appliedEdits: result.correction.edits + result.compose.edits,
                        targetBundleID: insertionTarget?.bundleIdentifier,
                        mode: settings.mode,
                        at: Date()
                    )
                    startUndoWatch()
                    // Learning loop (only when the target isn't a privacy-
                    // blocked surface AND this wasn't a deterministic voice
                    // snippet expansion, whose payload often holds private PII
                    // such as email, phone, address, or booking links).
                    if !learnBlocked && matchedSnippet == nil {
                        let sessionID = result.session.id.uuidString
                        let audioRef = MacAudioClipVault.store(clipAt: clip.url, sessionID: sessionID)
                        memoryStore?.touchRecalledTerms(in: textToInsert)
                        MacCorrectionJournal.recordInsertion(
                            sessionID: sessionID,
                            mode: settings.mode,
                            asrText: result.asr.text,
                            polishedText: result.compose.polishedText,
                            finalText: textToInsert,
                            appliedEdits: result.correction.edits + result.compose.edits,
                            targetBundleID: insertionTarget?.bundleIdentifier,
                            language: result.asr.language,
                            audioRef: audioRef,
                            composeObservability: composeObservability
                        )
                        if let insertionTarget {
                            postInsertObserver.begin(
                                MacPostInsertObserver.PendingObservation(
                                    sessionID: sessionID,
                                    mode: settings.mode,
                                    insertedText: textToInsert,
                                    asrText: result.asr.text,
                                    polishedText: result.compose.polishedText,
                                    appliedEdits: result.correction.edits + result.compose.edits,
                                    targetPID: insertionTarget.processIdentifier,
                                    targetBundleID: insertionTarget.bundleIdentifier,
                                    language: result.asr.language
                                )
                            )
                        }
                    }
                    let toastTitle = matchedSnippet.map { MacL10n.tr("hud.snippet_expanded", $0.trigger) }
                        ?? MacL10n.tr("hud.inserted")
                    let toastDetail: String
                    if MacDeveloperModeStore.shared.isEnabled {
                        let warningsSuffix = result.compose.warnings.isEmpty
                            ? ""
                            : " ⚠︎\(result.compose.warnings.joined(separator: ","))"
                        toastDetail = "wall_ms=\(elapsedMS) insert_ms=\(insertMS)\(warningsSuffix) \(textToInsert.oneLinePreview(maxLength: 96))"
                    } else {
                        toastDetail = textToInsert.oneLinePreview(maxLength: 96)
                    }
                    floatingPanel.show(
                        MacFloatingStatus(
                            phase: .inserted,
                            title: toastTitle,
                            detail: toastDetail,
                            startedAt: nil
                        )
                    )
                    MacSoundCue.inserted()
                    floatingPanel.hide(after: 1.0)
                case .copiedNeedsAccessibility:
                    floatingPanel.show(
                        MacFloatingStatus(
                            phase: .review,
                            title: "已复制，等待授权",
                            detail: "结果已复制，需开启无障碍权限后才能自动上屏。\(MacControllerCopy.name) 菜单 -> 打开无障碍设置。\(textToInsert.oneLinePreview(maxLength: 56))",
                            startedAt: nil
                        )
                    )
                case .targetUnavailable:
                    MacLearningDebugLog.log("insert outcome: target_unavailable")
                    floatingPanel.show(
                        MacFloatingStatus(
                            phase: .review,
                            title: "目标应用不可用，已复制",
                            detail: "原目标窗口无法唤回。结果已在剪贴板，请手动粘贴。\(textToInsert.oneLinePreview(maxLength: 56))",
                            startedAt: nil
                        )
                    )
                case .failedToWrite:
                    floatingPanel.show(
                        MacFloatingStatus(
                            phase: .error,
                            title: "上屏失败",
                            detail: "无法写入剪贴板 \(textToInsert.oneLinePreview(maxLength: 72))",
                            startedAt: nil
                        )
                    )
                }
            } catch is CancellationError {
                return
            } catch PipelineError.asrUnavailable("no_speech_detected") {
                MacLearningDebugLog.log("pipeline: no_speech_detected")
                // Silence is a normal outcome, not a failure — quiet hint only.
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .idle,
                        title: MacL10n.tr("hud.no_speech"),
                        detail: "",
                        startedAt: nil
                    )
                )
                floatingPanel.hide(after: 1.6)
            } catch {
                // Dev-gated breadcrumb: a failed pipeline is otherwise only a
                // 1.6s floating panel nobody can read after the fact.
                MacLearningDebugLog.log("pipeline error: \(error)")
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .error,
                        title: "处理失败",
                        detail: VeloraErrorPresenter.message(for: error),
                        startedAt: nil
                    )
                )
            }
        }
        refreshEscapeCancellationState()
    }

    private func presentTranslationReview(
        result: PipelineRunResult,
        elapsedMS: Int,
        preferredInsertLanguage: String,
        target: MacInsertionTarget?,
        audioRef: String? = nil,
        learnBlocked: Bool = false,
        composeObservability: MacComposeObservability
    ) {
        guard let translation = result.translation else {
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .error,
                    title: "缺少译文",
                    detail: "translation_result_missing",
                    startedAt: nil
                )
            )
            return
        }

        let preferredSelection: MacTranslationReviewSelection =
            TranslationLanguageResolver.normalizedLanguage(preferredInsertLanguage)
                == TranslationLanguageResolver.normalizedLanguage(translation.mode.sourceLanguage)
            ? .source
            : .target
        let review = MacPendingTranslationReview(
            sourceText: translation.correctedSourceText,
            targetText: translation.targetText,
            sourceLanguage: translation.mode.sourceLanguage,
            targetLanguage: translation.mode.targetLanguage,
            modeSummary: "\(TranslationLanguageResolver.displayName(for: translation.mode.sourceLanguage)) → \(TranslationLanguageResolver.displayName(for: translation.mode.targetLanguage))",
            latencyDetail: "wall_ms=\(elapsedMS)",
            warnings: translation.warnings,
            asrText: result.asr.text,
            polishedText: result.compose.polishedText,
            sessionID: result.session.id.uuidString,
            audioRef: audioRef,
            learnBlocked: learnBlocked,
            appliedEdits: result.correction.edits + result.compose.edits,
            target: target,
            composeObservability: composeObservability,
            preferredSelection: preferredSelection
        )
        pendingReview = review
        refreshEscapeCancellationState()
        reviewPanel.show(review)
    }

    private func presentTwoStepTranslationReview(
        step1Result: PipelineRunResult,
        sourceLanguage: String,
        targetLanguage: String,
        elapsedMS: Int,
        preferredInsertLanguage: String,
        target: MacInsertionTarget?,
        audioRef: String?,
        learnBlocked: Bool,
        composeObservability: MacComposeObservability
    ) {
        let preferredSelection: MacTranslationReviewSelection =
            TranslationLanguageResolver.normalizedLanguage(preferredInsertLanguage)
                == TranslationLanguageResolver.normalizedLanguage(sourceLanguage)
            ? .source
            : .target
        let review = MacPendingTranslationReview(
            sourceText: step1Result.compose.polishedText,
            targetText: "",
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            modeSummary: "\(TranslationLanguageResolver.displayName(for: sourceLanguage)) → \(TranslationLanguageResolver.displayName(for: targetLanguage))",
            latencyDetail: "polish_ms=\(elapsedMS)",
            warnings: step1Result.correction.warnings + step1Result.compose.warnings,
            asrText: step1Result.asr.text,
            polishedText: step1Result.compose.polishedText,
            sessionID: step1Result.session.id.uuidString,
            audioRef: audioRef,
            learnBlocked: learnBlocked,
            appliedEdits: step1Result.correction.edits + step1Result.compose.edits,
            target: target,
            composeObservability: composeObservability,
            preferredSelection: preferredSelection
        )
        floatingPanel.hide(after: 0)
        pendingReview = review
        refreshEscapeCancellationState()
        reviewPanel.show(review, awaitingInitialTranslation: true)
        startTranslationStep2(for: review, sourceText: review.sourceText, isInitial: true)
    }

    private func quickASRAndPolishContext() -> (
        xasrHotwords: [String],
        qwenHotwords: [String],
        polishContext: PolishContext
    ) {
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let privacyBlocked = MacLearningPrivacy.focusedBlockReason(bundleID: bundleID) != nil
        let screen = privacyBlocked ? (windowTitle: "", nearbyText: "") : MacContextProvider.quickScreenContext()
        let appCategory = MacAppStyleStore.shared.resolve(bundleID: bundleID, windowTitle: screen.windowTitle)
        let glossary: [HotwordCandidate]
        if let store = memoryStore {
            glossary = store.activeHotwordTerms(limit: 20)
        } else {
            glossary = []
        }
        let extractedXASR = ScreenTermExtractor.extract(
            windowTitle: screen.windowTitle,
            nearbyText: screen.nearbyText,
            glossary: glossary,
            limit: 20
        )
        let xasrHotwords = VeloraStarterHotwords.merged(
            userHotwords: extractedXASR,
            screenTerms: [],
            includeStarterPack: MacStarterHotwordsSettings.isEnabled,
            limit: 24
        )
        let qwenHotwords = ScreenTermExtractor.extractForQwenASR(
            windowTitle: screen.windowTitle,
            nearbyText: screen.nearbyText,
            glossary: glossary,
            limit: 8
        )
        let contextTerms = privacyBlocked ? [] : Array(extractedXASR.prefix(12))
        return (xasrHotwords, qwenHotwords, PolishContext(app: appCategory, terms: contextTerms))
    }

    private func swapPendingReviewLanguages() {
        guard var review = pendingReview else { return }
        let newSource = review.targetLanguage
        let newTarget = review.sourceLanguage
        review.sourceLanguage = newSource
        review.targetLanguage = newTarget
        review.modeSummary = "\(TranslationLanguageResolver.displayName(for: newSource)) → \(TranslationLanguageResolver.displayName(for: newTarget))"
        pendingReview = review
        reviewPanel.updateReviewMetadata(review)
        retranslatePendingReview()
    }

    private func retranslatePendingReview() {
        guard let review = pendingReview else {
            return
        }

        let editedSource = reviewPanel.editedSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !editedSource.isEmpty else {
            return
        }

        startTranslationStep2(for: review, sourceText: editedSource, isInitial: false)
    }

    private func startTranslationStep2(
        for review: MacPendingTranslationReview,
        sourceText: String,
        isInitial: Bool
    ) {
        translationStepTask?.cancel()
        reviewPanel.setRetranslating(true)
        translationStepTask = Task { [weak self] in
            defer {
                if self?.pendingReview?.id == review.id {
                    self?.reviewPanel.setRetranslating(false)
                }
            }
            do {
                let target = try await Self.translateStep2(
                    text: sourceText,
                    sourceLanguage: review.sourceLanguage,
                    targetLanguage: review.targetLanguage,
                    onPartial: { [weak self] partial in
                        Task { @MainActor in
                            guard self?.pendingReview?.id == review.id else { return }
                            self?.reviewPanel.updateStreamingTarget(partial)
                        }
                    }
                )
                guard !Task.isCancelled, self?.pendingReview?.id == review.id else {
                    return
                }
                if target.isEmpty {
                    if isInitial {
                        self?.reviewPanel.finishInitialTranslationWithError("译文超时，可按 ⌘R 重试或上屏原文")
                    } else {
                        self?.reviewPanel.showRetranslateIssue("重译超时，保留原译文")
                    }
                } else {
                    if isInitial {
                        self?.pendingReview?.targetText = target
                        self?.reviewPanel.applyInitialTranslation(target)
                    } else {
                        self?.reviewPanel.updateTarget(target)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self?.pendingReview?.id == review.id else {
                    return
                }
                let message = VeloraErrorPresenter.message(for: error)
                if isInitial {
                    self?.reviewPanel.finishInitialTranslationWithError(message)
                } else {
                    self?.reviewPanel.showRetranslateIssue(message)
                }
            }
        }
    }

    /// Step 2 of two-step translate (and ⌘R re-translate): uses the loaded v6
    /// MLX model (streaming tokens live) when available, falling back to Ollama.
    private static func translateStep2(
        text: String,
        sourceLanguage: String,
        targetLanguage: String,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        if MacSpeculativePolishSettings.isEnabled, MacSpeculativeEngines.shared.supportsV6Modes {
            do {
                if let mlx = try await DeadlineRunner.run(
                    deadlineMS: ComposeRequest.defaultTranslateDeadlineMS,
                    operation: {
                        try await MacSpeculativeEngines.shared.translate(
                            text: text,
                            sourceLanguage: sourceLanguage,
                            targetLanguage: targetLanguage,
                            onPartial: onPartial
                        )
                    }
                ) {
                    let translated = (mlx?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !translated.isEmpty {
                        await MacLearningDebugLog.log(
                            "translate_step2: engine=mlx wall=\(Int(mlx?.stats.wallMS ?? 0))ms out=\(mlx?.stats.outputTokens ?? 0)"
                        )
                        return translated
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                await MacLearningDebugLog.log("translate_step2: mlx failed (\(error)), falling back to ollama")
            }
        }

        let output = try await OllamaTranslationEngine().translate(
            LocalTranslationRequest(
                sourceText: text,
                correctedSourceText: text,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                context: ContextSnapshot(appBundle: "app.velora.review.retranslate", mode: .translate),
                glossary: [],
                deadlineMS: ComposeRequest.defaultTranslateDeadlineMS
            )
        )
        return output.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runCommandPipeline(
        with clip: MacRecordedAudioClip,
        session: MacCommandSession,
        target: MacInsertionTarget?
    ) {
        isRecording = false
        audioService.setLevelHandler(nil)
        refreshEscapeCancellationState()
        floatingPanel.show(
            MacFloatingStatus(
                phase: .transcribing,
                title: "正在执行指令",
                detail: MacDeveloperModeStore.shared.isEnabled
                    ? "duration=\(String(format: "%.2f", clip.durationSeconds))s"
                    : "正在生成结果…",
                startedAt: nil
            )
        )

        pipelineTask?.cancel()
        pipelineGeneration += 1
        let generation = pipelineGeneration
        pipelineTask = Task {
            let releaseTime = ContinuousClock.now
            defer {
                if generation == pipelineGeneration {
                    pipelineTask = nil
                }
                refreshEscapeCancellationState()
                try? FileManager.default.removeItem(at: clip.url)
            }
            do {
                let outcome = try await session.finish(deadlineMS: 12_000)
                guard !Task.isCancelled else { return }
                MacLearningDebugLog.log(
                    "command: t_asr=\(outcome.releaseToTranscriptMS)ms cmd=\(outcome.commandMS)ms delivery=\(outcome.result?.delivery.rawValue ?? "-") failure=\(outcome.failure ?? "none")"
                )
                if outcome.failure == "empty_instruction" {
                    floatingPanel.show(MacFloatingStatus(phase: .idle, title: "没有听到指令", detail: "", startedAt: nil))
                    floatingPanel.hide(after: 1.6)
                    return
                }
                guard let result = outcome.result, !result.text.isEmpty else {
                    floatingPanel.show(
                        MacFloatingStatus(
                            phase: .error,
                            title: "指令执行失败",
                            detail: outcome.failure ?? "empty_output",
                            startedAt: nil
                        )
                    )
                    return
                }

                let elapsedMS = releaseTime.duration(to: ContinuousClock.now).milliseconds
                switch result.delivery {
                case .replace, .insert:
                    let insertOutcome = MacPasteboardInserter.insert(result.text, target: target)
                    let verb = result.delivery == .replace ? "已替换" : "已插入"
                    switch insertOutcome {
                    case .inserted:
                        floatingPanel.show(
                            MacFloatingStatus(
                                phase: .inserted,
                                title: verb,
                                detail: MacDeveloperModeStore.shared.isEnabled
                                    ? "wall_ms=\(elapsedMS) \(result.text.oneLinePreview(maxLength: 96))"
                                    : result.text.oneLinePreview(maxLength: 96),
                                startedAt: nil
                            )
                        )
                        floatingPanel.hide(after: 1.2)
                    case .copiedNeedsAccessibility:
                        floatingPanel.show(
                            MacFloatingStatus(
                                phase: .review,
                                title: "已复制，等待授权",
                                detail: "结果已复制，开启无障碍权限后可自动\(verb)。",
                                startedAt: nil
                            )
                        )
                    case .targetUnavailable:
                        floatingPanel.show(
                            MacFloatingStatus(
                                phase: .review,
                                title: "目标应用不可用，已复制",
                                detail: result.text.oneLinePreview(maxLength: 72),
                                startedAt: nil
                            )
                        )
                    case .failedToWrite:
                        floatingPanel.show(
                            MacFloatingStatus(
                                phase: .error,
                                title: "写入剪贴板失败",
                                detail: "pasteboard_write_failed",
                                startedAt: nil
                            )
                        )
                    }
                case .notify:
                    floatingPanel.hide(after: 0)
                    let pending = MacPendingCommandResult(
                        instruction: outcome.instruction,
                        body: result.text,
                        latencyDetail: "wall_ms=\(elapsedMS)",
                        target: target
                    )
                    pendingCommandResult = pending
                    refreshEscapeCancellationState()
                    commandResultPanel.show(pending)
                }
            } catch is CancellationError {
                return
            } catch {
                MacLearningDebugLog.log("command error: \(error)")
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .error,
                        title: "指令失败",
                        detail: VeloraErrorPresenter.message(for: error),
                        startedAt: nil
                    )
                )
            }
        }
        refreshEscapeCancellationState()
    }

    private func copyCommandResult(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        MacClipboard.write(trimmed)
        dismissCommandResult()
        floatingPanel.show(MacFloatingStatus(phase: .inserted, title: "已复制回答", detail: trimmed.oneLinePreview(maxLength: 80), startedAt: nil))
        floatingPanel.hide(after: 1.0)
    }

    private func insertCommandResult(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = pendingCommandResult?.target
        guard !trimmed.isEmpty else { return }
        dismissCommandResult()
        let outcome = MacPasteboardInserter.insert(trimmed, target: target)
        if case .inserted = outcome {
            floatingPanel.show(MacFloatingStatus(phase: .inserted, title: "已插入", detail: trimmed.oneLinePreview(maxLength: 80), startedAt: nil))
            floatingPanel.hide(after: 1.0)
        } else {
            MacClipboard.write(trimmed)
            floatingPanel.show(MacFloatingStatus(phase: .review, title: "已复制", detail: trimmed.oneLinePreview(maxLength: 80), startedAt: nil))
            floatingPanel.hide(after: 1.5)
        }
    }

    private func dismissCommandResult() {
        pendingCommandResult = nil
        commandResultPanel.hide()
        refreshEscapeCancellationState()
    }

    private func runABComparisonPipeline(
        with clip: MacRecordedAudioClip,
        session: MacABComparisonSession
    ) {
        let settings = activeSettings ?? settingsStore.load()
        let insertionTarget = MacInsertionTarget.captureFrontmost()
        let learnBlocked = MacLearningPrivacy.focusedBlockReason(
            bundleID: insertionTarget?.bundleIdentifier
        ) != nil
        activeSettings = nil
        isRecording = false
        audioService.setLevelHandler(nil)
        refreshEscapeCancellationState()
        floatingPanel.show(
            MacFloatingStatus(
                phase: .transcribing,
                title: "A/B 对比处理中",
                detail: "X-ASR 流式 vs Qwen3-ASR 分句",
                startedAt: nil
            )
        )

        let contextTask = contextPrepTask
        contextPrepTask = nil
        pipelineTask?.cancel()
        abTrackBTask?.cancel()
        abTrackBTask = nil
        pipelineGeneration += 1
        let generation = pipelineGeneration

        pipelineTask = Task {
            let prepared = await contextTask?.value
            let sessionID = UUID().uuidString
            let audioRef: String? = learnBlocked
                ? nil
                : MacAudioClipVault.store(clipAt: clip.url, sessionID: sessionID)
            defer {
                if generation == pipelineGeneration {
                    pipelineTask = nil
                }
                refreshEscapeCancellationState()
                if audioRef == nil {
                    try? FileManager.default.removeItem(at: clip.url)
                }
            }

            do {
                let firstSide = session.firstSide
                let secondSide = session.secondSide
                let outcomeFirst = try await session.finishFirst(deadlineMS: ComposeRequest.defaultInputDeadlineMS)
                guard !Task.isCancelled else {
                    session.cancel()
                    return
                }
                let candidateFirst = await Self.buildABCandidate(
                    side: firstSide,
                    outcome: outcomeFirst,
                    prepared: prepared,
                    settings: settings
                )
                let detectedLang = TranslationLanguageResolver.dominantLanguage(
                    in: outcomeFirst.transcript,
                    candidates: ["zh", "en"]
                ) ?? settings.sourceLanguage

                let pending = MacPendingABComparison(
                    sessionID: sessionID,
                    language: detectedLang,
                    target: insertionTarget,
                    audioRef: audioRef,
                    learnBlocked: learnBlocked,
                    firstFinishedSide: firstSide,
                    candidateA: firstSide == .trackA ? candidateFirst : .loading(side: .trackA),
                    candidateB: firstSide == .trackB ? candidateFirst : .loading(side: .trackB)
                )
                floatingPanel.hide(after: 0)
                pendingABComparison = pending
                refreshEscapeCancellationState()
                abComparisonPanel.show(pending)

                abTrackBTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let outcomeSecond = try await session.finishSecond(deadlineMS: ComposeRequest.defaultInputDeadlineMS)
                        guard !Task.isCancelled, self.pendingABComparison?.sessionID == sessionID else {
                            return
                        }
                        let candidateSecond = await Self.buildABCandidate(
                            side: secondSide,
                            outcome: outcomeSecond,
                            prepared: prepared,
                            settings: settings
                        )
                        if var current = self.pendingABComparison, current.sessionID == sessionID {
                            if secondSide == .trackA {
                                current.candidateA = candidateSecond
                            } else {
                                current.candidateB = candidateSecond
                            }
                            self.pendingABComparison = current
                            self.abComparisonPanel.updateCandidate(candidateSecond)
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        let failed = MacABComparisonCandidate(
                            side: secondSide,
                            asrText: "",
                            polishedText: "",
                            asrMS: 0,
                            polishMS: 0,
                            warnings: ["error"],
                            draftTag: "",
                            isLoading: false,
                            failure: VeloraErrorPresenter.message(for: error)
                        )
                        if var current = self.pendingABComparison, current.sessionID == sessionID {
                            if secondSide == .trackA {
                                current.candidateA = failed
                            } else {
                                current.candidateB = failed
                            }
                            self.pendingABComparison = current
                            self.abComparisonPanel.updateCandidate(failed)
                        }
                    }
                }
            } catch is CancellationError {
                session.cancel()
                return
            } catch {
                session.cancel()
                floatingPanel.show(
                    MacFloatingStatus(
                        phase: .error,
                        title: "A/B 对比失败",
                        detail: VeloraErrorPresenter.message(for: error),
                        startedAt: nil
                    )
                )
            }
        }
        refreshEscapeCancellationState()
    }

    private static func buildABCandidate(
        side: MacABSide,
        outcome: MacSpeculativeSession.Outcome,
        prepared: MacPreparedPipelineContext?,
        settings: VeloraRuntimeSettings
    ) async -> MacABComparisonCandidate {
        let trimmedTranscript = outcome.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty else {
            return MacABComparisonCandidate(
                side: side,
                asrText: "",
                polishedText: "",
                asrMS: outcome.releaseToTranscriptMS,
                polishMS: outcome.commitMS,
                warnings: [outcome.failure ?? "empty_transcript"],
                draftTag: "",
                isLoading: false,
                failure: outcome.failure ?? "empty_transcript"
            )
        }
        let engineName = "mlx:\(MacSpeculativeEngines.shared.loadedModelName ?? SpeculativePolishAssets.modelName)"
        let composeEngine = SpeculativeComposeEngine(
            polishedText: outcome.polished,
            unavailableReason: outcome.failure ?? "unavailable",
            engineName: engineName
        )
        let snapshot = prepared?.snapshot ?? ContextSnapshot(
            appBundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "",
            windowTitle: "",
            selectedText: "",
            nearbyText: "",
            mode: .input
        )
        let glossary = prepared?.hotwords ?? []
        let lang = TranslationLanguageResolver.dominantLanguage(in: trimmedTranscript, candidates: ["zh", "en"])
            ?? settings.sourceLanguage
        let composeRes = (try? await composeEngine.compose(
            ComposeRequest(
                text: trimmedTranscript,
                mode: .input,
                sourceLanguage: lang,
                targetLanguage: nil,
                context: snapshot,
                glossary: glossary
            )
        ))
        let finalPolished = composeRes?.polishedText ?? (outcome.polished ?? trimmedTranscript)
        let warnings = composeRes?.warnings ?? (outcome.failure.map { [$0] } ?? [])
        let draftTag: String
        if let trace = outcome.trace {
            if trace.finalSource == "reused" {
                draftTag = "草稿命中"
            } else if let stats = trace.finalStats, stats.draftTokens > 0 {
                let pct = min(100, Int((Double(stats.acceptedDraftTokens) / Double(max(1, stats.outputTokens)) * 100).rounded()))
                draftTag = "草稿复用 \(pct)%"
            } else {
                draftTag = "新生成"
            }
        } else {
            draftTag = ""
        }
        return MacABComparisonCandidate(
            side: side,
            asrText: trimmedTranscript,
            polishedText: finalPolished,
            asrMS: outcome.releaseToTranscriptMS,
            polishMS: outcome.commitMS,
            warnings: warnings,
            draftTag: draftTag,
            isLoading: false,
            failure: outcome.failure
        )
    }

    private func confirmABComparison(side: MacABSide, text: String) {
        guard let pending = pendingABComparison else { return }
        let insertText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !insertText.isEmpty else { return }

        abTrackBTask?.cancel()
        abTrackBTask = nil
        pendingABComparison = nil
        abComparisonPanel.hide()
        refreshEscapeCancellationState()

        let chosen = side == .trackA ? pending.candidateA : pending.candidateB
        let outcome = MacPasteboardInserter.insert(insertText, target: pending.target)
        switch outcome {
        case .inserted:
            MacSoundCue.inserted()
            lastInsertion = MacLastInsertionRecord(
                finalText: insertText,
                asrText: chosen.asrText,
                appliedEdits: [],
                targetBundleID: pending.target?.bundleIdentifier,
                mode: .input,
                at: Date()
            )
            startUndoWatch()
            var learnedTerms: [String] = []
            if !pending.learnBlocked {
                memoryStore?.touchRecalledTerms(in: insertText)
                if insertText != chosen.polishedText, let store = memoryStore {
                    let analysis = VeloraEditAnalyzer.analyze(
                        inserted: chosen.polishedText,
                        userFinal: insertText
                    )
                    var handledTargets = Set<String>()
                    if !analysis.isRewrite {
                        for block in analysis.blocks where block.kind == .asrFix {
                            guard block.after.count >= 2 else { continue }
                            store.addManualTerm(
                                term: block.before,
                                replacement: block.after,
                                language: pending.language
                            )
                            handledTargets.insert(block.after.lowercased())
                            if !learnedTerms.contains(block.after) {
                                learnedTerms.append(block.after)
                            }
                        }
                    }
                    // Also learn standalone proper-noun / tech ASCII hotwords introduced
                    // from cross-script or heavy ASR mishearings (e.g. `酿 -> Neon`,
                    // `v815.6 -> Opus 5.6`) as biasing-only entries (`term == replacement`),
                    // feeding BOTH X-ASR and Qwen3-ASR without risky hard replacements.
                    for properWord in VeloraEditAnalyzer.extractStandaloneProperHotwords(
                        inserted: chosen.polishedText,
                        userFinal: insertText,
                        excluding: handledTargets
                    ) {
                        if store.addBiasingHotword(properWord, language: pending.language),
                           !learnedTerms.contains(where: { $0.caseInsensitiveCompare(properWord) == .orderedSame }) {
                            learnedTerms.append(properWord)
                        }
                    }
                }
                MacCorrectionJournal.recordABChoice(
                    sessionID: pending.sessionID,
                    winner: side,
                    firstFinishedSide: pending.firstFinishedSide,
                    insertedText: insertText,
                    candidateA: pending.candidateA,
                    candidateB: pending.candidateB,
                    targetBundleID: pending.target?.bundleIdentifier,
                    language: pending.language,
                    audioRef: pending.audioRef
                )
                MacCorrectionJournal.recordInsertion(
                    sessionID: pending.sessionID,
                    mode: .input,
                    asrText: chosen.asrText,
                    polishedText: chosen.polishedText,
                    finalText: insertText,
                    appliedEdits: [],
                    targetBundleID: pending.target?.bundleIdentifier,
                    language: pending.language,
                    audioRef: pending.audioRef,
                    composeObservability: MacComposeObservability(
                        engine: "ab:\(side.rawValue)+mlx:\(MacSpeculativeEngines.shared.loadedModelName ?? SpeculativePolishAssets.modelName)",
                        durationMS: chosen.totalMS,
                        warnings: chosen.warnings,
                        contextSource: "ab_compare",
                        historyHitCount: 0
                    )
                )
                if let target = pending.target {
                    postInsertObserver.begin(
                        MacPostInsertObserver.PendingObservation(
                            sessionID: pending.sessionID,
                            mode: .input,
                            insertedText: insertText,
                            asrText: chosen.asrText,
                            polishedText: chosen.polishedText,
                            appliedEdits: [],
                            targetPID: target.processIdentifier,
                            targetBundleID: target.bundleIdentifier,
                            language: pending.language
                        )
                    )
                }
            }
            let learnedSuffix = learnedTerms.isEmpty
                ? ""
                : " · 已记住热词 \(learnedTerms.joined(separator: ", "))"
            floatingPanel.show(
                MacFloatingStatus(
                    phase: .inserted,
                    title: "已上屏 · \(side.label)\(learnedSuffix)",
                    detail: "松手 \(chosen.totalMS)ms · \(insertText.oneLinePreview(maxLength: 84))",
                    startedAt: nil
                )
            )
            floatingPanel.hide(after: 1.2)
        case .copiedNeedsAccessibility:
            floatingPanel.show(
                MacFloatingStatus(phase: .review, title: "已复制，等待授权", detail: "请开启无障碍权限", startedAt: nil)
            )
        case .targetUnavailable:
            floatingPanel.show(
                MacFloatingStatus(phase: .review, title: "目标应用不可用，已复制", detail: insertText.oneLinePreview(maxLength: 72), startedAt: nil)
            )
        case .failedToWrite:
            floatingPanel.show(
                MacFloatingStatus(phase: .error, title: "上屏失败", detail: "pasteboard_write_failed", startedAt: nil)
            )
        }
    }

    private func dismissABComparison() {
        abTrackBTask?.cancel()
        abTrackBTask = nil
        if let audioRef = pendingABComparison?.audioRef {
            MacAudioClipVault.remove(reference: audioRef)
        }
        pendingABComparison = nil
        abComparisonPanel.hide()
        refreshEscapeCancellationState()
    }

    /// Watches for ⌘Z in the target app shortly after an insertion — a strong
    /// negative signal we can capture WITHOUT reading any app content (we only
    /// observe the key chord, never text). Auto-expires with the window.
    private func startUndoWatch() {
        stopUndoWatch()
        undoMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.modifierFlags.contains(.command),
                  event.charactersIgnoringModifiers?.lowercased() == "z" else {
                return
            }
            Task { @MainActor in
                self?.handlePotentialUndo()
            }
        }
        undoWatchExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else {
                return
            }
            self?.stopUndoWatch()
        }
    }

    private func stopUndoWatch() {
        if let undoMonitor {
            NSEvent.removeMonitor(undoMonitor)
            self.undoMonitor = nil
        }
        undoWatchExpiry?.cancel()
        undoWatchExpiry = nil
    }

    private func handlePotentialUndo() {
        guard let record = lastInsertion,
              Date().timeIntervalSince(record.at) <= 30,
              let targetBundleID = record.targetBundleID,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == targetBundleID else {
            return
        }

        MacCorrectionJournal.recordUndoAfterInsert(
            record: record,
            secondsAfterInsert: Date().timeIntervalSince(record.at)
        )
        stopUndoWatch()
        lastInsertion = nil
    }

    private func modeTitle(for settings: VeloraRuntimeSettings) -> String {
        switch settings.mode {
        case .input:
            return MacL10n.tr("hud.dictating")
        case .translate:
            return MacL10n.tr("hud.translating", TranslationLanguageResolver.displayName(for: settings.targetLanguage))
        }
    }

    private func makePipeline(
        for settings: VeloraRuntimeSettings,
        prepared: MacPreparedPipelineContext? = nil
    ) -> PipelineOrchestrator {
        PipelineOrchestrator(
            asrEngine: senseVoiceEngine
                ?? WhisperCLIASREngine(configuration: .configuration(for: settings.asrModelMode)),
            contextProvider: prepared.map { MacPreparedContextProvider(snapshot: $0.snapshot) }
                ?? MacContextProvider() as any ContextProvider,
            memoryStore: prepared.map {
                MacPreparedMemoryStore(
                    hotwords: $0.hotwords,
                    correctionExamples: $0.correctionExamples
                )
            }
                ?? activeMemoryStore,
            textEngine: OllamaTextIntelligenceEngine(),
            translationEngine: OllamaTranslationEngine(),
            insertionEngine: MacPasteboardInsertionEngine()
        )
    }
}

