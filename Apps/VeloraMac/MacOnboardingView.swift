import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI
import Velora

enum MacOnboardingState {
    static let completedKey = "velora.onboarding.completed.v1"

    static var isCompleted: Bool {
        get { UserDefaults.standard.bool(forKey: completedKey) }
        set { UserDefaults.standard.set(newValue, forKey: completedKey) }
    }
}

/// 3-step first-run onboarding wizard:
/// 1. Privacy promise & Microphone/Accessibility permissions
/// 2. Core shortcuts (Fn Hybrid / Fn⇧ Translate / Fn⌥ Command)
/// 3. Interactive live dictation sandbox
struct MacOnboardingView: View {
    var onComplete: () -> Void

    @State private var step = 0
    @State private var accessibilityTrusted = AXIsProcessTrusted()
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var sandboxText = ""
    @FocusState private var sandboxFocused: Bool
    @StateObject private var hotKeys = MacHotKeySettingsModel()
    @AppStorage(MacHotKeyTriggerStyle.defaultsKey) private var triggerStyleRaw = MacHotKeyTriggerStyle.hybrid.rawValue

    private let stepTitles = ["权限与隐私", "核心快捷键", "立刻试说"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.veloraBorder)

            Group {
                switch step {
                case 0:
                    permissionsStep
                case 1:
                    shortcutsStep
                default:
                    tryItStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(28)

            Divider().overlay(Color.veloraBorder)
            footer
        }
        .frame(width: 600, height: 490)
        .background(Color.veloraBackground)
        .onAppear {
            refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshPermissions()
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.veloraAccent)
                    Text("欢迎使用 Velora")
                        .font(VeloraFont.display(18, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                }
                Text("100% 本机运行的 Mac 语音输入 · 音频与文本永不离开这台设备")
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<stepTitles.count, id: \.self) { index in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(index <= step ? Color.veloraAccent : Color.veloraBorder)
                            .frame(width: 7, height: 7)
                        if index == step {
                            Text(stepTitles[index])
                                .font(VeloraFont.caption(11, weight: .semibold))
                                .foregroundStyle(Color.veloraInkPrimary)
                        }
                    }
                    .padding(.horizontal, index == step ? 8 : 4)
                    .padding(.vertical, 4)
                    .background(
                        index == step ? Color.veloraAccentMuted.opacity(0.6) : Color.clear,
                        in: Capsule()
                    )
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(Color.veloraSurface)
    }

    // MARK: - Step 1: Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("只需两项系统授权，即可在任意应用里语音输入")
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)

            permissionCard(
                icon: "mic.fill",
                title: "麦克风权限",
                subtitle: "仅在你按下快捷键时录音，语音识别与润色全部在 Apple Silicon 本地执行。",
                granted: microphoneStatus == .authorized,
                actionTitle: microphoneStatus == .notDetermined ? "请求权限" : "打开设置",
                action: {
                    if microphoneStatus == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in
                            Task { @MainActor in refreshPermissions() }
                        }
                    } else {
                        openPrivacyPane("Privacy_Microphone")
                    }
                }
            )

            permissionCard(
                icon: "hand.raised.fill",
                title: "无障碍权限",
                subtitle: "用于在光标处自动上屏、监听全局 Fn 键与捕获选中文本；密码框会自动屏蔽。",
                granted: accessibilityTrusted,
                actionTitle: "打开系统设置",
                action: {
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                    openPrivacyPane("Privacy_Accessibility")
                }
            )

            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(Color.veloraSuccess)
                Text("离线架构：无云端 API、无账号体系、密码管理器与安全输入框永不读取或记录。")
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                    .strokeBorder(Color.veloraBorder, lineWidth: 1)
            )
        }
    }

    private func permissionCard(
        icon: String,
        title: String,
        subtitle: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(granted ? Color.veloraSuccess : Color.veloraAccent)
                .frame(width: 36, height: 36)
                .background(
                    (granted ? Color.veloraSuccess : Color.veloraAccent).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: VeloraRadius.small)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(VeloraFont.body(13, weight: .semibold))
                    .foregroundStyle(Color.veloraInkPrimary)
                Text(subtitle)
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            if granted {
                Label("已开启", systemImage: "checkmark.circle.fill")
                    .font(VeloraFont.caption(12, weight: .semibold))
                    .foregroundStyle(Color.veloraSuccess)
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.veloraAccent)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
    }

    // MARK: - Step 2: Shortcuts

    private var shortcutsStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("三个手势，覆盖听写、翻译与选中改写")
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)

            VStack(spacing: 10) {
                shortcutRow(
                    keycap: hotKeys.capturePreset.displayName,
                    title: "听写润色",
                    detail: "按住说话、松手秒上屏；轻点一下进入免提长录音，再点结束。"
                )
                shortcutRow(
                    keycap: hotKeys.translatePreset.displayName,
                    title: "双步流式翻译",
                    detail: "先纠错润色原文，再实时流式翻译成目标语言，支持中英互换确认。"
                )
                shortcutRow(
                    keycap: hotKeys.commandPreset.displayName,
                    title: "语音指令",
                    detail: "选中文本后口述改写/总结/翻译；未选中时直接口述起草或提问。"
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("触发手感")
                    .font(VeloraFont.body(12, weight: .semibold))
                    .foregroundStyle(Color.veloraInkSecondary)
                Picker("触发方式", selection: $triggerStyleRaw) {
                    ForEach(MacHotKeyTriggerStyle.allCases) { style in
                        Text(style.displayName).tag(style.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.top, 4)
        }
    }

    private func shortcutRow(keycap: String, title: String, detail: String) -> some View {
        HStack(spacing: 14) {
            Text(keycap)
                .font(VeloraFont.mono(13, weight: .semibold))
                .foregroundStyle(Color.veloraInkPrimary)
                .frame(minWidth: 74)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.veloraBackground, in: RoundedRectangle(cornerRadius: VeloraRadius.small))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.small)
                        .strokeBorder(Color.veloraBorder, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(VeloraFont.body(13, weight: .semibold))
                    .foregroundStyle(Color.veloraInkPrimary)
                Text(detail)
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.medium)
                .strokeBorder(Color.veloraBorder, lineWidth: 1)
        )
    }

    // MARK: - Step 3: Live Try-It Sandbox

    private var tryItStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("点进下方试说框，按下 \(hotKeys.capturePreset.displayName) 试试看")
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)

            Text("推荐试说：「帮我记三点：第一，今天测试 Velora；第二，对接 Gemini API；第三，下周一评审。」")
                .font(VeloraFont.caption(12))
                .foregroundStyle(Color.veloraInkSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.veloraAccentMuted.opacity(0.4), in: RoundedRectangle(cornerRadius: VeloraRadius.small))

            ZStack(alignment: .topLeading) {
                TextEditor(text: $sandboxText)
                    .font(VeloraFont.body(14))
                    .foregroundStyle(Color.veloraInkPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .focused($sandboxFocused)
                if sandboxText.isEmpty {
                    Text("点击此处聚焦光标，然后按住 \(hotKeys.capturePreset.displayName) 说话、松手即可看到本地润色上屏…")
                        .font(VeloraFont.body(13))
                        .foregroundStyle(Color.veloraInkSecondary.opacity(0.65))
                        .padding(15)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 150, maxHeight: 190)
            .background(Color.veloraSurface, in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.medium)
                    .strokeBorder(sandboxFocused ? Color.veloraAccent : Color.veloraBorder, lineWidth: sandboxFocused ? 1.5 : 1)
            )
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    sandboxFocused = true
                }
            }

            HStack {
                if !sandboxText.isEmpty {
                    Button("清空") { sandboxText = "" }
                        .buttonStyle(.borderless)
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Spacer()
                Text("随时可以从顶部菜单栏波形图标打开 Velora 工作台")
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if step > 0 {
                Button("上一步") {
                    withAnimation(.easeInOut(duration: 0.18)) { step -= 1 }
                }
                .controlSize(.regular)
            } else {
                Button("跳过引导") {
                    MacOnboardingState.isCompleted = true
                    onComplete()
                }
                .buttonStyle(.borderless)
                .font(VeloraFont.caption(12))
                .foregroundStyle(Color.veloraInkSecondary)
            }

            Spacer()

            if step < stepTitles.count - 1 {
                Button("下一步") {
                    withAnimation(.easeInOut(duration: 0.18)) { step += 1 }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.veloraAccent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button("完成并开始使用") {
                    MacOnboardingState.isCompleted = true
                    onComplete()
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.veloraAccent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(Color.veloraSurface)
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
}
