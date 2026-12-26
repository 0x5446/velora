import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI
import Velora

enum MacWorkspaceTab: String, CaseIterable, Identifiable {
    case home
    case history
    case dictionary
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return MacL10n.tr("tab.home")
        case .history: return MacL10n.tr("tab.history")
        case .dictionary: return MacL10n.tr("tab.dictionary")
        case .settings: return MacL10n.tr("tab.settings")
        }
    }

    var icon: String {
        switch self {
        case .home: return "waveform.badge.mic"
        case .history: return "clock.arrow.circlepath"
        case .dictionary: return "character.book.closed"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// Velora 2.0 Sidebar Workspace:
/// - Home (stats, live engine/permission status, interactive sandbox, recent dictations)
/// - History (searchable timeline, Raw ASR vs Polished diff, 1-click Add-to-Dictionary, copy/delete)
/// - Dictionary & Per-App Styles (personal hotword dictionary + v7 `<app>` style rules)
/// - Shortcuts, Models, Privacy & Developer tools
struct MacWorkspaceView: View {
    var onOpenOnboarding: () -> Void

    @State private var selectedTab: MacWorkspaceTab = .home
    @StateObject private var history = MacHistoryStore()
    @StateObject private var dictionary = MacDictionaryModel()
    @StateObject private var hotKeys = MacHotKeySettingsModel()
    @StateObject private var viewModel = PrototypePipelineViewModel()
    @StateObject private var audioRecorder = MacAudioRecorderViewModel()
    @ObservedObject private var appStyles = MacAppStyleStore.shared
    @ObservedObject private var developerMode = MacDeveloperModeStore.shared
    @ObservedObject private var snippets = MacSnippetModel.shared

    @State private var accessibilityTrusted = AXIsProcessTrusted()
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var fnKeyStatus = MacSystemFnKeyInspector.currentStatus()
    @State private var loadedPolishModelName = MacSpeculativeEngines.shared.loadedModelName
    @State private var isLoadingPolishModel = MacSpeculativeEngines.shared.isLoadingModel
    @State private var isIdleUnloaded = MacSpeculativeEngines.shared.isIdleUnloaded
    @State private var isQwenASRReady = MacSpeculativeEngines.shared.isQwenASRReady
    @State private var isLoadingQwenASR = MacSpeculativeEngines.shared.isLoadingQwenASR
    @State private var qwenASRDisplayName = MacSpeculativeEngines.shared.qwenASRDisplayName

    // Home sandbox
    @State private var sandboxText = ""
    @FocusState private var sandboxFocused: Bool

    // History filters & inline Add-to-Dictionary sheet
    @State private var historyQuery = ""
    @State private var historyModeFilter = "all"
    @State private var expandedDiffIDs = Set<String>()
    @State private var copiedEntryID: String?
    @State private var dictSheetDraft: DictionaryQuickAddDraft?

    // Dictionary, Snippets & Per-App Styles
    @State private var dictionarySubtab = 0 // 0 = 词典, 1 = 快捷短语, 2 = 应用风格
    @State private var dictionarySearch = ""
    @State private var newDictionaryTerm = ""
    @State private var newDictionaryReplacement = ""
    @State private var starterHotwordsEnabled = MacStarterHotwordsSettings.isEnabled
    @State private var newSnippetTrigger = ""
    @State private var newSnippetExpansion = ""
    @State private var runningApps: [(bundleID: String, name: String, defaultCategory: VeloraAppCategory)] = []
    @State private var selectedOverrideBundleID = ""
    @State private var selectedOverrideCategory: VeloraAppCategory = .chat

    // Settings
    @AppStorage(OllamaLocalClient.residentKeepAliveDefaultsKey) private var keepModelResident = false
    @AppStorage(MacSpeculativePolishSettings.enabledKey) private var speculativePolishEnabled = true
    @State private var selectedASRModeState: MacASRArchitectureMode = MacSpeculativePolishSettings.asrArchitectureMode
    @State private var selectedPolishProfileState: SpeculativePolishProfile = MacSpeculativePolishSettings.modelProfile
    @State private var selectedLanguagePreset: VeloraLanguagePreset = MacLanguagePresetSettings.current
    @State private var selectedIdleUnloadPolicy: VeloraIdleUnloadPolicy = MacSpeculativePolishSettings.idleUnloadPolicy
    @State private var launchAtLoginEnabled = MacLaunchAtLogin.isEnabled
    @State private var launchAtLoginError: String?
    @State private var audioInputDevices: [MacAudioInputDevice] = MacAudioInputDeviceManager.availableInputDevices()
    @State private var selectedInputDeviceUID: String = MacAudioInputDeviceManager.preferredDeviceUID
    @AppStorage(MacHotKeyTriggerStyle.defaultsKey) private var triggerStyleRaw = MacHotKeyTriggerStyle.hybrid.rawValue
    @AppStorage(MacHUDTranscriptSettings.enabledKey) private var hudLiveTranscript = true
    @AppStorage(MacSoundFeedbackSettings.enabledKey) private var soundFeedbackEnabled = true
    @AppStorage(MacLearningSettings.learningEnabledKey) private var learningEnabled = true
    @AppStorage(MacLearningSettings.audioRetentionKey) private var retainAudioClips = false
    @AppStorage(MacLearningSettings.diagnosticLoggingEnabledKey) private var diagnosticLoggingEnabled = false
    @State private var systemProbeStatus = ""
    @State private var vaultSizeLabel = ""
    @State private var showClearHistoryConfirm = false
    @State private var isExportingDiagnostics = false
    @State private var diagnosticStatusMessage = ""
    @State private var diagnosticLogBytes: Int64 = MacLearningDebugLog.logSizeBytes

    private struct DictionaryQuickAddDraft: Identifiable {
        let id = UUID()
        var term: String
        var replacement: String
        var suggestions: [VeloraTextDiff.CorrectionPair]
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider().overlay(Color.veloraBorder)
            detailPane
        }
        .frame(minWidth: 760, idealWidth: 860, minHeight: 540, idealHeight: 620)
        .background(Color.veloraBackground)
        .onAppear {
            refreshAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshPermissions()
            refreshVaultSize()
        }
        .onReceive(NotificationCenter.default.publisher(for: MacCorrectionJournal.didRecordNotification)) { _ in
            history.refresh()
            dictionary.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: VeloraSettingsStore.didChangeNotification)) { _ in
            viewModel.reloadRuntimeSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: MacHotKeyStore.didChangeNotification)) { _ in
            hotKeys.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: MacSpeculativeEngines.didChangeNotification)) { _ in
            loadedPolishModelName = MacSpeculativeEngines.shared.loadedModelName
            isLoadingPolishModel = MacSpeculativeEngines.shared.isLoadingModel
            isIdleUnloaded = MacSpeculativeEngines.shared.isIdleUnloaded
            isQwenASRReady = MacSpeculativeEngines.shared.isQwenASRReady
            isLoadingQwenASR = MacSpeculativeEngines.shared.isLoadingQwenASR
            qwenASRDisplayName = MacSpeculativeEngines.shared.qwenASRDisplayName
            selectedASRModeState = MacSpeculativePolishSettings.asrArchitectureMode
            selectedPolishProfileState = MacSpeculativePolishSettings.modelProfile
        }
        .onChange(of: developerMode.isEnabled) { _, _ in
            selectedASRModeState = MacSpeculativePolishSettings.asrArchitectureMode
        }
        .onChange(of: viewModel.targetLanguage) { _, newTarget in
            if insertSide == .target {
                viewModel.preferredInsertLanguage = newTarget
            }
        }
        .sheet(item: $dictSheetDraft) { draft in
            QuickAddDictionarySheet(
                initialTerm: draft.term,
                initialReplacement: draft.replacement,
                suggestions: draft.suggestions,
                onSave: { term, replacement in
                    dictionary.add(term: term, replacement: replacement)
                    dictSheetDraft = nil
                },
                onCancel: {
                    dictSheetDraft = nil
                }
            )
        }
        .alert(MacL10n.tr("history.clear_confirm_title"), isPresented: $showClearHistoryConfirm) {
            Button(MacL10n.tr("common.cancel"), role: .cancel) {}
            Button(MacL10n.tr("history.clear_confirm_action"), role: .destructive) {
                history.clearAllHistory()
            }
        } message: {
            Text(MacL10n.tr("history.clear_confirm_message"))
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand header
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Color.veloraAccent)
                        .frame(width: 28, height: 28)
                        .background(Color.veloraAccentMuted.opacity(0.6), in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Velora")
                            .font(VeloraFont.display(16, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Text(MacL10n.tr("sidebar.tagline"))
                            .font(VeloraFont.caption(10))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                }
                engineStatusBadge
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider().overlay(Color.veloraBorder.opacity(0.7))

            // Nav items
            VStack(spacing: 4) {
                ForEach(MacWorkspaceTab.allCases) { tab in
                    sidebarButton(tab)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)

            Spacer()

            // Bottom quick action
            VStack(alignment: .leading, spacing: 8) {
                if !accessibilityTrusted || microphoneBlocked {
                    Button {
                        selectedTab = .home
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.veloraAccent)
                            Text(MacL10n.tr("sidebar.permissions_needed"))
                                .font(VeloraFont.caption(11, weight: .semibold))
                                .foregroundStyle(Color.veloraInkPrimary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.veloraAccentMuted.opacity(0.55), in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.veloraSuccess)
                    Text(MacL10n.tr("sidebar.offline_version", appVersion))
                        .font(VeloraFont.mono(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                .padding(.horizontal, 6)
            }
            .padding(12)
        }
        .frame(width: 196)
        .background(Color.veloraSurface)
    }

    private var engineStatusBadge: some View {
        HStack(spacing: 6) {
            if isLoadingPolishModel {
                ProgressView()
                    .controlSize(.mini)
                Text(MacL10n.tr("status.switching_model"))
            } else if isIdleUnloaded {
                Circle()
                    .fill(Color.veloraAccent)
                    .frame(width: 6, height: 6)
                Text(MacL10n.tr("status.gpu_sleeping"))
            } else if let loadedPolishModelName {
                Circle()
                    .fill(Color.veloraSuccess)
                    .frame(width: 6, height: 6)
                Text(
                    MacL10n.tr(
                        "status.engine_ready",
                        selectedASRMode.shortBadge,
                        SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: loadedPolishModelName, fallbackProfile: selectedPolishProfile)
                    )
                )
            } else {
                Circle()
                    .fill(Color.veloraAccent)
                    .frame(width: 6, height: 6)
                Text(MacL10n.tr("status.engine_standby"))
            }
        }
        .font(VeloraFont.caption(10, weight: .medium))
        .foregroundStyle(Color.veloraInkSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.veloraBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.veloraBorder, lineWidth: 1))
    }

    private func sidebarButton(_ tab: MacWorkspaceTab) -> some View {
        let active = selectedTab == tab
        return Button {
            selectedTab = tab
            if tab == .history { history.refresh() }
            if tab == .dictionary {
                dictionary.refresh()
                refreshRunningApps()
            }
            if tab == .settings { refreshVaultSize() }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.veloraAccent : Color.veloraInkSecondary)
                    .frame(width: 18)
                Text(tab.title)
                    .font(VeloraFont.body(13, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.veloraInkPrimary : Color.veloraInkSecondary)
                Spacer()
                if tab == .history && history.stats.todayCount > 0 {
                    Text("\(history.stats.todayCount)")
                        .font(VeloraFont.mono(10))
                        .foregroundStyle(active ? Color.veloraAccent : Color.veloraInkSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.veloraBackground, in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                active ? Color.veloraAccentMuted.opacity(0.55) : Color.clear,
                in: RoundedRectangle(cornerRadius: VeloraRadius.small)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail Switcher

    @ViewBuilder
    private var detailPane: some View {
        switch selectedTab {
        case .home:
            homeTab
        case .history:
            historyTab
        case .dictionary:
            dictionaryTab
        case .settings:
            settingsTab
        }
    }

    // MARK: - Tab 1: Home

    private var homeTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(MacL10n.tr("home.title"))
                            .font(VeloraFont.display(22, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Text(
                            MacL10n.tr(
                                "home.subtitle",
                                hotKeys.capturePreset.displayName,
                                hotKeys.translatePreset.displayName,
                                hotKeys.commandPreset.displayName
                            )
                        )
                        .font(VeloraFont.caption(12))
                        .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Spacer()
                    Button(MacL10n.tr("home.onboarding_button")) {
                        onOpenOnboarding()
                    }
                    .controlSize(.small)
                }

                if !accessibilityTrusted || microphoneBlocked {
                    permissionBanner
                }

                // Metrics Row
                HStack(spacing: 12) {
                    metricCard(title: MacL10n.tr("home.metric.today"), value: "\(history.stats.todayCount)", unit: MacL10n.tr("home.metric.unit_times"), icon: "waveform")
                    metricCard(title: MacL10n.tr("home.metric.total"), value: formattedNumber(history.stats.totalCharacters), unit: MacL10n.tr("home.metric.unit_chars"), icon: "text.alignleft")
                    metricCard(title: MacL10n.tr("home.metric.saved"), value: "\(history.stats.estimatedMinutesSaved)", unit: MacL10n.tr("home.metric.unit_min"), icon: "clock")
                }

                // Interactive Sandbox
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(MacL10n.tr("home.sandbox.title"), systemImage: "sparkles")
                            .font(VeloraFont.heading(14))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Spacer()
                        HStack(spacing: 6) {
                            keycapPill(hotKeys.capturePreset.displayName, label: MacL10n.tr("mode.dictate"))
                            keycapPill(hotKeys.translatePreset.displayName, label: MacL10n.tr("mode.translate"))
                            keycapPill(hotKeys.commandPreset.displayName, label: MacL10n.tr("mode.command"))
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $sandboxText)
                            .font(VeloraFont.body(14))
                            .foregroundStyle(Color.veloraInkPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(10)
                            .focused($sandboxFocused)
                        if sandboxText.isEmpty {
                            Text(MacL10n.tr("home.sandbox.placeholder", hotKeys.capturePreset.displayName, hotKeys.commandPreset.displayName))
                                .font(VeloraFont.body(13))
                                .foregroundStyle(Color.veloraInkSecondary.opacity(0.65))
                                .padding(15)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(minHeight: 132, maxHeight: 170)
                    .background(Color.veloraBackground, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                    .overlay(
                        RoundedRectangle(cornerRadius: VeloraRadius.medium)
                            .strokeBorder(sandboxFocused ? Color.veloraAccent : Color.veloraBorder, lineWidth: sandboxFocused ? 1.5 : 1)
                    )

                    HStack {
                        Text(MacL10n.tr("home.sandbox.tip"))
                            .font(VeloraFont.caption(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                        Spacer()
                        if !sandboxText.isEmpty {
                            Button(MacL10n.tr("common.copy")) {
                                MacClipboard.write(sandboxText)
                            }
                            .controlSize(.small)
                            Button(MacL10n.tr("common.clear")) {
                                sandboxText = ""
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(16)
                .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.large))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.large)
                        .strokeBorder(Color.veloraBorder, lineWidth: 1)
                )

                // Recent Activity Preview
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(MacL10n.tr("home.recent.title"))
                            .font(VeloraFont.heading(14))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Spacer()
                        if !history.entries.isEmpty {
                            Button(MacL10n.tr("home.recent.view_all", history.stats.totalCount)) {
                                selectedTab = .history
                            }
                            .buttonStyle(.plain)
                            .font(VeloraFont.caption(11, weight: .semibold))
                            .foregroundStyle(Color.veloraAccent)
                        }
                    }

                    if history.entries.isEmpty {
                        Text(MacL10n.tr("home.recent.empty", hotKeys.capturePreset.displayName))
                            .font(VeloraFont.body(12))
                            .foregroundStyle(Color.veloraInkSecondary)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                            .overlay(
                                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
                            )
                    } else {
                        VStack(spacing: 8) {
                            ForEach(history.entries.prefix(3)) { entry in
                                compactHistoryRow(entry)
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var permissionBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color.veloraAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text(MacL10n.tr("home.permission_banner.title"))
                    .font(VeloraFont.body(12, weight: .semibold))
                    .foregroundStyle(Color.veloraInkPrimary)
                Text(
                    [!accessibilityTrusted ? MacL10n.tr("home.permission_banner.ax_missing") : nil,
                     microphoneBlocked ? MacL10n.tr("home.permission_banner.mic_denied") : nil]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                )
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)
            }
            Spacer()
            if !accessibilityTrusted {
                Button(MacL10n.tr("home.permission_banner.enable_ax")) {
                    openPrivacyPane("Privacy_Accessibility")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(Color.veloraAccent)
            }
            if microphoneBlocked {
                Button(MacL10n.tr("home.permission_banner.enable_mic")) {
                    openPrivacyPane("Privacy_Microphone")
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color.veloraAccentMuted.opacity(0.45), in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraAccent.opacity(0.35), lineWidth: 1)
        )
    }

    private func metricCard(title: String, value: String, unit: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.veloraAccent)
                Text(title)
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(VeloraFont.display(22, weight: .semibold))
                    .foregroundStyle(Color.veloraInkPrimary)
                Text(unit)
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
    }

    private func keycapPill(_ key: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(VeloraFont.mono(10, weight: .semibold))
                .foregroundStyle(Color.veloraInkPrimary)
            Text(label)
                .font(VeloraFont.caption(10))
                .foregroundStyle(Color.veloraInkSecondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.veloraBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.veloraBorder, lineWidth: 1))
    }

    private func compactHistoryRow(_ entry: MacHistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.finalText)
                    .font(VeloraFont.body(13))
                    .foregroundStyle(Color.veloraInkPrimary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Text(relativeTimeString(entry.timestamp))
                    Text("·")
                    Text(entry.appDisplayName)
                    Text(entry.appCategory.shortBadge)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.veloraBackground, in: Capsule())
                }
                .font(VeloraFont.caption(10))
                .foregroundStyle(Color.veloraInkSecondary)
            }
            Spacer(minLength: 8)
            Button {
                copyEntry(entry)
            } label: {
                Image(systemName: copiedEntryID == entry.id ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12))
                    .foregroundStyle(copiedEntryID == entry.id ? Color.veloraSuccess : Color.veloraInkSecondary)
            }
            .buttonStyle(.borderless)
            .help(MacL10n.tr("history.copy_help"))
        }
        .padding(12)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
    }

    // MARK: - Tab 2: History + Diff + 1-Click Add to Dictionary

    private var filteredHistory: [MacHistoryEntry] {
        let q = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return history.entries.filter { entry in
            if historyModeFilter != "all" && entry.mode != historyModeFilter {
                return false
            }
            guard !q.isEmpty else { return true }
            return entry.finalText.lowercased().contains(q)
                || entry.asrText.lowercased().contains(q)
                || entry.appDisplayName.lowercased().contains(q)
        }
    }

    private var historyTab: some View {
        VStack(spacing: 0) {
            // Toolbar
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(MacL10n.tr("history.title"))
                        .font(VeloraFont.display(20, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Spacer()
                    Text(MacL10n.tr("history.count_local", filteredHistory.count))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                    Button {
                        history.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help(MacL10n.tr("history.refresh_help"))
                }

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(Color.veloraInkSecondary)
                            .font(.system(size: 12))
                        TextField(MacL10n.tr("history.search_placeholder"), text: $historyQuery)
                            .textFieldStyle(.plain)
                            .font(VeloraFont.body(12))
                        if !historyQuery.isEmpty {
                            Button {
                                historyQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Color.veloraInkSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                    .overlay(
                        RoundedRectangle(cornerRadius: VeloraRadius.small)
                            .strokeBorder(Color.veloraBorder, lineWidth: 1)
                    )

                    Picker(MacL10n.tr("history.filter_label"), selection: $historyModeFilter) {
                        Text(MacL10n.tr("history.filter_all")).tag("all")
                        Text(MacL10n.tr("mode.dictate")).tag("input")
                        Text(MacL10n.tr("mode.translate")).tag("translate")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider().overlay(Color.veloraBorder)

            if filteredHistory.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 28))
                        .foregroundStyle(Color.veloraInkSecondary.opacity(0.6))
                    Text(history.entries.isEmpty ? MacL10n.tr("history.empty_title") : MacL10n.tr("history.no_matches"))
                        .font(VeloraFont.heading(15))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text(MacL10n.tr("history.empty_subtitle"))
                        .font(VeloraFont.caption(12))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredHistory) { entry in
                            historyCard(entry)
                        }
                    }
                    .padding(20)
                }
            }
        }
    }

    private func historyCard(_ entry: MacHistoryEntry) -> some View {
        let diffExpanded = expandedDiffIDs.contains(entry.id)
        let targetForDiff = entry.polishedText.isEmpty ? entry.finalText : entry.polishedText
        let pairs = entry.hasRawDiff ? VeloraTextDiff.suggestedDictionaryPairs(raw: entry.asrText, polished: targetForDiff) : []

        return VStack(alignment: .leading, spacing: 10) {
            // Meta bar
            HStack(spacing: 8) {
                Text(entry.modeLabel)
                    .font(VeloraFont.caption(10, weight: .semibold))
                    .foregroundStyle(Color.veloraAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.veloraAccentMuted.opacity(0.55), in: Capsule())

                Text(entry.appDisplayName)
                    .font(VeloraFont.caption(11, weight: .medium))
                    .foregroundStyle(Color.veloraInkPrimary)

                Text(entry.appCategory.shortBadge)
                    .font(VeloraFont.mono(10))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.veloraBackground, in: Capsule())

                if let ms = entry.durationMS, ms > 0 {
                    Text("\(ms)ms")
                        .font(VeloraFont.mono(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                }

                Spacer()

                Text(formattedTimestamp(entry.timestamp))
                    .font(VeloraFont.mono(10))
                    .foregroundStyle(Color.veloraInkSecondary)
            }

            // Final text
            Text(entry.finalText)
                .font(VeloraFont.body(13.5))
                .foregroundStyle(Color.veloraInkPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Optional post-insert user edit note
            if let edited = entry.userEditedText, edited != entry.finalText {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "pencil.line")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.veloraSuccess)
                    Text(MacL10n.tr("history.post_edited", edited))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.veloraSuccess.opacity(0.08), in: RoundedRectangle(cornerRadius: VeloraRadius.small))
            }

            // Expandable Raw vs Polished Diff
            if diffExpanded && entry.hasRawDiff {
                VStack(alignment: .leading, spacing: 6) {
                    Text(MacL10n.tr("history.raw_diff_header"))
                        .font(VeloraFont.caption(10, weight: .semibold))
                        .foregroundStyle(Color.veloraInkSecondary)
                    Text(attributedDiff(raw: entry.asrText, polished: targetForDiff))
                        .font(VeloraFont.body(12.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(Color.veloraBackground, in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.small)
                        .strokeBorder(Color.veloraBorder, lineWidth: 1)
                )
            }

            // Action strip
            HStack(spacing: 10) {
                if entry.hasRawDiff {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            if diffExpanded {
                                expandedDiffIDs.remove(entry.id)
                            } else {
                                expandedDiffIDs.insert(entry.id)
                            }
                        }
                    } label: {
                        Label(diffExpanded ? MacL10n.tr("history.hide_diff") : MacL10n.tr("history.show_diff"), systemImage: "arrow.left.arrow.right")
                            .font(VeloraFont.caption(11))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.veloraInkSecondary)
                }

                Button {
                    let firstPair = pairs.first
                    dictSheetDraft = DictionaryQuickAddDraft(
                        term: firstPair?.from ?? "",
                        replacement: firstPair?.to ?? "",
                        suggestions: pairs
                    )
                } label: {
                    Label(MacL10n.tr("history.add_to_dict"), systemImage: "plus.circle")
                        .font(VeloraFont.caption(11, weight: .medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.veloraAccent)

                Spacer()

                Button {
                    copyEntry(entry)
                } label: {
                    Label(copiedEntryID == entry.id ? MacL10n.tr("common.copied") : MacL10n.tr("common.copy"), systemImage: copiedEntryID == entry.id ? "checkmark" : "doc.on.doc")
                        .font(VeloraFont.caption(11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(copiedEntryID == entry.id ? Color.veloraSuccess : Color.veloraInkSecondary)

                Button(role: .destructive) {
                    history.deleteEntry(entry)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.veloraInkSecondary.opacity(0.75))
                .help(MacL10n.tr("history.delete_help"))
            }
        }
        .padding(14)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
    }

    private func attributedDiff(raw: String, polished: String) -> AttributedString {
        var result = AttributedString()
        for seg in VeloraTextDiff.diff(raw: raw, polished: polished) {
            var part = AttributedString(seg.text)
            switch seg.kind {
            case .equal:
                part.foregroundColor = Color.veloraInkPrimary
            case .removed:
                part.foregroundColor = Color.veloraDanger
                part.strikethroughStyle = .single
                part.backgroundColor = Color.veloraDanger.opacity(0.10)
            case .added:
                part.foregroundColor = Color.veloraSuccess
                part.backgroundColor = Color.veloraSuccess.opacity(0.12)
            }
            result.append(part)
        }
        return result
    }

    // MARK: - Tab 3: Dictionary & Per-App Styles

    private var filteredTerms: [SQLiteMemoryStore.TermRecord] {
        let q = dictionarySearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return dictionary.terms }
        return dictionary.terms.filter {
            $0.term.lowercased().contains(q) || $0.replacement.lowercased().contains(q)
        }
    }

    private var dictionaryTab: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(MacL10n.tr("tab.dictionary"))
                        .font(VeloraFont.display(20, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text(MacL10n.tr("dict.subtitle"))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Spacer()
                Picker(MacL10n.tr("dict.subtab_label"), selection: $dictionarySubtab) {
                    Text(MacL10n.tr("dict.subtab_terms", dictionary.terms.count)).tag(0)
                    Text(MacL10n.tr("dict.subtab_snippets", snippets.snippets.count)).tag(1)
                    Text(MacL10n.tr("dict.subtab_styles")).tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 286)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider().overlay(Color.veloraBorder)

            if dictionarySubtab == 0 {
                dictionarySubView
            } else if dictionarySubtab == 1 {
                snippetsSubView
            } else {
                appStylesSubView
            }
        }
    }

    private var dictionarySubView: some View {
        VStack(spacing: 0) {
            // Quick Add + Search Bar
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField(MacL10n.tr("dict.term_placeholder"), text: $newDictionaryTerm)
                        .textFieldStyle(.roundedBorder)
                        .font(VeloraFont.body(12))
                    Image(systemName: "arrow.right")
                        .foregroundStyle(Color.veloraInkSecondary)
                    TextField(MacL10n.tr("dict.replacement_placeholder"), text: $newDictionaryReplacement)
                        .textFieldStyle(.roundedBorder)
                        .font(VeloraFont.body(12))
                    Button(MacL10n.tr("dict.add_term")) {
                        dictionary.add(term: newDictionaryTerm, replacement: newDictionaryReplacement)
                        newDictionaryTerm = ""
                        newDictionaryReplacement = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.veloraAccent)
                    .controlSize(.small)
                    .disabled(
                        newDictionaryTerm.trimmingCharacters(in: .whitespaces).isEmpty
                            || newDictionaryReplacement.trimmingCharacters(in: .whitespaces).isEmpty
                            || newDictionaryTerm == newDictionaryReplacement
                    )
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.veloraInkSecondary)
                    TextField(MacL10n.tr("dict.filter_placeholder"), text: $dictionarySearch)
                        .textFieldStyle(.plain)
                        .font(VeloraFont.body(12))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.small)
                        .strokeBorder(Color.veloraBorder, lineWidth: 1)
                )

                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.veloraAccent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(MacL10n.tr("dict.starter_pack_title", VeloraStarterHotwords.curatedTerms.count))
                            .font(VeloraFont.caption(11.5, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Text(MacL10n.tr("dict.starter_pack_detail"))
                            .font(VeloraFont.caption(10.5))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Spacer()
                    Toggle(MacL10n.tr("dict.starter_pack_toggle"), isOn: Binding(
                        get: { starterHotwordsEnabled },
                        set: { next in
                            starterHotwordsEnabled = next
                            MacStarterHotwordsSettings.isEnabled = next
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.small)
                        .strokeBorder(Color.veloraBorder, lineWidth: 1)
                )
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(filteredTerms.prefix(150)) { record in
                        MacDictionaryRowView(record: record, model: dictionary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                            .overlay(
                                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
                            )
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
            }
        }
    }

    private var snippetsSubView: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(MacL10n.tr("snippets.subtitle"))
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)

                HStack(spacing: 8) {
                    TextField(MacL10n.tr("snippets.trigger_placeholder"), text: $newSnippetTrigger)
                        .textFieldStyle(.roundedBorder)
                        .font(VeloraFont.body(12))
                        .frame(width: 170)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(Color.veloraInkSecondary)
                    TextField(MacL10n.tr("snippets.expansion_placeholder"), text: $newSnippetExpansion)
                        .textFieldStyle(.roundedBorder)
                        .font(VeloraFont.body(12))
                    Button(MacL10n.tr("snippets.add_button")) {
                        snippets.add(trigger: newSnippetTrigger, expansion: newSnippetExpansion)
                        newSnippetTrigger = ""
                        newSnippetExpansion = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.veloraAccent)
                    .controlSize(.small)
                    .disabled(
                        newSnippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || newSnippetExpansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)

            if snippets.snippets.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.badge.plus")
                        .font(.system(size: 26))
                        .foregroundStyle(Color.veloraInkSecondary.opacity(0.6))
                    Text(MacL10n.tr("snippets.empty_title"))
                        .font(VeloraFont.heading(14))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text(MacL10n.tr("snippets.empty_detail"))
                        .font(VeloraFont.caption(11.5))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(snippets.snippets) { snippet in
                            HStack(alignment: .center, spacing: 10) {
                                Toggle(MacL10n.tr("common.enable"), isOn: Binding(
                                    get: { snippet.isEnabled },
                                    set: { _ in snippets.toggle(snippet) }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(snippet.trigger)
                                        .font(VeloraFont.body(12.5, weight: .semibold))
                                        .foregroundStyle(snippet.isEnabled ? Color.veloraInkPrimary : Color.veloraInkSecondary)
                                    Text(snippet.expansion)
                                        .font(VeloraFont.caption(11.5))
                                        .foregroundStyle(Color.veloraInkSecondary)
                                        .lineLimit(2)
                                        .textSelection(.enabled)
                                }
                                Spacer(minLength: 8)
                                Button(role: .destructive) {
                                    snippets.remove(snippet)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(Color.veloraInkSecondary)
                                .help(MacL10n.tr("snippets.delete_help"))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                            .overlay(
                                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
                            )
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private var appStylesSubView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Canonical 6 styles overview
                VStack(alignment: .leading, spacing: 10) {
                    Text(MacL10n.tr("styles.auto_title"))
                        .font(VeloraFont.heading(14))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text(MacL10n.tr("styles.auto_subtitle"))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(VeloraAppCategory.allCases) { cat in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(cat.displayName)
                                        .font(VeloraFont.body(12, weight: .semibold))
                                        .foregroundStyle(Color.veloraInkPrimary)
                                    Spacer()
                                    Text(cat.shortBadge)
                                        .font(VeloraFont.caption(10, weight: .medium))
                                        .foregroundStyle(Color.veloraAccent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.veloraAccentMuted.opacity(0.45), in: Capsule())
                                }
                                Text(cat.styleDescription)
                                    .font(VeloraFont.caption(11))
                                    .foregroundStyle(Color.veloraInkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                            .overlay(
                                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
                            )
                        }
                    }
                }

                // Custom overrides
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("自定义应用风格覆盖")
                            .font(VeloraFont.heading(14))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Spacer()
                        Button("刷新运行中应用") {
                            refreshRunningApps()
                        }
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        Picker("选择应用", selection: $selectedOverrideBundleID) {
                            Text("选择运行中的应用…").tag("")
                            ForEach(runningApps, id: \.bundleID) { app in
                                Text("\(app.name) (默认 \(app.defaultCategory.shortBadge))").tag(app.bundleID)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)

                        Picker("目标风格", selection: $selectedOverrideCategory) {
                            ForEach(VeloraAppCategory.allCases) { cat in
                                Text(cat.shortBadge).tag(cat)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 110)

                        Button("保存规则") {
                            if let app = runningApps.first(where: { $0.bundleID == selectedOverrideBundleID }) {
                                appStyles.setOverride(bundleID: app.bundleID, appName: app.name, category: selectedOverrideCategory)
                                selectedOverrideBundleID = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.veloraAccent)
                        .controlSize(.small)
                        .disabled(selectedOverrideBundleID.isEmpty)
                    }

                    if appStyles.overrides.isEmpty {
                        Text("尚未配置自定义覆盖。常用应用（飞书/Slack/微信 → Chat，Cursor/VS Code/Xcode/终端 → Code，Notion/Obsidian/备忘录 → Doc，邮件/Gmail → Email，Raycast → Search）已内置自动识别。")
                            .font(VeloraFont.caption(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                            .overlay(
                                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
                            )
                    } else {
                        VStack(spacing: 8) {
                            ForEach(appStyles.overrides) { rule in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rule.appName)
                                            .font(VeloraFont.body(12.5, weight: .medium))
                                            .foregroundStyle(Color.veloraInkPrimary)
                                        Text(rule.bundleID)
                                            .font(VeloraFont.mono(10))
                                            .foregroundStyle(Color.veloraInkSecondary)
                                    }
                                    Spacer()
                                    Picker("风格", selection: Binding(
                                        get: { rule.category },
                                        set: { appStyles.setOverride(bundleID: rule.bundleID, appName: rule.appName, category: $0) }
                                    )) {
                                        ForEach(VeloraAppCategory.allCases) { cat in
                                            Text(cat.displayName).tag(cat)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 150)

                                    Button(role: .destructive) {
                                        appStyles.removeOverride(bundleID: rule.bundleID)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(Color.veloraInkSecondary)
                                }
                                .padding(10)
                                .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                                .overlay(
                                    RoundedRectangle(cornerRadius: VeloraRadius.medium)
                                        .strokeBorder(Color.veloraBorder, lineWidth: 1)
                                )
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    // MARK: - Tab 4: Shortcuts, Models, Privacy & Developer

    private var settingsTab: some View {
        Form {
            Section {
                Picker(MacL10n.tr("mode.dictate"), selection: $hotKeys.capturePreset) {
                    ForEach(MacHotKeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                Picker(MacL10n.tr("mode.translate"), selection: $hotKeys.translatePreset) {
                    ForEach(MacHotKeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                Picker(MacL10n.tr("mode.command"), selection: $hotKeys.commandPreset) {
                    ForEach(MacHotKeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                Picker(MacL10n.tr("settings.trigger_style"), selection: $triggerStyleRaw) {
                    ForEach(MacHotKeyTriggerStyle.allCases) { style in
                        Text(style.displayName).tag(style.rawValue)
                    }
                }
                Toggle(MacL10n.tr("settings.hud_live_transcript"), isOn: $hudLiveTranscript)
                Toggle(MacL10n.tr("settings.sound_feedback"), isOn: $soundFeedbackEnabled)
                Toggle(MacL10n.tr("settings.launch_at_login"), isOn: launchAtLoginBinding)
                if let launchAtLoginError {
                    Text(MacL10n.tr("settings.launch_at_login_error", launchAtLoginError))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraDanger)
                }
                Picker(MacL10n.tr("settings.language_preset"), selection: languagePresetBinding) {
                    Text("English").tag(VeloraLanguagePreset.english)
                    Text(MacL10n.tr("settings.lang_zh_en")).tag(VeloraLanguagePreset.zhEnBilingual)
                    Text(MacL10n.tr("settings.lang_multilingual")).tag(VeloraLanguagePreset.multilingual)
                }
                .pickerStyle(.segmented)
                if hotKeys.capturePreset.usesFunctionModifier, case .systemBound(let actionLabel) = fnKeyStatus {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "globe")
                            .foregroundStyle(Color.veloraAccent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(MacL10n.tr("onboarding.fn_warning_title", actionLabel))
                                .font(VeloraFont.body(12, weight: .semibold))
                            Text(MacL10n.tr("onboarding.fn_warning_detail"))
                                .font(VeloraFont.caption(11))
                                .foregroundStyle(Color.veloraInkSecondary)
                        }
                        Spacer()
                        Button(MacL10n.tr("settings.keyboard_settings")) { openKeyboardSettings() }
                            .controlSize(.small)
                    }
                }
                if let conflict = MacHotKeyConflictDetector.functionKeyConflict(for: hotKeys.preferences) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.veloraAccent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(conflict.title)
                                .font(VeloraFont.body(12, weight: .semibold))
                            Text(conflict.detail)
                                .font(VeloraFont.caption(11))
                                .foregroundStyle(Color.veloraInkSecondary)
                        }
                        Spacer()
                        Button(MacL10n.tr("settings.use_option_space")) { hotKeys.useSpaceFallback() }
                            .controlSize(.small)
                    }
                }
            } header: {
                Text(MacL10n.tr("settings.section.shortcuts"))
            } footer: {
                Text(MacL10n.tr("settings.shortcuts_footer"))
            }

            Section {
                HStack(spacing: 8) {
                    Picker(MacL10n.tr("settings.microphone"), selection: inputDeviceBinding) {
                        Text(MacL10n.tr("settings.mic_system_default")).tag("")
                        if !selectedInputDeviceUID.isEmpty,
                           !audioInputDevices.contains(where: { $0.uid == selectedInputDeviceUID }) {
                            Text(MacL10n.tr("settings.mic_disconnected")).tag(selectedInputDeviceUID)
                        }
                        ForEach(audioInputDevices) { device in
                            Text(device.isBluetooth ? MacL10n.tr("settings.mic_bluetooth_fmt", device.name) : device.name)
                                .tag(device.uid)
                        }
                    }
                    Button {
                        refreshAudioInputDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help(MacL10n.tr("settings.mic_refresh"))
                }
                if let selected = audioInputDevices.first(where: { $0.uid == selectedInputDeviceUID }), selected.isBluetooth {
                    Text(MacL10n.tr("settings.mic_bluetooth_hint"))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
            } header: {
                Text(MacL10n.tr("settings.section.audio_input"))
            }

            Section {
                let hwRec = VeloraHardwareRecommendation.recommend(languagePreset: selectedLanguagePreset)
                let qualityInstalled = SpeculativePolishAssets.isProfileInstalled(.quality)
                let fastInstalled = SpeculativePolishAssets.isProfileInstalled(.fast)
                Picker(MacL10n.tr("settings.polish_model"), selection: polishModelProfileBinding) {
                    Text(qualityInstalled ? MacL10n.tr("models.tier_4b") : MacL10n.tr("settings.tier_4b_missing"))
                        .tag(SpeculativePolishProfile.quality)
                    Text(fastInstalled ? MacL10n.tr("models.tier_17b") : MacL10n.tr("settings.tier_17b_missing"))
                        .tag(SpeculativePolishProfile.fast)
                }
                .pickerStyle(.segmented)
                .disabled(!(qualityInstalled && fastInstalled) && SpeculativePolishAssets.isProfileInstalled(selectedPolishProfile))
                HStack(spacing: 6) {
                    if isLoadingPolishModel {
                        ProgressView().controlSize(.small)
                        Text(MacL10n.tr("settings.model_switching"))
                    } else if isIdleUnloaded {
                        Image(systemName: "moon.zzz.fill")
                            .foregroundStyle(Color.veloraAccent)
                        Text(MacL10n.tr("settings.model_idle_unloaded", hwRec.physicalMemoryGB, hwRec.polishProfile.shortTierLabel))
                    } else if !SpeculativePolishAssets.isProfileInstalled(selectedPolishProfile) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        if let loadedPolishModelName {
                            Text(MacL10n.tr("settings.model_fallback_loaded", selectedPolishProfile.shortTierLabel, loadedPolishModelName))
                        } else {
                            Text(MacL10n.tr("settings.model_fallback_default", selectedPolishProfile.shortTierLabel))
                        }
                    } else if let loadedPolishModelName {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.veloraSuccess)
                        Text(MacL10n.tr("settings.model_ready", loadedPolishModelName, hwRec.physicalMemoryGB))
                    } else {
                        Text(MacL10n.tr("settings.model_lazy_ready", hwRec.physicalMemoryGB, hwRec.polishProfile.shortTierLabel))
                    }
                }
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)

                Picker(MacL10n.tr("settings.idle_unload"), selection: idleUnloadPolicyBinding) {
                    Text(MacL10n.tr("settings.idle_5m")).tag(VeloraIdleUnloadPolicy.fiveMinutes)
                    Text(MacL10n.tr("settings.idle_10m")).tag(VeloraIdleUnloadPolicy.tenMinutes)
                    Text(MacL10n.tr("settings.idle_30m")).tag(VeloraIdleUnloadPolicy.thirtyMinutes)
                    Text(MacL10n.tr("settings.idle_never")).tag(VeloraIdleUnloadPolicy.never)
                }

                Picker(MacL10n.tr("settings.asr_engine"), selection: asrModeBinding) {
                    ForEach(visibleASRModes) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                VStack(alignment: .leading, spacing: 4) {
                    Text(selectedASRMode.descriptionText)
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if selectedASRMode == .xasr {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.veloraSuccess)
                            Text(MacL10n.tr("settings.asr_xasr_active"))
                        } else if isLoadingQwenASR {
                            ProgressView().controlSize(.small)
                            Text(MacL10n.tr("settings.asr_qwen_warming", qwenASRDisplayName))
                        } else if isQwenASRReady {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.veloraSuccess)
                            Text(selectedASRMode == .abCompare
                                ? MacL10n.tr("settings.asr_ab_ready", qwenASRDisplayName)
                                : MacL10n.tr("settings.asr_qwen_ready", qwenASRDisplayName))
                        } else if MacSpeculativeEngines.qwenASRAssetsAvailable {
                            Text(MacL10n.tr("settings.asr_qwen_pending", qwenASRDisplayName))
                        } else {
                            Text(MacL10n.tr("settings.asr_qwen_missing"))
                        }
                    }
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                }

                Picker(MacL10n.tr("settings.translate_target"), selection: targetLanguageBinding) {
                    ForEach(targetLanguageOptions, id: \.self) { code in
                        Text(TranslationLanguageResolver.displayName(for: code)).tag(code)
                    }
                }
                Picker(MacL10n.tr("settings.translate_insert_side"), selection: insertSideBinding) {
                    Text(MacL10n.tr("settings.translate_side_target")).tag(MacInsertSide.target)
                    Text(MacL10n.tr("settings.translate_side_source")).tag(MacInsertSide.source)
                }
                .pickerStyle(.segmented)
            } header: {
                Text(MacL10n.tr("settings.section.models_translation"))
            } footer: {
                Text(selectedPolishProfile == .quality
                    ? MacL10n.tr("settings.polish_footer_4b")
                    : MacL10n.tr("settings.polish_footer_17b"))
            }

            Section {
                MacModelManagerView(mode: .settings)
            } header: {
                Text(MacL10n.tr("settings.section.model_manager"))
            }

            Section {
                Toggle(MacL10n.tr("settings.learning_enabled"), isOn: $learningEnabled)
                if learningEnabled {
                    Toggle(MacL10n.tr("settings.retain_audio"), isOn: $retainAudioClips)
                }
                HStack {
                    Text(MacL10n.tr("settings.local_cache"))
                    Spacer()
                    if !vaultSizeLabel.isEmpty {
                        Text(MacL10n.tr("settings.audio_cache_size", vaultSizeLabel))
                            .font(VeloraFont.mono(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Button(MacL10n.tr("history.clear_confirm_action")) {
                        showClearHistoryConfirm = true
                    }
                    .controlSize(.small)
                }
                HStack {
                    Text(MacL10n.tr("home.onboarding_button"))
                    Spacer()
                    Button(MacL10n.tr("settings.rerun_onboarding")) {
                        onOpenOnboarding()
                    }
                    .controlSize(.small)
                }
                HStack {
                    Text(MacL10n.tr("settings.updates_label"))
                    Spacer()
                    Button(MacL10n.tr("menu.check_updates")) {
                        Task { @MainActor in
                            await MacUpdatePresenter.checkAndPresent()
                        }
                    }
                    .controlSize(.small)
                }
                Toggle(MacL10n.tr("settings.developer_mode"), isOn: $developerMode.isEnabled)
            } header: {
                Text(MacL10n.tr("settings.section.privacy_about"))
            } footer: {
                Text(MacL10n.tr("settings.privacy_footer", appVersion))
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(MacL10n.tr("diagnostics.logging_toggle"), isOn: $diagnosticLoggingEnabled)
                    Text(MacL10n.tr("diagnostics.logging_hint"))
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MacL10n.tr("diagnostics.export_row_label"))
                        if diagnosticLogBytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: diagnosticLogBytes, countStyle: .file))
                                .font(VeloraFont.mono(10.5))
                                .foregroundStyle(Color.veloraInkSecondary)
                        }
                    }
                    Spacer()
                    if diagnosticLogBytes > 0 {
                        Button(MacL10n.tr("diagnostics.clear_log_button")) {
                            MacLearningDebugLog.clearLog()
                            diagnosticLogBytes = MacLearningDebugLog.logSizeBytes
                            diagnosticStatusMessage = MacL10n.tr("diagnostics.log_cleared")
                        }
                        .controlSize(.small)
                    }
                    Button(isExportingDiagnostics ? MacL10n.tr("diagnostics.exporting") : MacL10n.tr("diagnostics.export_button")) {
                        isExportingDiagnostics = true
                        diagnosticStatusMessage = ""
                        Task { @MainActor in
                            defer {
                                isExportingDiagnostics = false
                                diagnosticLogBytes = MacLearningDebugLog.logSizeBytes
                            }
                            do {
                                if let exported = try await MacDiagnosticsExporter.exportWithSavePanel() {
                                    diagnosticStatusMessage = MacL10n.tr(
                                        "diagnostics.export_success",
                                        exported.destinationURL.lastPathComponent,
                                        exported.crashReportCount
                                    )
                                }
                            } catch {
                                diagnosticStatusMessage = MacL10n.tr(
                                    "diagnostics.export_failed",
                                    error.localizedDescription
                                )
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(isExportingDiagnostics)
                    Button(MacL10n.tr("diagnostics.report_issue_button")) {
                        NSWorkspace.shared.open(MacDiagnosticsExporter.githubIssueURL())
                    }
                    .controlSize(.small)
                }

                if !diagnosticStatusMessage.isEmpty {
                    Text(diagnosticStatusMessage)
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(MacL10n.tr("diagnostics.section_title"))
            } footer: {
                Text(MacL10n.tr("diagnostics.footer"))
            }
            .onAppear {
                diagnosticLogBytes = MacLearningDebugLog.logSizeBytes
            }

            if developerMode.isEnabled {
                developerSections
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Color.veloraBackground)
    }

    @ViewBuilder
    private var developerSections: some View {
        Section("开发者 · 运行时") {
            Picker("模式", selection: $viewModel.mode) {
                ForEach(viewModel.modeOptions, id: \.rawValue) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            TextField("源语言", text: $viewModel.sourceLanguage)
            TextField("目标语言（自由填写）", text: $viewModel.targetLanguage)
            Toggle("输入模式：流式识别 + 本地 MLX 润色", isOn: $speculativePolishEnabled)
                .onChange(of: speculativePolishEnabled) { _, enabled in
                    if enabled, MacSpeculativeEngines.assetsAvailable {
                        MacSpeculativeEngines.shared.prewarm()
                    }
                }
            Toggle("旧链路 Ollama 常驻内存", isOn: $keepModelResident)
            LabeledContent("运行时") {
                Text(viewModel.runtimeSettingsSummary)
                    .font(VeloraFont.mono(11))
                    .textSelection(.enabled)
            }
        }

        Section("开发者 · 探针与文本实验室") {
            HStack(spacing: 10) {
                Button(audioRecorder.isRecording ? "停止录音测试" : "录音测试") {
                    audioRecorder.toggleRecording { clip in
                        viewModel.runAudio(platform: .macOS, audioPath: clip.url.path)
                    }
                }
                Button("插入探针文本") {
                    let text = "Velora probe \(Int(Date().timeIntervalSince1970))"
                    let outcome = MacPasteboardInserter.insert(text)
                    systemProbeStatus = "probe=\(outcome)"
                }
                Button("检查无障碍") {
                    systemProbeStatus = "accessibility_trusted=\(AXIsProcessTrusted()) pid=\(ProcessInfo.processInfo.processIdentifier)"
                }
            }
            if !systemProbeStatus.isEmpty || !audioRecorder.status.isEmpty {
                Text([audioRecorder.status, systemProbeStatus].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(VeloraFont.mono(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .textSelection(.enabled)
            }
            MacTextEditorPanel(title: "输入", text: $viewModel.sampleText, minHeight: 72)
            MacTextEditorPanel(title: "输出", text: $viewModel.outputText, minHeight: 72)
            HStack {
                Button(viewModel.isRunning ? "处理中…" : "运行文本测试") {
                    viewModel.run(platform: .macOS)
                }
                .disabled(viewModel.isRunning)
                Button("复制输出") {
                    viewModel.copyOutput()
                }
                .disabled(viewModel.outputText.isEmpty)
            }
            if !viewModel.diagnostics.isEmpty {
                Text(viewModel.diagnostics)
                    .font(VeloraFont.mono(10.5))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - Helpers

    private enum MacInsertSide: Hashable {
        case source
        case target
    }

    private var visibleASRModes: [MacASRArchitectureMode] {
        developerMode.isEnabled ? MacASRArchitectureMode.allCases : [.xasr, .qwen3Chunked]
    }

    private var selectedASRMode: MacASRArchitectureMode {
        if !developerMode.isEnabled && selectedASRModeState == .abCompare {
            return MacASRArchitectureMode.recommendedDefault
        }
        return selectedASRModeState
    }

    private var asrModeBinding: Binding<MacASRArchitectureMode> {
        Binding(
            get: { selectedASRMode },
            set: { newMode in
                guard newMode != selectedASRMode else { return }
                selectedASRModeState = newMode
                MacSpeculativePolishSettings.asrArchitectureMode = newMode
                MacSpeculativeEngines.shared.reloadASRArchitectureMode()
            }
        )
    }

    private var selectedPolishProfile: SpeculativePolishProfile {
        selectedPolishProfileState
    }

    private var polishModelProfileBinding: Binding<SpeculativePolishProfile> {
        Binding(
            get: { selectedPolishProfile },
            set: { newProfile in
                guard newProfile != selectedPolishProfile else { return }
                guard SpeculativePolishAssets.isProfileInstalled(newProfile) else { return }
                selectedPolishProfileState = newProfile
                MacSpeculativePolishSettings.modelProfile = newProfile
                if speculativePolishEnabled {
                    MacSpeculativeEngines.shared.reloadForCurrentProfile()
                }
            }
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLoginEnabled },
            set: { enabled in
                launchAtLoginError = MacLaunchAtLogin.setEnabled(enabled)
                launchAtLoginEnabled = MacLaunchAtLogin.isEnabled
            }
        )
    }

    private var languagePresetBinding: Binding<VeloraLanguagePreset> {
        Binding(
            get: { selectedLanguagePreset },
            set: { preset in
                selectedLanguagePreset = preset
                MacLanguagePresetSettings.current = preset
                viewModel.sourceLanguage = preset.defaultSourceLanguage
                viewModel.targetLanguage = preset.defaultTargetLanguage
                viewModel.preferredInsertLanguage = preset.defaultTargetLanguage
                selectedASRModeState = MacSpeculativePolishSettings.asrArchitectureMode
                MacSpeculativeEngines.shared.reloadASRArchitectureMode()
            }
        )
    }

    private var idleUnloadPolicyBinding: Binding<VeloraIdleUnloadPolicy> {
        Binding(
            get: { selectedIdleUnloadPolicy },
            set: { policy in
                selectedIdleUnloadPolicy = policy
                MacSpeculativePolishSettings.idleUnloadPolicy = policy
                MacSpeculativeEngines.shared.rescheduleIdleWeightUnload()
            }
        )
    }

    private var inputDeviceBinding: Binding<String> {
        Binding(
            get: { selectedInputDeviceUID },
            set: { uid in
                selectedInputDeviceUID = uid
                MacAudioInputDeviceManager.preferredDeviceUID = uid
            }
        )
    }

    private var insertSide: MacInsertSide {
        TranslationLanguageResolver.normalizedLanguage(viewModel.preferredInsertLanguage)
            == TranslationLanguageResolver.normalizedLanguage(viewModel.sourceLanguage)
            ? .source
            : .target
    }

    private var insertSideBinding: Binding<MacInsertSide> {
        Binding(
            get: { insertSide },
            set: { side in
                viewModel.preferredInsertLanguage = side == .source
                    ? viewModel.sourceLanguage
                    : viewModel.targetLanguage
            }
        )
    }

    private var targetLanguageBinding: Binding<String> {
        Binding(
            get: { TranslationLanguageResolver.normalizedLanguage(viewModel.targetLanguage) },
            set: { viewModel.targetLanguage = $0 }
        )
    }

    private var targetLanguageOptions: [String] {
        let source = TranslationLanguageResolver.normalizedLanguage(viewModel.sourceLanguage)
        var options = ["en", "zh", "ja", "ko"].filter { $0 != source }
        let current = TranslationLanguageResolver.normalizedLanguage(viewModel.targetLanguage)
        if !options.contains(current) { options.append(current) }
        return options
    }

    private var microphoneBlocked: Bool {
        microphoneStatus == .denied || microphoneStatus == .restricted
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0"
        if let sha = Bundle.main.object(forInfoDictionaryKey: "VeloraBuildCommit") as? String, !sha.isEmpty {
            return "\(short) (\(sha))"
        }
        return short
    }

    private func refreshAll() {
        refreshPermissions()
        history.refresh()
        dictionary.refresh()
        snippets.refresh()
        refreshRunningApps()
        refreshVaultSize()
        refreshAudioInputDevices()
        launchAtLoginEnabled = MacLaunchAtLogin.isEnabled
        starterHotwordsEnabled = MacStarterHotwordsSettings.isEnabled
        selectedASRModeState = MacSpeculativePolishSettings.asrArchitectureMode
        selectedPolishProfileState = MacSpeculativePolishSettings.modelProfile
        selectedLanguagePreset = MacLanguagePresetSettings.current
        selectedIdleUnloadPolicy = MacSpeculativePolishSettings.idleUnloadPolicy
        isIdleUnloaded = MacSpeculativeEngines.shared.isIdleUnloaded
    }

    private func refreshPermissions() {
        accessibilityTrusted = AXIsProcessTrusted()
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        fnKeyStatus = MacSystemFnKeyInspector.currentStatus()
    }

    private func refreshAudioInputDevices() {
        audioInputDevices = MacAudioInputDeviceManager.availableInputDevices()
        selectedInputDeviceUID = MacAudioInputDeviceManager.preferredDeviceUID
    }

    private func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func refreshRunningApps() {
        runningApps = appStyles.runningUserApps()
    }

    private func refreshVaultSize() {
        let bytes = MacAudioClipVault.totalBytes()
        if bytes <= 0 {
            vaultSizeLabel = "0 MB"
        } else {
            let mb = Double(bytes) / 1_048_576.0
            vaultSizeLabel = String(format: "%.1f MB", mb)
        }
    }

    private func copyEntry(_ entry: MacHistoryEntry) {
        MacClipboard.write(entry.finalText)
        copiedEntryID = entry.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if copiedEntryID == entry.id {
                copiedEntryID = nil
            }
        }
    }

    private func openPrivacyPane(_ pane: String) {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        )
    }

    private func formattedNumber(_ n: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private func relativeTimeString(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = MacL10n.preferredLocale
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func formattedTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

private struct QuickAddDictionarySheet: View {
    @State private var term: String
    @State private var replacement: String
    let suggestions: [VeloraTextDiff.CorrectionPair]
    var onSave: (String, String) -> Void
    var onCancel: () -> Void

    init(
        initialTerm: String,
        initialReplacement: String,
        suggestions: [VeloraTextDiff.CorrectionPair],
        onSave: @escaping (String, String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _term = State(initialValue: initialTerm)
        _replacement = State(initialValue: initialReplacement)
        self.suggestions = suggestions
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加到个人词典")
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)
            Text("手动添加的词条立即生效，同时用于本地 ASR 热词增强与润色纠错。")
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("从本次修改检测到的候选词：")
                        .font(VeloraFont.caption(10, weight: .semibold))
                        .foregroundStyle(Color.veloraInkSecondary)
                    HStack(spacing: 6) {
                        ForEach(suggestions.prefix(4), id: \.from) { pair in
                            Button("\(pair.from) → \(pair.to)") {
                                term = pair.from
                                replacement = pair.to
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("识别结果（误词）")
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                    TextField("例如：gymna", text: $term)
                        .textFieldStyle(.roundedBorder)
                }
                Image(systemName: "arrow.right")
                    .padding(.top, 14)
                    .foregroundStyle(Color.veloraInkSecondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("期望词")
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                    TextField("例如：Gemini", text: $replacement)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("保存词条") {
                    onSave(term, replacement)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.veloraAccent)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    term.trimmingCharacters(in: .whitespaces).isEmpty
                        || replacement.trimmingCharacters(in: .whitespaces).isEmpty
                        || term == replacement
                )
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Color.veloraBackground)
    }
}

private extension DictationMode {
    var displayName: String {
        switch self {
        case .input: return "输入"
        case .translate: return "翻译"
        }
    }
}
