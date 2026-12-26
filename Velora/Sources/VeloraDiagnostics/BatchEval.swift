#if os(macOS)
import Foundation
import Velora
import VeloraMLX
import VeloraQwenASR
import VeloraSherpaVAD
import VeloraXASR

private struct BatchEvalInputItem: Decodable {
    var id: String
    var audio: String
    var mode: String?
    var app: String?
    var terms: [String]?
    var outputLanguage: String?
    var reference: String?
    var durationSec: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case audio
        case mode
        case app
        case terms
        case outputLanguage = "output_language"
        case reference
        case durationSec = "duration_sec"
    }
}

private struct BatchEvalOutputItem: Codable {
    var id: String
    var mode: String
    var app: String
    var audioSeconds: Double
    var reference: String?
    var outputLanguage: String?

    var xasrText: String?
    var xasrMS: Int?

    var qwen3Text: String?
    var qwen3MS: Int?
    var qwen3TailMS: Int?
    var qwen3VAD: String?
    var qwen3Chunks: Int?
    var qwen3StrongChunks: Int?
    var qwen3WeakChunks: Int?
    var qwen3NoSpeechChunks: Int?
    var qwen3EchoDrops: Int?
    var qwen3EchoStrips: Int?
    var qwen3EmittedAudioSec: Double?
    var qwen3RepetitionGuards: Int?

    var v7Step1FromXASR: String?
    var v7FromXASR: String?
    var v7FromXASRMS: Int?
    var v7FromXASROutputTokens: Int?
    var v7FromXASRGuardWarnings: [String]?
    var typelessRefGuardWarningsVsXASR: [String]?

    var v7Step1FromQwen3: String?
    var v7FromQwen3: String?
    var v7FromQwen3MS: Int?
    var v7FromQwen3OutputTokens: Int?
    var v7FromQwen3GuardWarnings: [String]?
    var typelessRefGuardWarningsVsQwen3: [String]?

    var v7MaxTokens: Int?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case id
        case mode
        case app
        case audioSeconds = "audio_seconds"
        case reference
        case outputLanguage = "output_language"
        case xasrText = "xasr_text"
        case xasrMS = "xasr_ms"
        case qwen3Text = "qwen3_text"
        case qwen3MS = "qwen3_ms"
        case qwen3TailMS = "qwen3_tail_ms"
        case qwen3VAD = "qwen3_vad"
        case qwen3Chunks = "qwen3_chunks"
        case qwen3StrongChunks = "qwen3_strong_chunks"
        case qwen3WeakChunks = "qwen3_weak_chunks"
        case qwen3NoSpeechChunks = "qwen3_no_speech_chunks"
        case qwen3EchoDrops = "qwen3_echo_drops"
        case qwen3EchoStrips = "qwen3_echo_strips"
        case qwen3EmittedAudioSec = "qwen3_emitted_audio_sec"
        case qwen3RepetitionGuards = "qwen3_repetition_guards"
        case v7Step1FromXASR = "v7_step1_from_xasr"
        case v7FromXASR = "v7_from_xasr"
        case v7FromXASRMS = "v7_from_xasr_ms"
        case v7FromXASROutputTokens = "v7_from_xasr_output_tokens"
        case v7FromXASRGuardWarnings = "v7_from_xasr_guard_warnings"
        case typelessRefGuardWarningsVsXASR = "typeless_ref_guard_warnings_vs_xasr"
        case v7Step1FromQwen3 = "v7_step1_from_qwen3"
        case v7FromQwen3 = "v7_from_qwen3"
        case v7FromQwen3MS = "v7_from_qwen3_ms"
        case v7FromQwen3OutputTokens = "v7_from_qwen3_output_tokens"
        case v7FromQwen3GuardWarnings = "v7_from_qwen3_guard_warnings"
        case typelessRefGuardWarningsVsQwen3 = "typeless_ref_guard_warnings_vs_qwen3"
        case v7MaxTokens = "v7_max_tokens"
        case error
    }
}

/// Offline batch ASR + v7 polish/translate runner using Velora's exact production
/// Swift engines (`XASRRecognizer`, `Qwen3ASRTranscriber` + `AudioPauseSegmenter`,
/// and `MLXDraftPolisher`). Models load once per batch and output JSONL is
/// appended per item so interrupted runs can resume seamlessly.
func batchEvalReport(options: DiagnosticOptions) async throws -> DiagnosticReport {
    guard let manifestPath = options.optionalValue("--manifest"), !manifestPath.isEmpty else {
        throw PipelineError.unsupportedMode("batch-eval requires --manifest IN.jsonl")
    }
    guard let outPath = options.optionalValue("--out"), !outPath.isEmpty else {
        throw PipelineError.unsupportedMode("batch-eval requires --out OUT.jsonl")
    }

    let enginesRaw = options.value("--engines", default: "xasr,qwen3").lowercased()
    let engineSet = Set(enginesRaw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    let runXASR = engineSet.contains("xasr")
    let runQwen3 = engineSet.contains("qwen3")
    let runPolish = options.flag("--polish")
    let quiet = options.flag("--quiet")
    let vadMode = options.value("--vad", default: "silero").lowercased()
    let vadThreshold = Float(options.value("--vad-threshold", default: "0.30")) ?? SileroVADClassifier.defaultThreshold

    let pooledSileroVAD: SileroVADClassifier?
    if runQwen3 && vadMode == "silero" {
        let vadCfg = try SileroVADClassifier.Configuration.bundled(threshold: vadThreshold)
        pooledSileroVAD = try SileroVADClassifier(configuration: vadCfg)
        if !quiet {
            fputs("[batch-eval] Loaded SileroVADClassifier (v6.3, threshold=\(vadThreshold))\n", stderr)
        }
    } else if runQwen3 && vadMode != "dsp" {
        throw PipelineError.unsupportedMode("batch-eval --vad must be 'dsp' or 'silero' (got '\(vadMode)')")
    } else {
        pooledSileroVAD = nil
    }

    let manifestText = try String(contentsOfFile: manifestPath, encoding: .utf8)
    let decoder = JSONDecoder()
    var items: [BatchEvalInputItem] = []
    for line in manifestText.split(whereSeparator: \.isNewline) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        items.append(try decoder.decode(BatchEvalInputItem.self, from: Data(trimmed.utf8)))
    }

    let outURL = URL(fileURLWithPath: outPath)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    // Resume support: skip IDs already persisted cleanly (retry any rows that recorded an `error`).
    var doneIDs = Set<String>()
    if let existingText = try? String(contentsOf: outURL, encoding: .utf8) {
        for line in existingText.split(whereSeparator: \.isNewline) {
            if let data = String(line).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = obj["id"] as? String {
                let err = obj["error"] as? String
                if err == nil || err?.isEmpty == true {
                    doneIDs.insert(id)
                }
            }
        }
    }

    let xasr: XASRRecognizer? = runXASR ? try XASRRecognizer(configuration: try xasrConfiguration(options: options)) : nil

    var env = ProcessInfo.processInfo.environment
    if let qwenDir = options.optionalValue("--qwen-model-dir"), !qwenDir.isEmpty {
        env["VELORA_QWEN_ASR_MODEL_DIR"] = qwenDir
    }
    if let polishDir = options.optionalValue("--polish-model-dir"), !polishDir.isEmpty {
        env["VELORA_POLISH_MODEL_DIR"] = polishDir
    }

    var qwenASR: Qwen3ASRTranscriber?
    if runQwen3 {
        guard let qConfig = Qwen3ASRTranscriber.Configuration.resolvedDefault(environment: env) else {
            throw PipelineError.asrUnavailable("qwen3_asr_model_missing")
        }
        let transcriber = Qwen3ASRTranscriber(configuration: qConfig)
        if !quiet {
            fputs("[batch-eval] Prewarming \(qConfig.shortDisplayName)...\n", stderr)
        }
        try await transcriber.prewarm()
        qwenASR = transcriber
    }

    var polisher: MLXDraftPolisher?
    let batchMaxTokens = options.intValue("--max-tokens", default: 2_048)
    if runPolish {
        guard var pConfig = MLXDraftPolisher.Configuration.resolvedDefault(environment: env) else {
            throw PipelineError.localModelUnavailable("polish_model_missing")
        }
        pConfig.maxTokens = max(1_024, batchMaxTokens)
        let p = MLXDraftPolisher(configuration: pConfig)
        if !quiet {
            fputs("[batch-eval] Prewarming MLX polisher (\(pConfig.modelDirectory.resolvingSymlinksInPath().lastPathComponent), format=\(pConfig.format.rawValue), maxTokens=\(pConfig.maxTokens))...\n", stderr)
        }
        try await p.prewarm()
        polisher = p
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    if !FileManager.default.fileExists(atPath: outURL.path) {
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
    }
    let outHandle = try FileHandle(forWritingTo: outURL)
    defer { try? outHandle.close() }
    try outHandle.seekToEnd()

    var processed = 0
    var skipped = 0
    var failed = 0
    let batchStart = Date()

    for (idx, item) in items.enumerated() {
        if doneIDs.contains(item.id) {
            skipped += 1
            continue
        }

        let mode = (item.mode ?? "dictate").lowercased()
        let appCategory = VeloraAppCategory(rawValue: (item.app ?? "general").lowercased()) ?? .general
        let hotwords = item.terms ?? []

        var out = BatchEvalOutputItem(
            id: item.id,
            mode: mode,
            app: appCategory.rawValue,
            audioSeconds: item.durationSec ?? 0,
            reference: item.reference,
            outputLanguage: item.outputLanguage
        )

        do {
            let waveform = try await WhisperMelExtractor.loadAudio16kMono(url: URL(fileURLWithPath: item.audio))
            out.audioSeconds = Double(waveform.count) / 16_000.0

            // 1. X-ASR (streaming feed at speed=0)
            if let xasr {
                let t0 = Date()
                let events = xasr.start(sampleRate: 16_000, hotwords: hotwords)
                let drainTask = Task {
                    for await _ in events {}
                }
                let step = 1_600 // 100ms chunks
                var pos = 0
                while pos < waveform.count {
                    let end = min(waveform.count, pos + step)
                    xasr.accept(samples: Array(waveform[pos..<end]))
                    pos = end
                }
                // 350ms trailing silence to match live dictation release framing.
                xasr.accept(samples: [Float](repeating: 0, count: 5_600))
                let text = await xasr.finish()
                await drainTask.value
                out.xasrText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                out.xasrMS = elapsedMS(since: t0)
            }

            // 2. Qwen3-ASR (exact production `ChunkedQwenASRRecognizer` parity:
            //    segmenter strength gating, empty-context weak chunks, noSpeech & echo guards)
            if let qwenASR {
                let t0 = Date()
                final class TelemetryBox: @unchecked Sendable {
                    let lock = NSLock()
                    var repGuards = 0
                    var chunks = 0
                    var strongChunks = 0
                    var weakChunks = 0
                    var noSpeechChunks = 0
                    var echoDrops = 0
                    var echoStrips = 0
                    var emittedAudioSec: Double = 0
                    var tailMS = 0
                    var classifierName = ""
                }
                let tBox = TelemetryBox()
                let verboseChunks = !quiet
                let chunked = ChunkedQwenASRRecognizer(
                    transcriber: qwenASR,
                    voiceActivityClassifier: pooledSileroVAD,
                    onChunkTelemetry: { telemetry in
                        tBox.lock.withLock {
                            tBox.chunks += 1
                            tBox.classifierName = telemetry.classifierName
                            tBox.emittedAudioSec += telemetry.audioSeconds
                            if telemetry.isTail { tBox.tailMS = telemetry.wallMS }
                            if telemetry.isWeak {
                                tBox.weakChunks += 1
                            } else {
                                tBox.strongChunks += 1
                            }
                            if telemetry.isNoSpeech { tBox.noSpeechChunks += 1 }
                            if telemetry.droppedAsEcho { tBox.echoDrops += 1 }
                            if telemetry.strippedTrailingEcho { tBox.echoStrips += 1 }
                            if telemetry.stoppedByRepetition { tBox.repGuards += 1 }
                        }
                        if verboseChunks {
                            fputs("[batch-eval] \(telemetry.summaryLine)\n", stderr)
                        }
                    }
                )
                let events = chunked.start(sampleRate: 16_000, hotwords: hotwords)
                let drainTask = Task {
                    for await _ in events {}
                }
                let step = 1_600 // 100ms chunks
                var pos = 0
                while pos < waveform.count {
                    let end = min(waveform.count, pos + step)
                    chunked.accept(samples: Array(waveform[pos..<end]))
                    pos = end
                }
                let text = await chunked.finish()
                await drainTask.value
                out.qwen3Text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                out.qwen3MS = elapsedMS(since: t0)
                tBox.lock.withLock {
                    out.qwen3Chunks = tBox.chunks
                    out.qwen3StrongChunks = tBox.strongChunks
                    out.qwen3WeakChunks = tBox.weakChunks
                    out.qwen3NoSpeechChunks = tBox.noSpeechChunks
                    out.qwen3EchoDrops = tBox.echoDrops
                    out.qwen3EchoStrips = tBox.echoStrips
                    out.qwen3EmittedAudioSec = (tBox.emittedAudioSec * 100).rounded() / 100
                    out.qwen3TailMS = tBox.tailMS
                    out.qwen3VAD = tBox.classifierName.isEmpty ? (pooledSileroVAD?.classifierName ?? "dsp_energy") : tBox.classifierName
                    out.qwen3RepetitionGuards = tBox.repGuards
                }
            }

            // 3. v7 MLX polish / two-step translate + production-parity preservation guard
            if let polisher {
                out.v7MaxTokens = polisher.configuration.maxTokens
                let context = PolishContext(app: appCategory, terms: hotwords)

                func productionGuardWarnings(rawASR: String, output: String) -> [String] {
                    let lang = SpeculativePolishAssets.languageTag(transcript: rawASR)
                    let stripped = VeloraTextComposer.strippedFillers(rawASR, sourceLanguage: lang)
                    return OllamaTextIntelligenceEngine.preservationViolations(
                        source: stripped,
                        output: output
                    )
                }

                func runPolishOrTranslate(asrText: String) async throws -> (step1: String, finalText: String, ms: Int, outputTokens: Int, warnings: [String]) {
                    guard !asrText.isEmpty else { return ("", "", 0, 0, []) }
                    let t0 = Date()
                    let polished = try await polisher.polish(transcript: asrText, draft: nil, context: context)
                    let violations = productionGuardWarnings(rawASR: asrText, output: polished.text)
                    if mode == "translate" {
                        let sourceLang = SpeculativePolishAssets.languageTag(transcript: polished.text)
                        let targetLang = item.outputLanguage ?? (sourceLang == "zh" ? "en" : "zh")
                        let tr = try await polisher.translateStream(
                            text: polished.text,
                            sourceLanguage: sourceLang,
                            targetLanguage: targetLang,
                            terms: hotwords,
                            onPartial: nil
                        )
                        return (polished.text, tr.text, elapsedMS(since: t0), tr.stats.outputTokens, violations)
                    }
                    return (polished.text, polished.text, elapsedMS(since: t0), polished.stats.outputTokens, violations)
                }

                if let xText = out.xasrText {
                    let res = try await runPolishOrTranslate(asrText: xText)
                    out.v7Step1FromXASR = mode == "translate" ? res.step1 : nil
                    out.v7FromXASR = res.finalText
                    out.v7FromXASRMS = res.ms
                    out.v7FromXASROutputTokens = res.outputTokens
                    out.v7FromXASRGuardWarnings = res.warnings
                    if mode == "dictate", let ref = item.reference, !ref.isEmpty {
                        out.typelessRefGuardWarningsVsXASR = productionGuardWarnings(rawASR: xText, output: ref)
                    }
                }
                if let qText = out.qwen3Text {
                    let res = try await runPolishOrTranslate(asrText: qText)
                    out.v7Step1FromQwen3 = mode == "translate" ? res.step1 : nil
                    out.v7FromQwen3 = res.finalText
                    out.v7FromQwen3MS = res.ms
                    out.v7FromQwen3OutputTokens = res.outputTokens
                    out.v7FromQwen3GuardWarnings = res.warnings
                    if mode == "dictate", let ref = item.reference, !ref.isEmpty {
                        out.typelessRefGuardWarningsVsQwen3 = productionGuardWarnings(rawASR: qText, output: ref)
                    }
                }
            }
            processed += 1
        } catch {
            out.error = "\(error)"
            failed += 1
        }

        let data = try encoder.encode(out)
        try outHandle.write(contentsOf: data)
        try outHandle.write(contentsOf: Data("\n".utf8))

        if !quiet {
            fputs(
                "[batch-eval] \(idx + 1)/\(items.count) id=\(item.id.prefix(8)) dur=\(String(format: "%.1f", out.audioSeconds))s xasr=\(out.xasrMS ?? -1)ms qwen3=\(out.qwen3MS ?? -1)ms(\(out.qwen3Chunks ?? 0)ch) pX=\(out.v7FromXASRMS ?? -1)ms pQ=\(out.v7FromQwen3MS ?? -1)ms\n",
                stderr
            )
        }
    }

    return DiagnosticReport(
        module: "batch-eval",
        ok: failed == 0,
        summary: "processed=\(processed) skipped=\(skipped) failed=\(failed)",
        details: [
            "manifest": manifestPath,
            "out": outPath,
            "engines": enginesRaw,
            "polish": runPolish ? "true" : "false",
        ],
        metrics: [
            "total": items.count,
            "processed": processed,
            "skipped": skipped,
            "failed": failed,
            "wall_ms": elapsedMS(since: batchStart),
        ]
    )
}
#endif
