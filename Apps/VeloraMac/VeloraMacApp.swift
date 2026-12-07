import AppKit
import ApplicationServices
import AVFoundation
import Velora
import SwiftUI

private enum MacProductCopy {
    static let name = "Velora"
    static let subtitle = "本地语音输入"
}

@main
struct VeloraMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate

    var body: some Scene {
        // Menu-bar accessory app: the settings window is owned and presented
        // by MacAppDelegate, so nothing may auto-open at launch. A Settings
        // scene never self-presents; it exists only to satisfy SwiftUI.
        // Removing the appSettings command keeps the synthesized ⌘, from
        // opening this empty scene while our own window is key.
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {}
        }
    }
}

/// Product settings panel. Everything a user needs lives in three groups
/// (快捷键 / 翻译 / 权限异常时的修复入口); every debugging surface is behind
/// the developer-mode toggle.
struct MacSettingsView: View {
    @StateObject private var viewModel = PrototypePipelineViewModel()
    @StateObject private var hotKeys = MacHotKeySettingsModel()
    @StateObject private var audioRecorder = MacAudioRecorderViewModel()
    @ObservedObject private var developerMode = MacDeveloperModeStore.shared
    @State private var accessibilityTrusted = AXIsProcessTrusted()
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var systemProbeStatus = ""
    @AppStorage(OllamaLocalClient.residentKeepAliveDefaultsKey) private var keepModelResident = false
    @AppStorage(MacSpeculativePolishSettings.enabledKey) private var speculativePolishEnabled = true
    @AppStorage(MacSpeculativePolishSettings.modelProfileKey) private var polishModelProfileRaw = SpeculativePolishProfile.quality.rawValue
    @AppStorage(MacHotKeyTriggerStyle.defaultsKey) private var triggerStyleRaw = MacHotKeyTriggerStyle.hybrid.rawValue
    @AppStorage(MacHUDTranscriptSettings.enabledKey) private var hudLiveTranscript = true
    @AppStorage(MacSoundFeedbackSettings.enabledKey) private var soundFeedbackEnabled = true
    @State private var loadedPolishModelName = MacSpeculativeEngines.shared.loadedModelName
    @State private var isLoadingPolishModel = MacSpeculativeEngines.shared.isLoadingModel
    @AppStorage(MacLearningSettings.learningEnabledKey) private var learningEnabled = true
    @AppStorage(MacLearningSettings.audioRetentionKey) private var retainAudioClips = false
    @AppStorage("velora.settings.dictionaryExpanded") private var dictionaryExpanded = false
    @StateObject private var dictionary = MacDictionaryModel()
    @State private var newDictionaryTerm = ""
    @State private var newDictionaryReplacement = ""

    var body: some View {
        Form {
            hotkeySection
            translationSection
            performanceSection
            learningSection
            if needsAttention {
                attentionSection
            }
            aboutSection
            if developerMode.isEnabled {
                developerRuntimeSection
                developerActionSection
                textLabSection
                diagnosticsSection
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(height: developerMode.isEnabled ? 920 : 640)
        .onAppear {
            refreshPermissions()
            dictionary.refresh()
        }
        // Event-driven permission refresh: the window regains key exactly when
        // the user returns from System Settings after granting access.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshPermissions()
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
        }
        .onChange(of: viewModel.asrModelMode) { _, newMode in
            Task {
                await viewModel.prewarmLocalModels(for: newMode)
            }
        }
        .onChange(of: viewModel.targetLanguage) { _, newTarget in
            // Keep "上屏译文" pointing at the newly chosen target language.
            if insertSide == .target {
                viewModel.preferredInsertLanguage = newTarget
            }
        }
    }

    // MARK: - Product sections

    private var hotkeySection: some View {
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
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(conflict.title)
                            .font(VeloraFont.body(12, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Text(conflict.detail)
                            .font(VeloraFont.caption(11))
                            .foregroundStyle(Color.veloraInkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("改用 ⌥ Space") {
                        hotKeys.useSpaceFallback()
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text("快捷键")
        } footer: {
            Text("智能混合模式：按住 Fn 说话、松手即上屏；轻点一下 Fn 进入免提长录音，再点结束。")
        }
    }

    private var translationSection: some View {
        Section {
            Picker("目标语言", selection: targetLanguageBinding) {
                ForEach(targetLanguageOptions, id: \.self) { code in
                    Text(TranslationLanguageResolver.displayName(for: code)).tag(code)
                }
            }
            Picker("确认后上屏", selection: insertSideBinding) {
                Text("译文").tag(MacInsertSide.target)
                Text("原文").tag(MacInsertSide.source)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("翻译")
        } footer: {
            Text("按 \(hotKeys.translatePreset.displayName) 说话，结果先出确认卡片；确认后只上屏所选一侧，可在卡片上临时改选。")
        }
    }

    private var performanceSection: some View {
        Section {
            Picker("端侧润色模型", selection: polishModelProfileBinding) {
                Text("4B 质量档").tag(SpeculativePolishProfile.quality)
                Text("1.7B 极速档").tag(SpeculativePolishProfile.fast)
            }
            .pickerStyle(.segmented)
            HStack(spacing: 6) {
                if isLoadingPolishModel {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在切换并预热模型…")
                } else if let loadedPolishModelName {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.veloraAccent)
                    Text("当前已加载：\(loadedPolishModelName)")
                } else {
                    Text(SpeculativePolishAssets.isProfileInstalled(selectedPolishProfile)
                        ? "模型已就绪，首次听写自动加载"
                        : "未检测到该档位独立权重，将自动回退到默认模型")
                }
            }
            .font(VeloraFont.caption(11))
            .foregroundStyle(Color.veloraInkSecondary)
            Toggle("润色模型常驻内存（旧链路 Ollama）", isOn: $keepModelResident)
                .onChange(of: keepModelResident) { _, enabled in
                    if enabled {
                        // Pin the model right away instead of on the next
                        // dictation — the toggle should feel immediate.
                        Task {
                            try? await OllamaLocalClient().prewarm()
                        }
                    }
                }
        } header: {
            Text("性能与模型")
        } footer: {
            Text(selectedPolishProfile == .quality
                ? "4B 质量档（3.0 GB）：ASR 纠错与润色准确率最高（超越云端上一代），日常 20–40 秒口述约 350–585 ms 上屏，切换即时热加载无需重启。"
                : "1.7B 极速档（1.7 GB）：响应最快（端到端 p50 约 489 ms），内存占用更低，切换即时热加载无需重启。")
        }
    }

    private var learningSection: some View {
        Section {
            Toggle("从我的修改中学习", isOn: $learningEnabled)
            if learningEnabled {
                Toggle("保留录音用于将来改进模型", isOn: $retainAudioClips)
            }
            DisclosureGroup("词典 · \(dictionary.terms.count) 条", isExpanded: $dictionaryExpanded) {
                dictionaryColumnHeader
                ForEach(dictionary.terms.prefix(100)) { record in
                    MacDictionaryRowView(record: record, model: dictionary)
                }
                if dictionary.terms.count > 100 {
                    Text("仅显示前 100 条")
                        .font(VeloraFont.caption(10))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                dictionaryAddRow
            }
        } header: {
            Text("学习")
        } footer: {
            Text("上屏后你手动修正的词会在本机积累为热词，同一修正在两次不同听写中出现才会生效；手动添加或编辑的词条立即生效。密码框和密码管理器永不学习；所有数据只存在这台 Mac 上，随时可禁用或删除。录音保留是可选项（默认关闭，上限 2GB，最旧的自动清理）。")
        }
    }

    private var dictionaryColumnHeader: some View {
        HStack(spacing: 8) {
            Text("识别结果")
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.right")
                .frame(width: 14)
                .accessibilityHidden(true)
            Text("期望词")
                .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear
                .frame(width: 28, height: 1)
                .accessibilityHidden(true)
        }
        .font(VeloraFont.caption(10, weight: .medium))
        .foregroundStyle(Color.veloraInkSecondary)
        .padding(.horizontal, 2)
    }

    private var dictionaryAddRow: some View {
        HStack(spacing: 8) {
            TextField("识别结果", text: $newDictionaryTerm, prompt: Text("新增识别词"))
                .labelsHidden()
                .accessibilityLabel("新增识别结果")
                .textFieldStyle(.roundedBorder)
                .font(VeloraFont.body(12))
                .frame(minWidth: 100, maxWidth: .infinity)
            Image(systemName: "arrow.right")
                .foregroundStyle(Color.veloraInkSecondary)
                .frame(width: 14)
                .accessibilityHidden(true)
            TextField("期望词", text: $newDictionaryReplacement, prompt: Text("新增期望词"))
                .labelsHidden()
                .accessibilityLabel("新增期望词")
                .textFieldStyle(.roundedBorder)
                .font(VeloraFont.body(12))
                .frame(minWidth: 100, maxWidth: .infinity)
            Button("添加") {
                dictionary.add(term: newDictionaryTerm, replacement: newDictionaryReplacement)
                newDictionaryTerm = ""
                newDictionaryReplacement = ""
            }
            .disabled(
                newDictionaryTerm.trimmingCharacters(in: .whitespaces).isEmpty
                    || newDictionaryReplacement.trimmingCharacters(in: .whitespaces).isEmpty
                    || newDictionaryTerm == newDictionaryReplacement
            )
            .font(VeloraFont.caption(11))
            .frame(minWidth: 44, minHeight: 28)
        }
        .padding(.vertical, 4)
    }

    private var attentionSection: some View {
        Section("需要处理") {
            if !accessibilityTrusted {
                LabeledContent {
                    Button("打开设置") {
                        openPrivacyPane("Privacy_Accessibility")
                    }
                } label: {
                    Text("无障碍权限")
                    Text("Velora 需要它才能把文字放进当前光标处")
                }
            }
            if microphoneBlocked {
                LabeledContent {
                    Button("打开设置") {
                        openPrivacyPane("Privacy_Microphone")
                    }
                } label: {
                    Text("麦克风权限")
                    Text("仅在你按下快捷键时录音")
                }
            }
        }
    }

    private var aboutSection: some View {
        Section {
            Toggle("开发者模式", isOn: $developerMode.isEnabled)
        } footer: {
            VStack(alignment: .leading, spacing: 3) {
                Text("识别、润色与翻译全部在本机完成，音频与文本不会离开这台 Mac。")
                Text("\(MacProductCopy.name) \(appVersion)")
                    .foregroundStyle(Color.veloraInkSecondary.opacity(0.7))
            }
        }
    }

    // MARK: - Developer sections

    private var developerRuntimeSection: some View {
        Section("开发者 · 运行时") {
            Picker("模式", selection: $viewModel.mode) {
                ForEach(viewModel.modeOptions, id: \.rawValue) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            TextField("源语言", text: $viewModel.sourceLanguage)
            TextField("目标语言（自由填写）", text: $viewModel.targetLanguage)
            Picker("ASR 档位", selection: $viewModel.asrModelMode) {
                ForEach(viewModel.asrModelModeOptions, id: \.rawValue) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Toggle("输入模式：流式识别 + 本地草稿润色", isOn: $speculativePolishEnabled)
                .onChange(of: speculativePolishEnabled) { _, enabled in
                    if enabled, MacSpeculativeEngines.assetsAvailable {
                        MacSpeculativeEngines.shared.prewarm()
                    }
                }
            Text(MacSpeculativeEngines.assetsAvailable
                ? "关闭后输入模式回到旧链路（SenseVoice + Ollama）。翻译模式始终走旧链路。"
                : "未找到 X-ASR 或润色模型，输入模式正在使用旧链路。见 README 的安装步骤。")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("运行时") {
                Text(viewModel.runtimeSettingsSummary)
                    .font(VeloraFont.mono(11))
                    .textSelection(.enabled)
            }
        }
    }

    private var developerActionSection: some View {
        Section("开发者 · 动作") {
            HStack(spacing: 10) {
                Button(audioRecorder.isRecording ? "停止录音测试" : "录音测试") {
                    audioRecorder.toggleRecording { clip in
                        viewModel.runAudio(platform: .macOS, audioPath: clip.url.path)
                    }
                }
                Button("插入探针文本") {
                    insertProbe()
                }
                Button("检查无障碍") {
                    systemProbeStatus = "accessibility_trusted=\(AXIsProcessTrusted()) pid=\(ProcessInfo.processInfo.processIdentifier)"
                }
            }
            Text([audioRecorder.status, systemProbeStatus].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(VeloraFont.mono(11))
                .foregroundStyle(Color.veloraInkSecondary)
                .textSelection(.enabled)
        }
    }

    private var textLabSection: some View {
        Section("文本实验室") {
            MacTextEditorPanel(title: "输入", text: $viewModel.sampleText, minHeight: 84)
            MacTextEditorPanel(title: "输出", text: $viewModel.outputText, minHeight: 84)
            HStack(spacing: 10) {
                Button(viewModel.isRunning ? "处理中…" : "运行文本测试") {
                    viewModel.run(platform: .macOS)
                }
                .disabled(viewModel.isRunning)
                Button("复制输出") {
                    viewModel.copyOutput()
                }
                .disabled(viewModel.outputText.isEmpty)
            }
        }
    }

    private var diagnosticsSection: some View {
        Section("诊断") {
            Text(viewModel.diagnostics.isEmpty ? "ready" : viewModel.diagnostics)
                .font(VeloraFont.mono(11))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Helpers

    private enum MacInsertSide: Hashable {
        case source
        case target
    }

    private var selectedPolishProfile: SpeculativePolishProfile {
        SpeculativePolishProfile(rawValue: polishModelProfileRaw) ?? .quality
    }

    private var polishModelProfileBinding: Binding<SpeculativePolishProfile> {
        Binding(
            get: { selectedPolishProfile },
            set: { newProfile in
                guard newProfile != selectedPolishProfile else { return }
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

    /// Normalizes whatever is stored (developer mode allows free-form codes)
    /// so the product picker always has a valid selection.
    private var targetLanguageBinding: Binding<String> {
        Binding(
            get: { TranslationLanguageResolver.normalizedLanguage(viewModel.targetLanguage) },
            set: { viewModel.targetLanguage = $0 }
        )
    }

    private var targetLanguageOptions: [String] {
        // The source language is excluded: translating into the language you
        // spoke is meaningless, and offering it would make the 原文/译文
        // distinction ambiguous.
        let source = TranslationLanguageResolver.normalizedLanguage(viewModel.sourceLanguage)
        var options = ["en", "zh", "ja", "ko"].filter { $0 != source }
        let current = TranslationLanguageResolver.normalizedLanguage(viewModel.targetLanguage)
        if !options.contains(current) {
            options.append(current)
        }
        return options
    }

    private var needsAttention: Bool {
        !accessibilityTrusted || microphoneBlocked
    }

    private var microphoneBlocked: Bool {
        microphoneStatus == .denied || microphoneStatus == .restricted
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private func refreshPermissions() {
        accessibilityTrusted = AXIsProcessTrusted()
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    private func openPrivacyPane(_ pane: String) {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        )
    }

    private func insertProbe() {
        let text = "\(MacProductCopy.name) app window probe \(Int(Date().timeIntervalSince1970))"
        switch MacPasteboardInserter.insert(text) {
        case .inserted:
            systemProbeStatus = "insert_probe_posted text=\(text)"
        case .copiedNeedsAccessibility:
            systemProbeStatus = "copied_needs_accessibility text_in_clipboard=\(text)"
        case .targetUnavailable:
            systemProbeStatus = "target_unavailable text_in_clipboard=\(text)"
        case .failedToWrite:
            systemProbeStatus = "pasteboard_write_failed"
        }
    }
}

struct MacTextEditorPanel: View {
    var title: String
    @Binding var text: String
    var minHeight: CGFloat
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(VeloraFont.body(12, weight: .semibold))
                .foregroundStyle(Color.veloraInkSecondary)
            TextEditor(text: $text)
                .font(VeloraFont.body(13))
                .frame(minHeight: minHeight)
                .scrollContentBackground(.hidden)
                .padding(8)
                .veloraTextEditorStyle(isFocused: isFocused)
                .focused($isFocused)
        }
        .frame(maxWidth: .infinity)
    }
}

private extension DictationMode {
    var displayName: String {
        switch self {
        case .input:
            return "输入"
        case .translate:
            return "翻译"
        }
    }
}

enum MacClipboard {
    static func write(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Backs the settings-panel dictionary list. Opens its own store connection;
/// SQLite serializes access with the controller's connection on the same file.
/// One dictionary row, editable in place. The pair is the record's identity,
/// so a committed edit rebuilds the row (ForEach id changes) with fresh
/// drafts; uncommitted drafts show a 保存 affordance and also commit on ⏎.
private struct MacDictionaryRowView: View {
    let record: SQLiteMemoryStore.TermRecord
    @ObservedObject var model: MacDictionaryModel
    @State private var term: String
    @State private var replacement: String

    init(record: SQLiteMemoryStore.TermRecord, model: MacDictionaryModel) {
        self.record = record
        self.model = model
        _term = State(initialValue: record.term)
        _replacement = State(initialValue: record.replacement)
    }

    private var edited: Bool {
        term != record.term || replacement != record.replacement
    }

    private var commitDisabled: Bool {
        term.trimmingCharacters(in: .whitespaces).isEmpty
            || replacement.trimmingCharacters(in: .whitespaces).isEmpty
            || term == replacement
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                TextField("识别结果", text: $term)
                    .labelsHidden()
                    .accessibilityLabel("识别结果")
                    .textFieldStyle(.plain)
                    .font(VeloraFont.body(12))
                    .foregroundStyle(record.disabled ? Color.veloraInkSecondary : Color.veloraInkPrimary)
                    .strikethrough(record.disabled && !edited)
                    .frame(minWidth: 100, maxWidth: .infinity)
                Image(systemName: "arrow.right")
                    .foregroundStyle(Color.veloraInkSecondary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                TextField("期望词", text: $replacement)
                    .labelsHidden()
                    .accessibilityLabel("期望词")
                    .textFieldStyle(.plain)
                    .font(VeloraFont.body(12))
                    .foregroundStyle(record.disabled ? Color.veloraInkSecondary : Color.veloraInkPrimary)
                    .strikethrough(record.disabled && !edited)
                    .frame(minWidth: 100, maxWidth: .infinity)
                if edited {
                    Button {
                        model.update(record, newTerm: term, newReplacement: replacement)
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 28, height: 28)
                    .accessibilityLabel("保存词条")
                    .help("保存修改")
                    .disabled(commitDisabled)
                }
                actionsMenu
            }

            HStack(spacing: 10) {
                if record.isAutoLearned {
                    Label("自动学习", systemImage: "sparkles")
                        .help("从你的修改中自动学到")
                } else {
                    Label(record.source == "manual" ? "手动词条" : "内置词条",
                          systemImage: record.source == "manual" ? "person.crop.circle" : "shippingbox")
                }
                if !record.promoted && !record.disabled {
                    Label("待再次确认", systemImage: "clock")
                        .help("同一修正在另一次听写中再次出现后才会生效")
                }
                if record.hardReplace {
                    Label("强制替换", systemImage: "bolt.fill")
                        .help("每次出现识别词都会直接替换，不经过语境判断")
                }
                if record.disabled {
                    Label("已停用", systemImage: "pause.circle")
                }
                Spacer(minLength: 0)
            }
            .font(VeloraFont.caption(9, weight: .medium))
            .foregroundStyle(Color.veloraInkSecondary)
            .lineLimit(1)
        }
        .padding(.vertical, 4)
        .onSubmit {
            if edited && !commitDisabled {
                model.update(record, newTerm: term, newReplacement: replacement)
            }
        }
    }

    private var actionsMenu: some View {
        Menu {
            Toggle("每次强制替换", isOn: Binding(
                get: { record.hardReplace },
                set: { model.setHardReplace(record, hard: $0) }
            ))
            Button(record.disabled ? "启用词条" : "停用词条") {
                model.setDisabled(record, disabled: !record.disabled)
            }
            Divider()
            Button("删除词条", role: .destructive) {
                model.remove(record)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("词条操作")
        .help("强制替换、停用或删除")
    }
}

@MainActor
final class MacDictionaryModel: ObservableObject {
    @Published var terms: [SQLiteMemoryStore.TermRecord] = []
    private let store = SQLiteMemoryStore.defaultStore()

    func refresh() {
        terms = store?.listTerms(limit: 500) ?? []
    }

    func setDisabled(_ record: SQLiteMemoryStore.TermRecord, disabled: Bool) {
        store?.setTermDisabled(term: record.term, replacement: record.replacement, disabled: disabled)
        refresh()
    }

    func remove(_ record: SQLiteMemoryStore.TermRecord) {
        store?.removeTerm(term: record.term, replacement: record.replacement)
        refresh()
    }

    func add(term: String, replacement: String) {
        store?.addManualTerm(term: term, replacement: replacement)
        refresh()
    }

    func update(_ record: SQLiteMemoryStore.TermRecord, newTerm: String, newReplacement: String) {
        store?.updateTerm(
            term: record.term,
            replacement: record.replacement,
            newTerm: newTerm,
            newReplacement: newReplacement
        )
        refresh()
    }

    func setHardReplace(_ record: SQLiteMemoryStore.TermRecord, hard: Bool) {
        store?.setTermApplyMode(term: record.term, replacement: record.replacement, hard: hard)
        refresh()
    }
}

@MainActor
final class MacAudioRecorderViewModel: ObservableObject {
    @Published var isRecording = false
    @Published var status = "audio_ready"
    @Published var lastClip: MacRecordedAudioClip?

    private let service = MacAudioCaptureService()

    func toggleRecording(onFinished: @escaping @MainActor (MacRecordedAudioClip) -> Void) {
        if isRecording {
            stopRecording(onFinished: onFinished)
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        status = "requesting_microphone"

        Task {
            do {
                let url = try await service.start()
                isRecording = true
                lastClip = nil
                status = "recording=\(url.lastPathComponent)"
            } catch {
                isRecording = false
                status = "audio_error=\(error)"
            }
        }
    }

    private func stopRecording(onFinished: @escaping @MainActor (MacRecordedAudioClip) -> Void) {
        guard let clip = service.stop() else {
            isRecording = false
            status = "audio_ready"
            return
        }

        isRecording = false
        lastClip = clip
        status = "audio_saved=\(clip.url.lastPathComponent) duration=\(String(format: "%.2f", clip.durationSeconds))s transcribing"
        onFinished(clip)
    }
}

struct MacRecordedAudioClip {
    var url: URL
    var startedAt: Date
    var endedAt: Date

    var durationSeconds: TimeInterval {
        endedAt.timeIntervalSince(startedAt)
    }
}

enum MacAudioCaptureError: Error {
    case microphoneDenied
    case recordingAlreadyRunning
}

final class MacAudioCaptureService: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var file: AVAudioFile?
    private var fileURL: URL?
    private var startedAt: Date?
    private var levelHandler: ((Float) -> Void)?
    private var speechFrameHandler: (([Float]) -> Void)?
    /// Created per recording when a speech-frame handler is set. Used only by
    /// the tap thread, then by stop() once the tap has drained.
    private var resampler: StreamingAudioResampler?
    private var lastSpeechFrameError: Error?
    private var isTearingDown = false

    func setLevelHandler(_ handler: ((Float) -> Void)?) {
        lock.lock()
        levelHandler = handler
        lock.unlock()
    }

    /// Streams the recording as 16 kHz mono Float32 frames (the streaming
    /// recognizer's input) while the .caf is written as before. Set before
    /// `start()`; the handler runs on the audio thread, and once more on the
    /// caller of `stop()` with the resampler's tail.
    func setSpeechFrameHandler(_ handler: (([Float]) -> Void)?) {
        lock.lock()
        speechFrameHandler = handler
        lock.unlock()
    }

    /// Resampling failure of the last recording, if any; frames stop flowing
    /// after it while the .caf keeps recording, so callers can fall back to it.
    var speechFrameError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return lastSpeechFrameError
    }

    func start() async throws -> URL {
        let granted = await requestMicrophoneAccess()
        guard granted else {
            throw MacAudioCaptureError.microphoneDenied
        }

        return try startRecording()
    }

    func stop() -> MacRecordedAudioClip? {
        // Claim the recording state under the lock, but tear the engine down
        // OUTSIDE it: removeTap(onBus:) blocks until in-flight tap callbacks
        // drain, and those callbacks take this same lock in write(_:) — doing
        // both under the lock deadlocks the main thread (lock inversion with
        // AVFAudio's RealtimeMessenger mutex). With file nil'd first, a late
        // callback degrades to a no-op instead.
        lock.lock()
        guard let engine, let fileURL, let startedAt else {
            lock.unlock()
            return nil
        }
        self.engine = nil
        self.file = nil
        self.fileURL = nil
        self.startedAt = nil
        isTearingDown = true
        lock.unlock()

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        lock.lock()
        isTearingDown = false
        let resampler = self.resampler
        let frameHandler = speechFrameHandler
        self.resampler = nil
        lock.unlock()

        // The tap has drained, so the resampler is ours alone now.
        if let resampler {
            deliverSpeechFrames(frameHandler) { try resampler.flush() }
        }

        return MacRecordedAudioClip(
            url: fileURL,
            startedAt: startedAt,
            endedAt: Date()
        )
    }

    private func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func startRecording() throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        // isTearingDown covers the window where stop() has cleared the state
        // but the old engine's tap is still draining outside the lock — a new
        // recording started then could receive the old tap's late buffers.
        guard engine == nil, !isTearingDown else {
            throw MacAudioCaptureError.recordingAlreadyRunning
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let resampler = speechFrameHandler == nil ? nil : try StreamingAudioResampler(inputFormat: format)

        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in
            self?.write(buffer)
        }

        try engine.start()

        self.engine = engine
        self.file = file
        self.fileURL = url
        self.startedAt = Date()
        self.resampler = resampler
        self.lastSpeechFrameError = nil

        return url
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        let level = Self.normalizedLevel(from: buffer)
        let handler: ((Float) -> Void)?

        let resampler: StreamingAudioResampler?
        let frameHandler: (([Float]) -> Void)?

        lock.lock()
        try? file?.write(from: buffer)
        handler = levelHandler
        resampler = file == nil ? nil : self.resampler
        frameHandler = speechFrameHandler
        lock.unlock()

        handler?(level)
        if let resampler {
            deliverSpeechFrames(frameHandler) { try resampler.convert(buffer) }
        }
    }

    private func deliverSpeechFrames(_ handler: (([Float]) -> Void)?, _ convert: () throws -> [Float]) {
        do {
            let frames = try convert()
            if !frames.isEmpty { handler?(frames) }
        } catch {
            lock.lock()
            lastSpeechFrameError = error
            resampler = nil
            lock.unlock()
        }
    }

    private static func normalizedLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData,
              buffer.frameLength > 0 else {
            return 0
        }

        let frameCount = Int(buffer.frameLength)
        let channelCount = max(1, Int(buffer.format.channelCount))
        var sum: Float = 0
        var samples = 0

        for channelIndex in 0..<channelCount {
            let channel = channels[channelIndex]
            for frame in 0..<frameCount {
                let sample = channel[frame]
                sum += sample * sample
            }
            samples += frameCount
        }

        guard samples > 0 else {
            return 0
        }

        let rms = sqrt(sum / Float(samples))
        let decibels = 20 * log10(max(rms, 0.000_01))
        return min(max((decibels + 55) / 45, 0), 1)
    }
}
