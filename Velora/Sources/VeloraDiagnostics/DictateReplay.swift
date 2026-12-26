#if os(macOS)
import AVFoundation
import Foundation
import Velora
import VeloraMLX
import VeloraXASR

func xasrConfiguration(options: DiagnosticOptions) throws -> XASRRecognizer.Configuration {
    if let directory = options.optionalValue("--model-dir") {
        return .init(modelDirectory: URL(fileURLWithPath: directory))
    }
    if let resolved = XASRRecognizer.Configuration.resolvedDefault() {
        return resolved
    }
    throw PipelineError.asrUnavailable("xasr_model_missing: run scripts/setup_xasr.sh or set VELORA_XASR_DIR")
}

/// Feeds an audio file to a streaming recognizer the way the app does:
/// `chunkMS` buffers at the file's native format, resampled to 16 kHz mono,
/// then `gapMS` of silence (speaker stopped, key not yet released).
struct AudioFileReplayer {
    let file: AVAudioFile
    let chunkFrames: AVAudioFrameCount
    let resampler: StreamingAudioResampler
    let audioMS: Int

    init(path: String, chunkMS: Int) throws {
        file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        chunkFrames = AVAudioFrameCount(format.sampleRate * Double(chunkMS) / 1_000)
        resampler = try StreamingAudioResampler(inputFormat: format)
        audioMS = Int(Double(file.length) / format.sampleRate * 1_000)
    }

    var outputSampleRate: Int { Int(resampler.outputFormat.sampleRate) }

    /// `speed` 1 paces buffers in real time from `start`, N runs N× faster,
    /// 0 pushes as fast as possible. `progress` gets the audio pushed so far (ms).
    func run(
        into recognizer: any StreamingRecognizer,
        speed: Double,
        gapMS: Int,
        start: Date,
        progress: (Int) -> Void = { _ in }
    ) async throws {
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw PipelineError.asrUnavailable("audio_buffer_alloc_failed")
        }
        silence.frameLength = chunkFrames
        for channel in 0..<Int(format.channelCount) {
            silence.floatChannelData?[channel].update(repeating: 0, count: Int(chunkFrames))
        }

        var pushedMS = 0.0
        func push(_ input: AVAudioPCMBuffer) async throws {
            recognizer.accept(samples: try resampler.convert(input))
            pushedMS += Double(input.frameLength) / format.sampleRate * 1_000
            progress(Int(pushedMS))
            if speed > 0 {
                let wait = pushedMS / speed / 1_000 - Date().timeIntervalSince(start)
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
        }

        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: chunkFrames)
            try await push(buffer)
        }
        let chunkMS = Double(chunkFrames) / format.sampleRate * 1_000
        for _ in 0..<max(0, Int(Double(gapMS) / chunkMS)) {
            try await push(silence)
        }
        recognizer.accept(samples: try resampler.flush())
    }
}

/// Polisher adapter for `--no-draft`: same model and cache, never a draft.
struct NoDraftPolisher: DraftPolisher {
    let base: any DraftPolisher

    func polish(transcript: String, draft: [Int]?) async throws -> PolishResult {
        try await base.polish(transcript: transcript, draft: nil)
    }
}

/// `dictate-replay <audio>...`: the input-mode speculative path, offline.
/// Each file streams at `--speed` through XASRRecognizer; every endpoint goes
/// to a RollingComposer backed by MLXDraftPolisher; after the file (plus
/// `--gap-ms` of silence) the key is "released": finish() → commit().
///
/// T_asr = release → final transcript; T4 = release → polished text ready.
/// Models load and the polisher prewarms once, before the first file, like
/// the app at launch; the KV cache persists across files as across dictations.
func dictateReplayReport(arguments: [String], options: DiagnosticOptions) async throws -> DiagnosticReport {
    let flags: Set<String> = ["--no-draft", "--no-prompt-lookup", "--quiet"]
    var paths: [String] = []
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument.hasPrefix("--") {
            let takesValue = !flags.contains(argument) && index + 1 < arguments.count
                && !arguments[index + 1].hasPrefix("--")
            index += takesValue ? 2 : 1
        } else {
            paths.append(argument)
            index += 1
        }
    }
    guard !paths.isEmpty else {
        throw PipelineError.unsupportedMode("dictate-replay requires at least one audio path")
    }
    let speed = Double(options.value("--speed", default: "1")) ?? 1
    let gapMS = options.intValue("--gap-ms", default: 350)
    let useDraft = !options.flag("--no-draft")
    let quiet = options.flag("--quiet")

    let asrConfiguration = try xasrConfiguration(options: options)
    var environment = ProcessInfo.processInfo.environment
    if let directory = options.optionalValue("--polish-model-dir") {
        environment["VELORA_POLISH_MODEL_DIR"] = directory
    }
    guard var polishConfiguration = MLXDraftPolisher.Configuration.resolvedDefault(environment: environment) else {
        throw PipelineError.localModelUnavailable(
            "polish_model_missing: set VELORA_POLISH_MODEL_DIR or install Models/\(SpeculativePolishAssets.modelName)"
        )
    }
    if let baseDraft = options.optionalValue("--base-draft-tokens").flatMap(Int.init), baseDraft > 0 {
        polishConfiguration.baseDraftTokens = baseDraft
    }
    if let maxDraft = options.optionalValue("--max-draft-tokens").flatMap(Int.init), maxDraft > 0 {
        polishConfiguration.maxDraftTokens = maxDraft
    }
    if !useDraft || options.flag("--no-prompt-lookup") {
        polishConfiguration.enablePromptLookup = false
    }

    let loadStart = Date()
    let recognizer = try XASRRecognizer(configuration: asrConfiguration)
    let mlx = MLXDraftPolisher(configuration: polishConfiguration)
    try await mlx.prewarm()
    let loadMS = elapsedMS(since: loadStart)
    let polisher: any DraftPolisher = useDraft ? mlx : NoDraftPolisher(base: mlx)

    var rows: [DictateReplayRow] = []
    for path in paths {
        let replayer = try AudioFileReplayer(path: path, chunkMS: 100)
        let composer = RollingComposer(polisher: polisher)
        let start = Date()
        let events = recognizer.start(sampleRate: replayer.outputSampleRate)
        let feeder = Task {
            for await event in events {
                if case .endpoint(_, let text) = event { await composer.onEndpoint(text) }
            }
        }
        try await replayer.run(into: recognizer, speed: speed, gapMS: gapMS, start: start)

        let release = Date()
        let transcript = await recognizer.finish()
        let tASR = elapsedMS(since: release)
        await feeder.value
        let output = try await composer.commit(transcript)
        let t4 = elapsedMS(since: release)

        // The app's post-processing (rule floor + guards), for visibility only.
        let compose = try await SpeculativeComposeEngine(polishedText: output.text).compose(
            ComposeRequest(
                text: transcript,
                mode: .input,
                sourceLanguage: TranslationLanguageResolver.dominantLanguage(in: transcript, candidates: ["zh", "en"]) ?? "zh",
                context: ContextSnapshot(appBundle: "diagnostics", nearbyText: "", mode: .input)
            )
        )
        let row = DictateReplayRow(
            audio: URL(fileURLWithPath: path).lastPathComponent,
            audioMS: replayer.audioMS,
            tASRMS: tASR,
            t4MS: t4,
            transcript: transcript,
            polished: output.text,
            guardWarnings: compose.warnings,
            trace: output.trace
        )
        rows.append(row)
        if !quiet {
            let trace = output.trace
            let stats = trace.finalStats
            let line = "\(row.audio) audio=\(row.audioMS)ms T_asr=\(tASR)ms T4=\(t4)ms "
                + "endpoints=\(trace.endpoints.count) started=\(trace.started) cancelled=\(trace.cancelled) "
                + "final=\(trace.finalSource) final_wall=\(trace.finalWallMS)ms "
                + "out=\(stats?.outputTokens ?? 0) accepted=\(stats?.acceptedDraftTokens ?? 0) calls=\(stats?.targetCalls ?? 0)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let rowsJSON = String(decoding: try encoder.encode(rows), as: UTF8.self)
    if let out = options.optionalValue("--out") {
        try Data(rowsJSON.utf8).write(to: URL(fileURLWithPath: out))
    }
    let t4 = rows.map(\.t4MS)
    let tASR = rows.map(\.tASRMS)
    return DiagnosticReport(
        module: "dictate-replay",
        ok: rows.allSatisfy { !$0.polished.isEmpty },
        summary: "dictate_replay_ok",
        details: [
            "draft": useDraft ? "on" : "off",
            "speed": "\(speed)",
            "polish_model": polishConfiguration.modelDirectory.lastPathComponent,
            "rows": rowsJSON,
        ],
        metrics: [
            "files": rows.count,
            "model_load_and_prewarm_ms": loadMS,
            "t_asr_p50_ms": percentile(tASR, 0.5),
            "t_asr_p90_ms": percentile(tASR, 0.9),
            "t4_p50_ms": percentile(t4, 0.5),
            "t4_p90_ms": percentile(t4, 0.9),
        ],
        output: rows.count == 1 ? rows[0].polished : nil
    )
}

func v6TranslateReport(options: DiagnosticOptions) async throws -> DiagnosticReport {
    let text = options.value("--text", default: "")
    guard !text.isEmpty else {
        throw PipelineError.emptyInput
    }
    let source = options.value("--from", default: "auto")
    let target = options.value("--to", default: "en")
    var environment = ProcessInfo.processInfo.environment
    if let directory = options.optionalValue("--polish-model-dir") {
        environment["VELORA_POLISH_MODEL_DIR"] = directory
    }
    guard let config = MLXDraftPolisher.Configuration.resolvedDefault(environment: environment) else {
        throw PipelineError.localModelUnavailable("polish_model_missing")
    }
    let polisher = MLXDraftPolisher(configuration: config)
    let loadStart = Date()
    try await polisher.prewarm()
    let loadMS = elapsedMS(since: loadStart)
    let result = try await polisher.translate(text: text, sourceLanguage: source, targetLanguage: target)
    return DiagnosticReport(
        module: "v6-translate",
        ok: !result.text.isEmpty,
        summary: result.text.isEmpty ? "empty_translation" : "v6_translate_ok",
        details: [
            "model": config.modelDirectory.lastPathComponent,
            "format": config.format.rawValue,
            "from": source,
            "to": target,
        ],
        metrics: [
            "load_and_prewarm_ms": loadMS,
            "first_token_ms": Int(result.stats.firstTokenMS.rounded()),
            "wall_ms": Int(result.stats.wallMS.rounded()),
            "output_tokens": result.stats.outputTokens,
        ],
        output: result.text
    )
}

func v6CommandReport(options: DiagnosticOptions) async throws -> DiagnosticReport {
    let selection = options.value("--selection", default: "")
    let instruction = options.value("--instruction", default: "")
    guard !instruction.isEmpty else {
        throw PipelineError.emptyInput
    }
    var environment = ProcessInfo.processInfo.environment
    if let directory = options.optionalValue("--polish-model-dir") {
        environment["VELORA_POLISH_MODEL_DIR"] = directory
    }
    guard let config = MLXDraftPolisher.Configuration.resolvedDefault(environment: environment) else {
        throw PipelineError.localModelUnavailable("polish_model_missing")
    }
    let polisher = MLXDraftPolisher(configuration: config)
    let loadStart = Date()
    try await polisher.prewarm()
    let loadMS = elapsedMS(since: loadStart)
    let result = try await polisher.runCommand(selection: selection, instruction: instruction, language: options.optionalValue("--lang"))
    return DiagnosticReport(
        module: "v6-command",
        ok: !result.text.isEmpty,
        summary: result.text.isEmpty ? "empty_command_output" : "v6_command_ok",
        details: [
            "model": config.modelDirectory.lastPathComponent,
            "format": config.format.rawValue,
            "delivery": result.delivery.rawValue,
        ],
        metrics: [
            "load_and_prewarm_ms": loadMS,
            "first_token_ms": Int(result.stats.firstTokenMS.rounded()),
            "wall_ms": Int(result.stats.wallMS.rounded()),
            "output_tokens": result.stats.outputTokens,
        ],
        output: result.text
    )
}

struct DictateReplayRow: Encodable {
    var audio: String
    var audioMS: Int
    var tASRMS: Int
    var t4MS: Int
    var transcript: String
    var polished: String
    var guardWarnings: [String]
    var trace: RollingComposer.Trace
}

/// Nearest-rank percentile.
private func percentile(_ values: [Int], _ p: Double) -> Int {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1)]
}
#endif
