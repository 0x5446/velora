#if os(macOS)
import Foundation
import Velora
import VeloraMLX
import VeloraQwenASR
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
    var qwen3Chunks: Int?
    var qwen3RepetitionGuards: Int?

    var v7FromXASR: String?
    var v7FromXASRMS: Int?
    var v7FromXASRGuardWarnings: [String]?

    var v7FromQwen3: String?
    var v7FromQwen3MS: Int?
    var v7FromQwen3GuardWarnings: [String]?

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
        case qwen3Chunks = "qwen3_chunks"
        case qwen3RepetitionGuards = "qwen3_repetition_guards"
        case v7FromXASR = "v7_from_xasr"
        case v7FromXASRMS = "v7_from_xasr_ms"
        case v7FromXASRGuardWarnings = "v7_from_xasr_guard_warnings"
        case v7FromQwen3 = "v7_from_qwen3"
        case v7FromQwen3MS = "v7_from_qwen3_ms"
        case v7FromQwen3GuardWarnings = "v7_from_qwen3_guard_warnings"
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

    // Resume support: skip IDs already persisted in `--out`.
    var doneIDs = Set<String>()
    if let existingText = try? String(contentsOf: outURL, encoding: .utf8) {
        for line in existingText.split(whereSeparator: \.isNewline) {
            if let data = String(line).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = obj["id"] as? String {
                doneIDs.insert(id)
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
    if runPolish {
        guard let pConfig = MLXDraftPolisher.Configuration.resolvedDefault(environment: env) else {
            throw PipelineError.localModelUnavailable("polish_model_missing")
        }
        let p = MLXDraftPolisher(configuration: pConfig)
        if !quiet {
            fputs("[batch-eval] Prewarming MLX polisher (\(pConfig.modelDirectory.resolvingSymlinksInPath().lastPathComponent), format=\(pConfig.format.rawValue))...\n", stderr)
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

            // 2. Qwen3-ASR (pause-chunked via AudioPauseSegmenter for exact Velora 2.0 parity)
            if let qwenASR {
                let t0 = Date()
                var seg = AudioPauseSegmenter()
                var chunks = seg.accept(waveform)
                if let tail = seg.finish(), !tail.isEmpty {
                    chunks.append(tail)
                }
                if chunks.isEmpty && !waveform.isEmpty {
                    chunks = [waveform]
                }
                var transcript = StreamingTranscript()
                var repGuards = 0
                for chunk in chunks {
                    let res = try await qwenASR.transcribe(samples: chunk, hotwords: hotwords, priority: .interactive)
                    if res.stoppedByRepetition { repGuards += 1 }
                    let cleaned = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        _ = transcript.endpoint(cleaned)
                    }
                }
                _ = transcript.finish("")
                out.qwen3Text = transcript.confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
                out.qwen3MS = elapsedMS(since: t0)
                out.qwen3Chunks = chunks.count
                out.qwen3RepetitionGuards = repGuards
            }

            // 3. v7 MLX polish / two-step translate
            if let polisher {
                let context = PolishContext(app: appCategory, terms: hotwords)

                func runPolishOrTranslate(asrText: String) async throws -> (String, Int, [String]) {
                    guard !asrText.isEmpty else { return ("", 0, []) }
                    let t0 = Date()
                    let polished = try await polisher.polish(transcript: asrText, draft: nil, context: context)
                    let violations = OllamaTextIntelligenceEngine.preservationViolations(
                        source: asrText,
                        output: polished.text
                    )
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
                        return (tr.text, elapsedMS(since: t0), violations)
                    }
                    return (polished.text, elapsedMS(since: t0), violations)
                }

                if let xText = out.xasrText {
                    let (text, ms, warns) = try await runPolishOrTranslate(asrText: xText)
                    out.v7FromXASR = text
                    out.v7FromXASRMS = ms
                    out.v7FromXASRGuardWarnings = warns
                }
                if let qText = out.qwen3Text {
                    let (text, ms, warns) = try await runPolishOrTranslate(asrText: qText)
                    out.v7FromQwen3 = text
                    out.v7FromQwen3MS = ms
                    out.v7FromQwen3GuardWarnings = warns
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
