import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import ServiceManagement
import SwiftUI
import Velora

// MARK: - Launch at Login

enum MacLaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

// MARK: - Language Preset & Starter Hotwords Settings

enum MacLanguagePresetSettings {
    static var current: VeloraLanguagePreset {
        get {
            guard let raw = UserDefaults.standard.string(forKey: VeloraLanguagePreset.defaultsKey),
                  let parsed = VeloraLanguagePreset(rawValue: raw) else {
                return VeloraLanguagePreset.defaultPreset()
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: VeloraLanguagePreset.defaultsKey)
        }
    }
}

enum MacStarterHotwordsSettings {
    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: VeloraStarterHotwords.defaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: VeloraStarterHotwords.defaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: VeloraStarterHotwords.defaultsKey)
        }
    }
}

// MARK: - System 🌐 Fn Key Usage Inspector

enum MacSystemFnKeyStatus: Equatable {
    /// AppleFnUsageType == 0 ("Do Nothing") — ideal for Velora.
    case optimal
    /// macOS intercepts 🌐 / Fn for Input Source, Emoji, or Apple Dictation.
    case systemBound(actionLabel: String)
    case unknown

    var needsAttention: Bool {
        if case .systemBound = self { return true }
        return false
    }
}

enum MacSystemFnKeyInspector {
    static func currentStatus() -> MacSystemFnKeyStatus {
        guard let domain = UserDefaults.standard.persistentDomain(forName: "com.apple.HIToolbox"),
              let raw = domain["AppleFnUsageType"] as? Int else {
            // macOS defaults 🌐 to "Change Input Source" when unset on most locales.
            return .unknown
        }
        switch raw {
        case 0:
            return .optimal
        case 1:
            return .systemBound(actionLabel: MacL10n.tr("fn.action.input_source"))
        case 2:
            return .systemBound(actionLabel: MacL10n.tr("fn.action.emoji"))
        case 3:
            return .systemBound(actionLabel: MacL10n.tr("fn.action.dictation"))
        default:
            return .unknown
        }
    }
}

// MARK: - Audio Input Device Picker (CoreAudio + AVAudioEngine)

struct MacAudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    var uid: String
    var name: String
    var deviceID: AudioDeviceID
    var isBluetooth: Bool

    var id: String { uid }
}

enum MacAudioInputDeviceManager {
    static let preferredUIDKey = "velora.audio.inputDeviceUID.v1"

    static var preferredDeviceUID: String {
        get { UserDefaults.standard.string(forKey: preferredUIDKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: preferredUIDKey) }
    }

    /// Enumerates all currently connected CoreAudio input devices.
    static func availableInputDevices() -> [MacAudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        var devices: [MacAudioInputDevice] = []
        for devID in deviceIDs where hasInputChannels(devID) {
            guard let uid = stringProperty(devID, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(devID, selector: kAudioObjectPropertyName),
                  !uid.isEmpty, !name.isEmpty else {
                continue
            }
            let transport = transportType(devID)
            let isBT = transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
            devices.append(MacAudioInputDevice(uid: uid, name: name, deviceID: devID, isBluetooth: isBT))
        }
        return devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Resolves the user's preferred input device UID to a live CoreAudio `AudioDeviceID`
    /// via a single `kAudioHardwarePropertyTranslateUIDToDevice` query (no full device scan).
    /// Returns `nil` if unset, disconnected, or the device has no input channels.
    static func resolvePreferredInputDeviceID() -> AudioDeviceID? {
        let uid = preferredDeviceUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else { return nil }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: CFString = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &dataSize,
                &deviceID
            )
        }
        guard status == noErr,
              deviceID != AudioDeviceID(kAudioObjectUnknown),
              hasInputChannels(deviceID) else {
            return nil
        }
        return deviceID
    }

    /// Binds a resolved CoreAudio input `AudioDeviceID` onto `engine.inputNode`'s
    /// underlying AUHAL audio unit.
    @discardableResult
    static func bindInputDevice(_ deviceID: AudioDeviceID, to engine: AVAudioEngine) -> Bool {
        guard let audioUnit = engine.inputNode.audioUnit else {
            return false
        }
        var devID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        return status == noErr
    }

    /// Convenience wrapper resolving the preferred UID and binding it onto `engine`.
    @discardableResult
    static func applyPreferredInputDevice(to engine: AVAudioEngine) -> Bool {
        guard let deviceID = resolvePreferredInputDeviceID() else {
            return false
        }
        return bindInputDevice(deviceID, to: engine)
    }

    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    private static func transportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return 0
        }
        return value
    }
}

// MARK: - Voice Snippets Observable Store

@MainActor
final class MacSnippetModel: ObservableObject {
    static let shared = MacSnippetModel()
    static let didChangeNotification = Notification.Name("velora.snippets.didChange")

    @Published private(set) var snippets: [VeloraSnippet] = []
    private let store = VeloraSnippetStore()

    init() {
        refresh()
    }

    func refresh() {
        snippets = store.load()
    }

    func add(trigger: String, expansion: String) {
        let t = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = expansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !e.isEmpty else { return }
        var next = snippets
        let norm = VeloraSnippetMatcher.normalizeTrigger(t)
        if let idx = next.firstIndex(where: { VeloraSnippetMatcher.normalizeTrigger($0.trigger) == norm }) {
            next[idx].trigger = t
            next[idx].expansion = e
            next[idx].isEnabled = true
        } else {
            next.insert(VeloraSnippet(trigger: t, expansion: e, isEnabled: true), at: 0)
        }
        persist(next)
    }

    func toggle(_ snippet: VeloraSnippet) {
        var next = snippets
        guard let idx = next.firstIndex(where: { $0.id == snippet.id }) else { return }
        next[idx].isEnabled.toggle()
        persist(next)
    }

    func remove(_ snippet: VeloraSnippet) {
        let next = snippets.filter { $0.id != snippet.id }
        persist(next)
    }

    func match(utterance: String) -> VeloraSnippet? {
        VeloraSnippetMatcher.match(utterance: utterance, snippets: snippets)
    }

    private func persist(_ next: [VeloraSnippet]) {
        snippets = next
        try? store.save(next)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}
