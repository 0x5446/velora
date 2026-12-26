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

/// 4-step first-run onboarding wizard:
/// 1. Privacy promise & Microphone/Accessibility permissions + Fn key check
/// 2. Progressive on-device model downloads (with HF / HF-Mirror selector)
/// 3. Language preset, core shortcuts & Launch at Login
/// 4. Interactive live dictation sandbox
struct MacOnboardingView: View {
    var onComplete: () -> Void

    @State private var step = 0
    @State private var accessibilityTrusted = AXIsProcessTrusted()
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var fnKeyStatus = MacSystemFnKeyInspector.currentStatus()
    @State private var selectedLanguagePreset: VeloraLanguagePreset = MacLanguagePresetSettings.current
    @State private var launchAtLoginEnabled = MacLaunchAtLogin.isEnabled
    @State private var sandboxText = ""
    @FocusState private var sandboxFocused: Bool
    @StateObject private var hotKeys = MacHotKeySettingsModel()
    @ObservedObject private var downloadManager = MacModelDownloadManager.shared
    @AppStorage(MacHotKeyTriggerStyle.defaultsKey) private var triggerStyleRaw = MacHotKeyTriggerStyle.hybrid.rawValue

    private var stepTitles: [String] {
        [
            MacL10n.tr("onboarding.step.permissions"),
            MacL10n.tr("onboarding.step.models"),
            MacL10n.tr("onboarding.step.shortcuts"),
            MacL10n.tr("onboarding.step.try_it"),
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.veloraBorder)

            Group {
                switch step {
                case 0:
                    permissionsStep
                case 1:
                    modelsStep
                case 2:
                    shortcutsStep
                default:
                    tryItStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(24)

            Divider().overlay(Color.veloraBorder)
            footer
        }
        .frame(width: 660, height: 560)
        .background(Color.veloraBackground)
        .onAppear {
            refreshPermissions()
            downloadManager.refreshInstallationStatus()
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
                    Text(MacL10n.tr("onboarding.welcome_title"))
                        .font(VeloraFont.display(18, weight: .semibold))
                        .foregroundStyle(Color.veloraInkPrimary)
                }
                Text(MacL10n.tr("onboarding.welcome_subtitle"))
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
        VStack(alignment: .leading, spacing: 14) {
            Text(MacL10n.tr("onboarding.permissions.headline"))
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)

            permissionCard(
                icon: "mic.fill",
                title: MacL10n.tr("onboarding.permissions.mic_title"),
                subtitle: MacL10n.tr("onboarding.permissions.mic_subtitle"),
                granted: microphoneStatus == .authorized,
                actionTitle: microphoneStatus == .notDetermined
                    ? MacL10n.tr("onboarding.permissions.request")
                    : MacL10n.tr("onboarding.permissions.open_settings"),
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
                title: MacL10n.tr("onboarding.permissions.ax_title"),
                subtitle: MacL10n.tr("onboarding.permissions.ax_subtitle"),
                granted: accessibilityTrusted,
                actionTitle: MacL10n.tr("onboarding.permissions.open_system_settings"),
                action: {
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                    openPrivacyPane("Privacy_Accessibility")
                }
            )

            if case .systemBound(let actionLabel) = fnKeyStatus {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.veloraAccent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MacL10n.tr("onboarding.fn_warning_title", actionLabel))
                            .font(VeloraFont.body(12, weight: .semibold))
                            .foregroundStyle(Color.veloraInkPrimary)
                        Text(MacL10n.tr("onboarding.fn_warning_detail"))
                            .font(VeloraFont.caption(10.5))
                            .foregroundStyle(Color.veloraInkSecondary)
                    }
                    Spacer()
                    Button(MacL10n.tr("settings.keyboard_settings")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
                .padding(12)
                .background(Color.veloraAccentMuted.opacity(0.38), in: RoundedRectangle(cornerRadius: VeloraRadius.medium))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.medium)
                        .strokeBorder(Color.veloraAccent.opacity(0.3), lineWidth: 1)
                )
            }

            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(Color.veloraSuccess)
                Text(MacL10n.tr("onboarding.privacy_pledge"))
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
                Label(MacL10n.tr("onboarding.permissions.granted"), systemImage: "checkmark.circle.fill")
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

    // MARK: - Step 2: On-Device Models

    private var modelsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(MacL10n.tr("onboarding.models.headline"))
                    .font(VeloraFont.heading(16))
                    .foregroundStyle(Color.veloraInkPrimary)
                Text(MacL10n.tr("onboarding.models.subtitle"))
                    .font(VeloraFont.caption(11.5))
                    .foregroundStyle(Color.veloraInkSecondary)

                MacModelManagerView(mode: .onboarding)
            }
        }
    }

    // MARK: - Step 3: Language & Shortcuts

    private var shortcutsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(MacL10n.tr("onboarding.shortcuts.headline"))
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)

            VStack(alignment: .leading, spacing: 6) {
                Text(MacL10n.tr("settings.language_preset"))
                    .font(VeloraFont.body(12, weight: .semibold))
                    .foregroundStyle(Color.veloraInkSecondary)
                Picker(MacL10n.tr("settings.language_preset"), selection: Binding(
                    get: { selectedLanguagePreset },
                    set: { preset in
                        selectedLanguagePreset = preset
                        MacLanguagePresetSettings.current = preset
                        VeloraSettingsStore.shared.update { settings in
                            settings.sourceLanguage = preset.defaultSourceLanguage
                            settings.targetLanguage = preset.defaultTargetLanguage
                            settings.preferredInsertLanguage = preset.defaultTargetLanguage
                        }
                        MacSpeculativeEngines.shared.reloadASRArchitectureMode()
                    }
                )) {
                    Text("English").tag(VeloraLanguagePreset.english)
                    Text(MacL10n.tr("settings.lang_zh_en")).tag(VeloraLanguagePreset.zhEnBilingual)
                    Text(MacL10n.tr("settings.lang_multilingual")).tag(VeloraLanguagePreset.multilingual)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(spacing: 8) {
                shortcutRow(
                    keycap: hotKeys.capturePreset.displayName,
                    title: MacL10n.tr("onboarding.shortcuts.dictate_title"),
                    detail: MacL10n.tr("onboarding.shortcuts.dictate_detail")
                )
                shortcutRow(
                    keycap: hotKeys.translatePreset.displayName,
                    title: MacL10n.tr("onboarding.shortcuts.translate_title"),
                    detail: MacL10n.tr("onboarding.shortcuts.translate_detail")
                )
                shortcutRow(
                    keycap: hotKeys.commandPreset.displayName,
                    title: MacL10n.tr("onboarding.shortcuts.command_title"),
                    detail: MacL10n.tr("onboarding.shortcuts.command_detail")
                )
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(MacL10n.tr("settings.trigger_style"))
                        .font(VeloraFont.body(12, weight: .semibold))
                        .foregroundStyle(Color.veloraInkSecondary)
                    Picker(MacL10n.tr("settings.trigger_style"), selection: $triggerStyleRaw) {
                        ForEach(MacHotKeyTriggerStyle.allCases) { style in
                            Text(style.displayName).tag(style.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Spacer(minLength: 8)
                Toggle(MacL10n.tr("settings.launch_at_login_short"), isOn: Binding(
                    get: { launchAtLoginEnabled },
                    set: { enabled in
                        _ = MacLaunchAtLogin.setEnabled(enabled)
                        launchAtLoginEnabled = MacLaunchAtLogin.isEnabled
                    }
                ))
                .toggleStyle(.switch)
                .font(VeloraFont.body(12, weight: .medium))
            }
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

    // MARK: - Step 4: Live Try-It Sandbox

    private var tryItStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(MacL10n.tr("onboarding.try.headline", hotKeys.capturePreset.displayName))
                .font(VeloraFont.heading(16))
                .foregroundStyle(Color.veloraInkPrimary)

            Text(MacL10n.tr("onboarding.try.prompt_sample"))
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
                    Text(MacL10n.tr("onboarding.try.placeholder", hotKeys.capturePreset.displayName))
                        .font(VeloraFont.body(13))
                        .foregroundStyle(Color.veloraInkSecondary.opacity(0.65))
                        .padding(15)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 170, maxHeight: 220)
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
                    Button(MacL10n.tr("common.clear")) { sandboxText = "" }
                        .buttonStyle(.borderless)
                        .font(VeloraFont.caption(11))
                        .foregroundStyle(Color.veloraInkSecondary)
                }
                Spacer()
                Text(MacL10n.tr("onboarding.try.menubar_hint"))
                    .font(VeloraFont.caption(11))
                    .foregroundStyle(Color.veloraInkSecondary)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if step > 0 {
                Button(MacL10n.tr("onboarding.action.back")) {
                    withAnimation(.easeInOut(duration: 0.18)) { step -= 1 }
                }
                .controlSize(.regular)
            } else {
                Button(MacL10n.tr("onboarding.action.skip")) {
                    MacOnboardingState.isCompleted = true
                    onComplete()
                }
                .buttonStyle(.borderless)
                .font(VeloraFont.caption(12))
                .foregroundStyle(Color.veloraInkSecondary)
            }

            Spacer()

            if step < stepTitles.count - 1 {
                Button(MacL10n.tr("onboarding.action.next")) {
                    withAnimation(.easeInOut(duration: 0.18)) { step += 1 }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.veloraAccent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(MacL10n.tr("onboarding.action.finish")) {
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
        fnKeyStatus = MacSystemFnKeyInspector.currentStatus()
        launchAtLoginEnabled = MacLaunchAtLogin.isEnabled
    }

    private func openPrivacyPane(_ pane: String) {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        )
    }
}
