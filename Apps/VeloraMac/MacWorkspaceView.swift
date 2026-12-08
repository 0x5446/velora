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
        case .home: return "首页"
        case .history: return "历史"
        case .dictionary: return "词典与风格"
        case .settings: return "快捷键与设置"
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

    @State private var accessibilityTrusted = AXIsProcessTrusted()
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var loadedPolishModelName = MacSpeculativeEngines.shared.loadedModelName
    @State private var isLoadingPolishModel = MacSpeculativeEngines.shared.isLoadingModel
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

    // Dictionary & Per-App Styles
    @State private var dictionarySubtab = 0 // 0 = 词典, 1 = 应用风格
    @State private var dictionarySearch = ""
    @State private var newDictionaryTerm = ""
    @State private var newDictionaryReplacement = ""
    @State private var runningApps: [(bundleID: String, name: String, defaultCategory: VeloraAppCategory)] = []
    @State private var selectedOverrideBundleID = ""
    @State private var selectedOverrideCategory: VeloraAppCategory = .chat

    // Settings
    @AppStorage(OllamaLocalClient.residentKeepAliveDefaultsKey) private var keepModelResident = false
    @AppStorage(MacSpeculativePolishSettings.enabledKey) private var speculativePolishEnabled = true
    @AppStorage(MacSpeculativePolishSettings.asrModeKey) private var asrModeRaw = MacASRArchitectureMode.abCompare.rawValue
    @AppStorage(MacSpeculativePolishSettings.modelProfileKey) private var polishModelProfileRaw = SpeculativePolishProfile.quality.rawValue
    @AppStorage(MacHotKeyTriggerStyle.defaultsKey) private var triggerStyleRaw = MacHotKeyTriggerStyle.hybrid.rawValue
    @AppStorage(MacHUDTranscriptSettings.enabledKey) private var hudLiveTranscript = true
    @AppStorage(MacSoundFeedbackSettings.enabledKey) private var soundFeedbackEnabled = true
    @AppStorage(MacLearningSettings.learningEnabledKey) private var learningEnabled = true
    @AppStorage(MacLearningSettings.audioRetentionKey) private var retainAudioClips = false
    @State private var systemProbeStatus = ""
    @State private var vaultSizeLabel = ""
    @State private var showClearHistoryConfirm = false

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
            isQwenASRReady = MacSpeculativeEngines.shared.isQwenASRReady
            isLoadingQwenASR = MacSpeculativeEngines.shared.isLoadingQwenASR
            qwenASRDisplayName = MacSpeculativeEngines.shared.qwenASRDisplayName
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
        .alert("清空全部本地历史记录？", isPresented: $showClearHistoryConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空历史", role: .destructive) {
                history.clearAllHistory()
            }
        } message: {
            Text("仅清除本机 corrections.jsonl 中的历史记录，个人词典不受影响。")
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
                        Text("100% 本地语音输入")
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
                            Text("权限待完善")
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
                    Text("纯离线 · v\(appVersion)")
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
                Text("切换模型中…")
            } else if let loadedPolishModelName {
                Circle()
                    .fill(Color.veloraSuccess)
                    .frame(width: 6, height: 6)
                Text(
                    "\(selectedASRMode.shortBadge) · "
                        + "\(SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: loadedPolishModelName, fallbackProfile: selectedPolishProfile)) 就绪"
                )
            } else {
                Circle()
                    .fill(Color.veloraAccent)
                    .frame(width: 6, height: 6)
                Text("端侧引擎待命")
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
                        Text("工作台")
                            .font(VeloraFont.display(22, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Text("随时在任意应用按下 \(hotKeys.capturePreset.displayName) 听写、\(hotKeys.translatePreset.displayName) 翻译、\(hotKeys.commandPreset.displayName) 语音指令")
                            .font(VeloraFont.caption(12))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Spacer()
                    Button("新手引导") {
                        onOpenOnboarding()
                    }
                    .controlSize(.small)
                }

                if !accessibilityTrusted || microphoneBlocked {
                    permissionBanner
                }

                // Metrics Row
                HStack(spacing: 12) {
                    metricCard(title: "今日听写", value: "\(history.stats.todayCount)", unit: "次", icon: "waveform")
                    metricCard(title: "累计输出", value: formattedNumber(history.stats.totalCharacters), unit: "字", icon: "text.alignleft")
                    metricCard(title: "预估节省", value: "\(history.stats.estimatedMinutesSaved)", unit: "分钟", icon: "clock")
                }

                // Interactive Sandbox
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("即时试说沙盒", systemImage: "sparkles")
                            .font(VeloraFont.heading(14))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Spacer()
                        HStack(spacing: 6) {
                            keycapPill(hotKeys.capturePreset.displayName, label: "听写")
                            keycapPill(hotKeys.translatePreset.displayName, label: "翻译")
                            keycapPill(hotKeys.commandPreset.displayName, label: "指令")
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
                            Text("点进这里，按住 \(hotKeys.capturePreset.displayName) 直接口述试试效果；也可以选中文字后按 \(hotKeys.commandPreset.displayName) 让 Velora 帮你改写或总结…")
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
                        Text("提示：试说包含「第一、第二、第三」或多段口述，会自动整理排版；热词会实时读取当前窗口上下文。")
                            .font(VeloraFont.caption(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                        Spacer()
                        if !sandboxText.isEmpty {
                            Button("复制") {
                                MacClipboard.write(sandboxText)
                            }
                            .controlSize(.small)
                            Button("清空") {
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
                        Text("最近记录")
                            .font(VeloraFont.heading(14))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Spacer()
                        if !history.entries.isEmpty {
                            Button("查看全部 (\(history.stats.totalCount)) →") {
                                selectedTab = .history
                            }
                            .buttonStyle(.plain)
                            .font(VeloraFont.caption(11, weight: .semibold))
                            .foregroundStyle(Color.veloraAccent)
                        }
                    }

                    if history.entries.isEmpty {
                        Text("暂无听写记录。点进上方沙盒按下 \(hotKeys.capturePreset.displayName) 开始第一句。")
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
                Text("还有权限未开启，可能影响自动上屏或录音")
                    .font(VeloraFont.body(12, weight: .semibold))
                    .foregroundStyle(Color.veloraInkPrimary)
                Text(
                    [!accessibilityTrusted ? "无障碍权限未授权" : nil, microphoneBlocked ? "麦克风权限被拒绝" : nil]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                )
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)
            }
            Spacer()
            if !accessibilityTrusted {
                Button("开启无障碍") {
                    openPrivacyPane("Privacy_Accessibility")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(Color.veloraAccent)
            }
            if microphoneBlocked {
                Button("开启麦克风") {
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
            .help("复制上屏文本")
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
                    Text("听写历史")
                        .font(VeloraFont.display(20, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Spacer()
                    Text("共 \(filteredHistory.count) 条 · 仅存本机")
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                    Button {
                        history.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("刷新历史")
                }

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(Color.veloraInkSecondary)
                            .font(.system(size: 12))
                        TextField("搜索内容、原始转写或应用名称…", text: $historyQuery)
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

                    Picker("模式", selection: $historyModeFilter) {
                        Text("全部").tag("all")
                        Text("听写").tag("input")
                        Text("翻译").tag("translate")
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
                    Text(history.entries.isEmpty ? "还没有本地听写记录" : "没有匹配的记录")
                        .font(VeloraFont.heading(15))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text("所有听写记录只在启用「从我的修改中学习」时保存在这台 Mac 的 Application Support 目录中。")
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
                    Text("上屏后你改为：\(edited)")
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
                    Text("原始识别 → 润色对比")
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
                        Label(diffExpanded ? "收起对比" : "查看原始对比", systemImage: "arrow.left.arrow.right")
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
                    Label("加入词典", systemImage: "plus.circle")
                        .font(VeloraFont.caption(11, weight: .medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.veloraAccent)

                Spacer()

                Button {
                    copyEntry(entry)
                } label: {
                    Label(copiedEntryID == entry.id ? "已复制" : "复制", systemImage: copiedEntryID == entry.id ? "checkmark" : "doc.on.doc")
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
                .help("删除此条记录")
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
                    Text("词典与风格")
                        .font(VeloraFont.display(20, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text("管理个人热词纠错，以及不同应用的润色风格（v7 `<app>` 协议）")
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Spacer()
                Picker("子页", selection: $dictionarySubtab) {
                    Text("个人词典 (\(dictionary.terms.count))").tag(0)
                    Text("应用风格").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider().overlay(Color.veloraBorder)

            if dictionarySubtab == 0 {
                dictionarySubView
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
                    TextField("识别误词（如 gymna）", text: $newDictionaryTerm)
                        .textFieldStyle(.roundedBorder)
                        .font(VeloraFont.body(12))
                    Image(systemName: "arrow.right")
                        .foregroundStyle(Color.veloraInkSecondary)
                    TextField("期望词（如 Gemini）", text: $newDictionaryReplacement)
                        .textFieldStyle(.roundedBorder)
                        .font(VeloraFont.body(12))
                    Button("添加词条") {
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
                    TextField("筛选已有词条…", text: $dictionarySearch)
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

    private var appStylesSubView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Canonical 6 styles overview
                VStack(alignment: .leading, spacing: 10) {
                    Text("自动识别的应用风格")
                        .font(VeloraFont.heading(14))
                        .foregroundStyle(Color.veloraInkPrimary)
                    Text("Velora 会根据当前聚焦的应用自动切换润色语气与格式，无需手动选择；你可以在下方为任意应用自定义覆盖规则。")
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
                                    Text("<\(cat.rawValue)>")
                                        .font(VeloraFont.mono(10))
                                        .foregroundStyle(Color.veloraAccent)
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
                Picker("听写", selection: $hotKeys.capturePreset) {
                    ForEach(MacHotKeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                Picker("翻译", selection: $hotKeys.translatePreset) {
                    ForEach(MacHotKeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                Picker("指令", selection: $hotKeys.commandPreset) {
                    ForEach(MacHotKeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                Picker("触发方式", selection: $triggerStyleRaw) {
                    ForEach(MacHotKeyTriggerStyle.allCases) { style in
                        Text(style.displayName).tag(style.rawValue)
                    }
                }
                Toggle("录音时显示实时转写字幕", isOn: $hudLiveTranscript)
                Toggle("柔和提示音", isOn: $soundFeedbackEnabled)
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
                        Button("改用 ⌥ Space") { hotKeys.useSpaceFallback() }
                            .controlSize(.small)
                    }
                }
            } header: {
                Text("快捷键与交互")
            } footer: {
                Text("智能混合模式：按住说话、松手即上屏；轻点进入免提长录音，再点结束。")
            }

            Section {
                let qualityInstalled = SpeculativePolishAssets.isProfileInstalled(.quality)
                let fastInstalled = SpeculativePolishAssets.isProfileInstalled(.fast)
                Picker("端侧润色模型", selection: polishModelProfileBinding) {
                    Text(qualityInstalled ? "4B 质量档" : "4B 质量档（未安装）")
                        .tag(SpeculativePolishProfile.quality)
                    Text(fastInstalled ? "1.7B 极速档" : "1.7B 极速档（未安装）")
                        .tag(SpeculativePolishProfile.fast)
                }
                .pickerStyle(.segmented)
                .disabled(!(qualityInstalled && fastInstalled) && SpeculativePolishAssets.isProfileInstalled(selectedPolishProfile))
                HStack(spacing: 6) {
                    if isLoadingPolishModel {
                        ProgressView().controlSize(.small)
                        Text("正在切换并预热模型…")
                    } else if !SpeculativePolishAssets.isProfileInstalled(selectedPolishProfile) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        if let loadedPolishModelName {
                            Text("未安装 \(selectedPolishProfile.shortTierLabel) 独立权重，当前回退运行：\(loadedPolishModelName)")
                        } else {
                            Text("未检测到 \(selectedPolishProfile.shortTierLabel) 独立权重，将自动回退到默认模型")
                        }
                    } else if let loadedPolishModelName {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.veloraSuccess)
                        Text("当前已加载：\(loadedPolishModelName)")
                    } else {
                        Text("模型已就绪，首次听写自动加载")
                    }
                }
                .font(VeloraFont.caption(11))
                .foregroundStyle(Color.veloraInkSecondary)

                Picker("语音识别方案", selection: asrModeBinding) {
                    ForEach(MacASRArchitectureMode.allCases) { mode in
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
                            Text("X-ASR 流式已激活（已释放 Qwen3-ASR 显存）")
                        } else if isLoadingQwenASR {
                            ProgressView().controlSize(.small)
                            Text("正在预热 \(qwenASRDisplayName)（原生 Swift MLX）…")
                        } else if isQwenASRReady {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.veloraSuccess)
                            Text(selectedASRMode == .abCompare
                                ? "A/B 对比已就绪：X-ASR 流式 vs \(qwenASRDisplayName) 分句（均带投机抢跑）"
                                : "\(qwenASRDisplayName) 停顿分句 + 投机抢跑已就绪")
                        } else if MacSpeculativeEngines.qwenASRAssetsAvailable {
                            Text("\(qwenASRDisplayName) 权重已就绪，将在后台预热")
                        } else {
                            Text("未检测到本地 Qwen3-ASR 权重，自动回退 X-ASR")
                        }
                    }
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                }

                Picker("翻译目标语言", selection: targetLanguageBinding) {
                    ForEach(targetLanguageOptions, id: \.self) { code in
                        Text(TranslationLanguageResolver.displayName(for: code)).tag(code)
                    }
                }
                Picker("翻译确认后默认上屏", selection: insertSideBinding) {
                    Text("译文").tag(MacInsertSide.target)
                    Text("原文").tag(MacInsertSide.source)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("模型与翻译")
            } footer: {
                Text(selectedPolishProfile == .quality
                    ? "4B 质量档（3.0 GB）：纠错与润色准确率最高；切换即时热加载无需重启。"
                    : "1.7B 极速档（1.7 GB）：响应最快、内存占用更低；切换即时热加载无需重启。")
            }

            Section {
                Toggle("从我的修改中学习（本机热词与历史）", isOn: $learningEnabled)
                if learningEnabled {
                    Toggle("保留录音用于将来改进模型（上限 2 GB）", isOn: $retainAudioClips)
                }
                HStack {
                    Text("本地历史与录音缓存")
                    Spacer()
                    if !vaultSizeLabel.isEmpty {
                        Text("录音 \(vaultSizeLabel)")
                            .font(VeloraFont.mono(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Button("清空历史") {
                        showClearHistoryConfirm = true
                    }
                    .controlSize(.small)
                }
                HStack {
                    Text("新手引导")
                    Spacer()
                    Button("重新运行新手引导") {
                        onOpenOnboarding()
                    }
                    .controlSize(.small)
                }
                Toggle("开发者模式", isOn: $developerMode.isEnabled)
            } header: {
                Text("隐私、数据与关于")
            } footer: {
                Text("密码框与密码管理器（1Password / Keychain / Bitwarden 等）永不读取或记录。Velora \(appVersion)")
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

    private var selectedASRMode: MacASRArchitectureMode {
        MacASRArchitectureMode(rawValue: asrModeRaw) ?? .abCompare
    }

    private var asrModeBinding: Binding<MacASRArchitectureMode> {
        Binding(
            get: { selectedASRMode },
            set: { newMode in
                guard newMode != selectedASRMode else { return }
                asrModeRaw = newMode.rawValue
                MacSpeculativeEngines.shared.reloadASRArchitectureMode()
            }
        )
    }

    private var selectedPolishProfile: SpeculativePolishProfile {
        SpeculativePolishProfile(rawValue: polishModelProfileRaw) ?? .quality
    }

    private var polishModelProfileBinding: Binding<SpeculativePolishProfile> {
        Binding(
            get: { selectedPolishProfile },
            set: { newProfile in
                guard newProfile != selectedPolishProfile else { return }
                guard SpeculativePolishAssets.isProfileInstalled(newProfile) else { return }
                polishModelProfileRaw = newProfile.rawValue
                if speculativePolishEnabled {
                    MacSpeculativeEngines.shared.reloadForCurrentProfile()
                }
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
        refreshRunningApps()
        refreshVaultSize()
    }

    private func refreshPermissions() {
        accessibilityTrusted = AXIsProcessTrusted()
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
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
        formatter.locale = Locale(identifier: "zh_CN")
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
