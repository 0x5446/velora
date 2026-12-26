import AudioToolbox
import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import Velora
import SwiftUI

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
struct MacDictionaryRowView: View {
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

    private var isBiasingOnly: Bool {
        record.term == record.replacement
    }

    private var edited: Bool {
        if isBiasingOnly {
            return replacement != record.replacement
        }
        return term != record.term || replacement != record.replacement
    }

    private var commitDisabled: Bool {
        if isBiasingOnly {
            return !VeloraLearnGate.isStandaloneProperHotword(replacement)
        }
        return term.trimmingCharacters(in: .whitespaces).isEmpty
            || replacement.trimmingCharacters(in: .whitespaces).isEmpty
            || term == replacement
    }

    private func commitEdit() {
        guard edited && !commitDisabled else { return }
        if isBiasingOnly {
            model.update(record, newTerm: replacement, newReplacement: replacement)
        } else {
            model.update(record, newTerm: term, newReplacement: replacement)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                if isBiasingOnly {
                    TextField("专有热词（仅用于语音偏置）", text: $replacement)
                        .labelsHidden()
                        .accessibilityLabel("专有热词")
                        .textFieldStyle(.plain)
                        .font(VeloraFont.body(12))
                        .foregroundStyle(record.disabled ? Color.veloraInkSecondary : Color.veloraInkPrimary)
                        .strikethrough(record.disabled && !edited)
                        .frame(minWidth: 160, maxWidth: .infinity)
                } else {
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
                }
                if edited {
                    Button {
                        commitEdit()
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
                if isBiasingOnly {
                    Label("仅热词", systemImage: "waveform")
                        .help("仅用于 X-ASR / Qwen3-ASR 语音识别热词偏置，不做文本硬替换")
                }
                if record.hardReplace && !isBiasingOnly {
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
            commitEdit()
        }
    }

    private var actionsMenu: some View {
        Menu {
            if !isBiasingOnly {
                Toggle("每次强制替换", isOn: Binding(
                    get: { record.hardReplace },
                    set: { model.setHardReplace(record, hard: $0) }
                ))
            }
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
    case invalidInputFormat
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

        // Resolve preferred CoreAudio device ID outside `lock` so IPC never
        // blocks audio tap callbacks.
        let preferredDeviceID = MacAudioInputDeviceManager.resolvePreferredInputDeviceID()
        return try startRecording(preferredDeviceID: preferredDeviceID)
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

    private func startRecording(preferredDeviceID: AudioDeviceID?) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        // isTearingDown covers the window where stop() has cleared the state
        // but the old engine's tap is still draining outside the lock — a new
        // recording started then could receive the old tap's late buffers.
        guard engine == nil, !isTearingDown else {
            throw MacAudioCaptureError.recordingAlreadyRunning
        }

        let (engine, format) = try Self.makeValidatedAudioEngine(preferredDeviceID: preferredDeviceID)
        let input = engine.inputNode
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

    /// Creates an `AVAudioEngine` with a validated non-zero input format.
    /// If binding a custom/Bluetooth microphone yields a transient `0 Hz / 0 ch`
    /// or mismatched AUHAL format (which would throw an uncatchable ObjC
    /// `NSException` in `AVAudioFile`/`installTap`), falls back cleanly to a
    /// fresh default `AVAudioEngine`.
    private static func makeValidatedAudioEngine(
        preferredDeviceID: AudioDeviceID?
    ) throws -> (AVAudioEngine, AVAudioFormat) {
        if let preferredDeviceID {
            let customEngine = AVAudioEngine()
            if MacAudioInputDeviceManager.bindInputDevice(preferredDeviceID, to: customEngine) {
                let input = customEngine.inputNode
                let outFormat = input.outputFormat(forBus: 0)
                let inFormat = input.inputFormat(forBus: 0)
                if outFormat.sampleRate > 0,
                   outFormat.channelCount > 0,
                   inFormat.sampleRate > 0,
                   inFormat.channelCount > 0,
                   abs(outFormat.sampleRate - inFormat.sampleRate) < 1.0 {
                    return (customEngine, outFormat)
                }
            }
        }

        let fallbackEngine = AVAudioEngine()
        let fallbackFormat = fallbackEngine.inputNode.outputFormat(forBus: 0)
        guard fallbackFormat.sampleRate > 0, fallbackFormat.channelCount > 0 else {
            throw MacAudioCaptureError.invalidInputFormat
        }
        return (fallbackEngine, fallbackFormat)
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
