import Foundation

/// ASR stage of the speculative path: the streaming recognizer already
/// produced the final transcript during recording; this hands it to the
/// pipeline so hotword correction, guards and journaling run unchanged.
public struct StreamedTranscriptASREngine: ASREngine {
    public let id = "xasr"
    public var transcript: String
    public var modelVersion: String

    public init(transcript: String, modelVersion: String = "x-asr-480ms-zh-en") {
        self.transcript = transcript
        self.modelVersion = modelVersion
    }

    public func transcribe(_ request: ASRRequest) async throws -> ASRResult {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw PipelineError.asrUnavailable("no_speech_detected")
        }
        // X-ASR reports no language; the guards key off the dominant script.
        let language = TranslationLanguageResolver.dominantLanguage(in: text, candidates: ["zh", "en"]) ?? "auto"
        return ASRResult(
            text: text,
            language: language,
            confidence: 0.9,
            segments: [],
            engine: id,
            modelVersion: modelVersion
        )
    }
}

/// Compose stage of the speculative path (input mode). The polished text was
/// produced by the rolling regenerations; this applies the post-processing the
/// legacy LLM path applies: rule floor, hard-replace hotwords, language and
/// preservation guards. Any missing or rejected polish ships the rule floor.
public struct SpeculativeComposeEngine: TextIntelligenceEngine {
    /// Output of `RollingComposer.commit`, or nil when it failed / timed out.
    public var polishedText: String?
    /// Reason code recorded when `polishedText` is nil.
    public var unavailableReason: String
    public var engineName: String
    public var ruleEngine: RuleBasedTextIntelligenceEngine

    public init(
        polishedText: String?,
        unavailableReason: String = "unavailable",
        engineName: String = "mlx:\(SpeculativePolishAssets.modelName)",
        ruleEngine: RuleBasedTextIntelligenceEngine = RuleBasedTextIntelligenceEngine()
    ) {
        self.polishedText = polishedText
        self.unavailableReason = unavailableReason
        self.engineName = engineName
        self.ruleEngine = ruleEngine
    }

    public func compose(_ request: ComposeRequest) async throws -> ComposeResult {
        var baseline = try await ruleEngine.compose(request)
        guard request.mode == .input || request.mode == .translate else {
            baseline.warnings.append("speculative_polish_unsupported_mode")
            return baseline
        }
        let raw = PolishOutputCleanup.clean(polishedText ?? "")
        guard !raw.isEmpty else {
            baseline.warnings.append("speculative_polish_fallback:\(polishedText == nil ? unavailableReason : "empty_output")")
            return baseline
        }

        // Hard-replace dictionary terms are deterministic; the model saw the
        // raw transcript, so apply them to its output as well.
        let polished = HotwordCorrector.correct(text: raw, hotwords: request.glossary).correctedText
        let source = VeloraTextComposer.strippedFillers(request.text, sourceLanguage: request.sourceLanguage)
        var violations: [String] = []

        let normalizedSource = TranslationLanguageResolver.normalizedLanguage(request.sourceLanguage)
        if TranslationLanguageResolver.canDetect(normalizedSource),
           TranslationLanguageResolver.dominantLanguage(in: request.text, candidates: [normalizedSource]) == normalizedSource,
           TranslationLanguageResolver.dominantLanguage(in: polished, candidates: [normalizedSource]) == nil {
            violations.append("language_mismatch")
        }
        let audit = OllamaTextIntelligenceEngine.auditPreservation(
            source: source,
            output: polished,
            glossary: request.glossary
        )
        violations += audit.blockingViolations
        guard violations.isEmpty else {
            baseline.warnings += violations.map { "compose_polished_guard:\($0)" }
            return baseline
        }

        var advisory = audit.advisoryWarnings.map { "compose_polished_warning:\($0)" }
        if audit.exemptedLiteralCount > 0 {
            advisory.append("literal_exempted_by_repair:\(audit.exemptedLiteralCount)")
        }

        return ComposeResult(
            polishedText: polished,
            edits: polished == request.text ? [] : [
                TextEdit(from: request.text, to: polished, reason: "llm_compose", confidence: 0.86),
            ],
            glossaryHits: VeloraTextComposer.glossaryHits(in: [polished], glossary: request.glossary),
            warnings: advisory,
            confidence: 0.86,
            reviewRequired: false,
            engine: engineName
        )
    }
}
