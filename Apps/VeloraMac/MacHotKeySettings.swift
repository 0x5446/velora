import AppKit
import Carbon
import Foundation

enum MacHotKeyInvocation {
    case capture
    case translate
    case command
}

enum MacHotKeyEvent {
    case press(MacHotKeyInvocation)
    case release(MacHotKeyInvocation, heldDuration: TimeInterval)
}

enum MacHotKeyTriggerStyle: String, CaseIterable, Identifiable {
    case hybrid
    case toggle
    case hold

    static let defaultsKey = "velora.mac.hotkey.triggerStyle"
    static let holdThresholdSeconds: TimeInterval = 0.35

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hybrid:
            return MacL10n.tr("hotkey.style.hybrid")
        case .toggle:
            return MacL10n.tr("hotkey.style.toggle")
        case .hold:
            return MacL10n.tr("hotkey.style.hold")
        }
    }

    static var current: MacHotKeyTriggerStyle {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let style = MacHotKeyTriggerStyle(rawValue: raw) else {
            return .hybrid
        }
        return style
    }
}

enum MacSoundFeedbackSettings {
    static let enabledKey = "velora.mac.soundFeedback.enabled"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}

enum MacHUDTranscriptSettings {
    static let enabledKey = "velora.mac.hud.liveTranscript"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}

@MainActor
enum MacSoundCue {
    private static func play(_ name: String, volume: Float) {
        guard MacSoundFeedbackSettings.isEnabled,
              let sound = NSSound(named: NSSound.Name(name)) else {
            return
        }
        sound.stop()
        sound.volume = volume
        sound.play()
    }

    static func startRecording() { play("Tink", volume: 0.20) }
    static func stopRecording() { play("Pop", volume: 0.22) }
    static func inserted() { play("Glass", volume: 0.14) }
    static func cancelled() { play("Funk", volume: 0.14) }
}

enum MacHotKeyPreset: String, CaseIterable, Identifiable {
    case function
    case functionShift
    case functionOption
    case optionSpace
    case optionShiftSpace
    case optionCommandSpace
    case controlSpace
    case controlShiftSpace
    case commandShiftSpace

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .function:
            return "Fn"
        case .functionShift:
            return "Fn ⇧"
        case .functionOption:
            return "Fn ⌥"
        case .optionSpace:
            return "⌥ Space"
        case .optionShiftSpace:
            return "⌥ ⇧ Space"
        case .optionCommandSpace:
            return "⌥ ⌘ Space"
        case .controlSpace:
            return "⌃ Space"
        case .controlShiftSpace:
            return "⌃ ⇧ Space"
        case .commandShiftSpace:
            return "⌘ ⇧ Space"
        }
    }

    var shortDisplayName: String {
        switch self {
        case .function:
            return "Fn"
        case .functionShift:
            return "Fn+⇧"
        case .functionOption:
            return "Fn+⌥"
        case .optionSpace:
            return "⌥ Space"
        case .optionShiftSpace:
            return "⌥⇧ Space"
        case .optionCommandSpace:
            return "⌥⌘ Space"
        case .controlSpace:
            return "⌃ Space"
        case .controlShiftSpace:
            return "⌃⇧ Space"
        case .commandShiftSpace:
            return "⌘⇧ Space"
        }
    }

    var detailText: String {
        switch self {
        case .function, .functionShift, .functionOption:
            return MacL10n.tr("hotkey.preset.fn_detail")
        case .optionSpace, .optionShiftSpace, .optionCommandSpace:
            return MacL10n.tr("hotkey.preset.opt_space_detail")
        case .controlSpace, .controlShiftSpace:
            return MacL10n.tr("hotkey.preset.ctrl_space_detail")
        case .commandShiftSpace:
            return MacL10n.tr("hotkey.preset.cmd_shift_space_detail")
        }
    }

    var carbonRegistration: (keyCode: UInt32, modifiers: UInt32)? {
        switch self {
        case .optionSpace:
            return (UInt32(kVK_Space), UInt32(optionKey))
        case .optionShiftSpace:
            return (UInt32(kVK_Space), UInt32(optionKey | shiftKey))
        case .optionCommandSpace:
            return (UInt32(kVK_Space), UInt32(optionKey | cmdKey))
        case .controlSpace:
            return (UInt32(kVK_Space), UInt32(controlKey))
        case .controlShiftSpace:
            return (UInt32(kVK_Space), UInt32(controlKey | shiftKey))
        case .commandShiftSpace:
            return (UInt32(kVK_Space), UInt32(cmdKey | shiftKey))
        case .function, .functionShift, .functionOption:
            return nil
        }
    }

    var usesFunctionModifier: Bool {
        self == .function || self == .functionShift || self == .functionOption
    }
}

struct MacHotKeyPreferences: Equatable {
    var capture: MacHotKeyPreset
    var translate: MacHotKeyPreset
    var command: MacHotKeyPreset

    static let defaults = MacHotKeyPreferences(
        capture: .function,
        translate: .functionShift,
        command: .functionOption
    )

    var captureDisplayName: String {
        capture.displayName
    }

    var translateDisplayName: String {
        translate.displayName
    }

    var commandDisplayName: String {
        command.displayName
    }
}

struct MacHotKeyConflict: Equatable {
    var title: String
    var detail: String
    var statusLine: String
}

enum MacHotKeyConflictDetector {
    /// Known macOS dictation utilities that commonly install a global Fn key tap.
    private static let knownFnDictationKeywords = [
        "wispr", "superwhisper", "voiceink", "handy", "aquavoice", "typeless", "spokenly",
    ]

    @MainActor
    static func functionKeyConflict(for preferences: MacHotKeyPreferences) -> MacHotKeyConflict? {
        guard preferences.capture.usesFunctionModifier
            || preferences.translate.usesFunctionModifier
            || preferences.command.usesFunctionModifier else {
            return nil
        }

        let selfBundle = Bundle.main.bundleIdentifier?.lowercased() ?? "app.velora.mac"
        let conflictingApps = NSWorkspace.shared.runningApplications
            .filter { app in
                let bundleID = (app.bundleIdentifier ?? "").lowercased()
                guard bundleID != selfBundle else { return false }
                let name = (app.localizedName ?? "").lowercased()
                return knownFnDictationKeywords.contains { kw in
                    name.contains(kw) || bundleID.contains(kw)
                }
            }
            .compactMap(\.localizedName)

        guard !conflictingApps.isEmpty else {
            return nil
        }

        let appList = conflictingApps.uniqued().joined(separator: ", ")
        return MacHotKeyConflict(
            title: MacL10n.tr("hotkey.conflict.title"),
            detail: MacL10n.tr("hotkey.conflict.detail", appList),
            statusLine: "fn_conflict app=\(appList)"
        )
    }
}

final class MacHotKeyStore: @unchecked Sendable {
    static let shared = MacHotKeyStore()
    static let didChangeNotification = Notification.Name("MacHotKeyStoreDidChange")
    static let notificationPreferencesKey = "preferences"

    private enum Key {
        static let capture = "velora.mac.hotkey.capture"
        static let translate = "velora.mac.hotkey.translate"
        static let command = "velora.mac.hotkey.command"
    }

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
    }

    func load() -> MacHotKeyPreferences {
        MacHotKeyPreferences(
            capture: preset(forKey: Key.capture, defaultValue: MacHotKeyPreferences.defaults.capture),
            translate: preset(forKey: Key.translate, defaultValue: .functionShift),
            command: preset(forKey: Key.command, defaultValue: .functionOption)
        )
    }

    func save(_ preferences: MacHotKeyPreferences) {
        let previous = load()
        defaults.set(preferences.capture.rawValue, forKey: Key.capture)
        defaults.set(preferences.translate.rawValue, forKey: Key.translate)
        defaults.set(preferences.command.rawValue, forKey: Key.command)

        guard previous != preferences else {
            return
        }

        notificationCenter.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: [Self.notificationPreferencesKey: preferences]
        )
    }

    func update(_ mutate: (inout MacHotKeyPreferences) -> Void) {
        var preferences = load()
        mutate(&preferences)
        save(preferences)
    }

    private func preset(forKey key: String, defaultValue: MacHotKeyPreset) -> MacHotKeyPreset {
        guard let rawValue = defaults.string(forKey: key),
              let preset = MacHotKeyPreset(rawValue: rawValue) else {
            return defaultValue
        }
        return preset
    }

}

@MainActor
final class MacHotKeySettingsModel: ObservableObject {
    @Published var capturePreset: MacHotKeyPreset {
        didSet { persistFromView() }
    }
    @Published var translatePreset: MacHotKeyPreset {
        didSet { persistFromView() }
    }
    @Published var commandPreset: MacHotKeyPreset {
        didSet { persistFromView() }
    }

    private let store: MacHotKeyStore
    private var isApplying = false

    init(store: MacHotKeyStore = .shared) {
        self.store = store
        let preferences = store.load()
        capturePreset = preferences.capture
        translatePreset = preferences.translate
        commandPreset = preferences.command
    }

    var preferences: MacHotKeyPreferences {
        MacHotKeyPreferences(
            capture: capturePreset,
            translate: translatePreset,
            command: commandPreset
        )
    }

    var compatibilitySummary: String {
        if capturePreset.usesFunctionModifier || translatePreset.usesFunctionModifier || commandPreset.usesFunctionModifier {
            return "Fn 会优先监听；若当前系统设置拦截 Fn/Globe，切到 Space 组合键即可继续使用。"
        }
        return "当前快捷键走系统 Hot Key 注册，兼容性最高。"
    }

    func useSpaceFallback() {
        capturePreset = .optionSpace
        translatePreset = .optionShiftSpace
        commandPreset = .optionCommandSpace
    }

    func reload() {
        apply(store.load())
    }

    private func apply(_ preferences: MacHotKeyPreferences) {
        guard self.preferences != preferences else {
            return
        }

        isApplying = true
        capturePreset = preferences.capture
        translatePreset = preferences.translate
        commandPreset = preferences.command
        isApplying = false
    }

    private func persistFromView() {
        guard !isApplying else {
            return
        }
        store.save(preferences)
    }
}

private extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
