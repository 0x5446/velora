import Foundation

/// Fixed inputs of the speculative polish path: the paper's v3.3 prompt, the
/// user-message format the v5.3 model was fine-tuned on, and the model location.
public enum SpeculativePolishAssets {
    /// Paper's final polish prompt, byte-identical to
    /// speculative-dictation/pipeline/prompts/polish_v3.3.txt (md5 checked in tests).
    public static let promptResourceName = "polish_v3.3"
    public static let promptMD5 = "70669430004ba3d100746c804d6388cc"

    /// Directory name of the MLX 4-bit conversion of the paper's v5.3 Qwen3-1.7B.
    public static let modelName = "qwen3-1_7b-v53-mlx-4bit"

    /// Candidate directory names under `Models/`, checked in priority order when
    /// `VELORA_POLISH_MODEL_DIR` is not set. Installing a v6 model under
    /// `Models/polish-mlx` (e.g. symlink) or `Models/qwen3-1_7b-v6-mlx-4bit`
    /// upgrades the app without moving the v5.3 fallback.
    public static let modelDirectoryNames = [
        "polish-mlx",
        "polish-mlx-4b",
        "polish-mlx-1.7b",
        "qwen3-1_7b-v6-mlx-4bit",
        modelName,
    ]

    public enum AssetError: Error, Equatable {
        case promptMissing
    }

    /// The full prompt file, unmodified (the harness sends it as the system message as-is).
    public static func systemPrompt() throws -> String {
        guard let url = Bundle.module.url(forResource: promptResourceName, withExtension: "txt") else {
            throw AssetError.promptMissing
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// User message exactly as in training: the confirmed transcript in a TRANSCRIPT block.
    public static func userMessage(transcript: String) -> String {
        "<TRANSCRIPT>\n\(transcript)\n</TRANSCRIPT>"
    }

    /// Prompt format the installed model was fine-tuned on.
    /// - `v53`: v3.3 system prompt + `<TRANSCRIPT>` block.
    /// - `v6`: one-line system prompt per mode + `<mode>…</mode><lang>…</lang>` tags.
    /// - `v7`: Velora v7 canonical schema (`experiments/v7/eval/SPEC.md`), adding `<app>` and optional `<terms>` on dictate.
    /// - `v72`: Velora v7.2 schema with proactive paragraphing + numbered-list dictate prompt (`velora_format.txt = v7.2`).
    public enum PromptFormat: String, Sendable {
        case v53, v6, v7, v72

        public var isV7Family: Bool { self == .v7 || self == .v72 }
    }

    public static func promptFormat(modelDirectory: URL) -> PromptFormat {
        let marker = modelDirectory.appendingPathComponent("velora_format.txt")
        let value = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value {
        case "v7.2", "v72": return .v72
        case "v7": return .v7
        case "v6": return .v6
        default: return .v53
        }
    }

    /// v6 dictate-mode system prompt (byte-identical to MODE_LINE["dictate"] in experiments/v6/sft_data.py).
    public static let v6DictateSystemPrompt = "Rewrite the dictated speech transcript as clean written text: remove fillers, "
        + "repetitions and false starts, apply the speaker's self-corrections, fix obvious recognition errors, keep the meaning, add nothing."

    /// v6 command-mode system prompt (byte-identical to MODE_LINE["command"] in experiments/v6/sft_data.py).
    public static let v6CommandSystemPrompt = "Apply the spoken instruction to the selected text (or write new text if nothing is selected). "
        + "First line: the delivery tag; then the result."

    /// v6 translate-mode system prompt (byte-identical to MODE_LINE["translate"] in experiments/v6/sft_data.py).
    public static let v6TranslateSystemPrompt = "Translate the text into the target language faithfully and naturally, keeping tone and every detail."

    /// v7 dictate-mode system prompt (byte-identical to `experiments/v7/eval/SPEC.md` §2.1).
    public static let v7DictateSystemPrompt = "Rewrite the dictated speech transcript as clean written text: remove fillers, "
        + "repetitions and false starts, apply the speaker's self-corrections, fix obvious recognition errors "
        + "(using <terms> only when the speech clearly matches), format explicit lists and paragraphs appropriately, "
        + "keep the meaning and tone for <app>, add nothing."

    /// v7.2 dictate-mode system prompt: aligned with proactive topic paragraphing & embedded numbered lists.
    public static let v72DictateSystemPrompt = "Rewrite the dictated speech transcript as clean written text: remove fillers, "
        + "repetitions and false starts, apply the speaker's self-corrections, fix obvious recognition errors "
        + "(using <terms> only when the speech clearly matches), organize distinct topics into paragraphs "
        + "and parallel points into clean numbered lists when helpful, keep the meaning and tone for <app>, add nothing."

    /// v7 command-mode system prompt (byte-identical to `experiments/v7/eval/SPEC.md` §2.1).
    public static let v7CommandSystemPrompt = "Apply the spoken instruction to the selected text (or write new text if nothing is selected). "
        + "First line: <delivery>replace|insert|notify</delivery>; then the result."

    /// v7 translate-mode system prompt (byte-identical to `experiments/v7/eval/SPEC.md` §2.1).
    public static let v7TranslateSystemPrompt = "Translate the text into the target language faithfully and naturally, keeping tone, formatting, and every detail."

    /// Detects script language tag for `<lang>`:
    /// - `ja` when Hiragana/Katakana is present and CJK+Kana makes up >= 30% of units (or Kana >= 15%)
    /// - `ko` when Hangul makes up >= 30% of units
    /// - `zh` when Han characters make up at least 30% of units (each CJK char, each Latin word)
    /// - otherwise `fallbackLanguage` (default `"en"`).
    /// Counting Latin words rather than letters keeps Chinese with English terms ("打开 Xcode 的 build settings") as `zh`.
    public static func languageTag(transcript: String, fallbackLanguage: String = "en") -> String {
        var han = 0, kana = 0, hangul = 0, words = 0, inWord = false
        for scalar in transcript.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) {
                kana += 1; inWord = false
            } else if (0xAC00...0xD7AF).contains(v) {
                hangul += 1; inWord = false
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                han += 1; inWord = false
            } else if CharacterSet.letters.contains(scalar) {
                if !inWord { words += 1; inWord = true }
            } else {
                inWord = false
            }
        }
        let units = han + kana + hangul + words
        guard units > 0 else {
            return fallbackLanguage
        }
        let total = Double(units)
        if kana > 0
            && (Double(kana) / total >= 0.15
                || (Double(kana + han) / total >= 0.3 && Double(kana) / Double(max(1, kana + han)) >= 0.15)) {
            return "ja"
        }
        if Double(hangul) / total >= 0.3 {
            return "ko"
        }
        if Double(han) / total >= 0.3 {
            return "zh"
        }
        return fallbackLanguage
    }

    public static func userMessage(
        transcript: String,
        format: PromptFormat,
        context: PolishContext = PolishContext()
    ) -> String {
        switch format {
        case .v53:
            return userMessage(transcript: transcript)
        case .v6:
            return "<mode>dictate</mode><lang>\(languageTag(transcript: transcript))</lang>\n<transcript>\(transcript)</transcript>"
        case .v7, .v72:
            let lang = languageTag(transcript: transcript)
            let cleanedTerms = context.terms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let header = "<mode>dictate</mode><lang>\(lang)</lang><app>\(context.app.rawValue)</app>\n"
            if cleanedTerms.isEmpty {
                return "\(header)<transcript>\(transcript)</transcript>"
            }
            return "\(header)<terms>\(cleanedTerms.joined(separator: ", "))</terms>\n<transcript>\(transcript)</transcript>"
        }
    }

    /// v6/v7 translate-mode user message (byte-identical to `v7_prompt.py` / `sft_data.py`).
    /// Takes the polished source text from step 1 (two-step translate).
    /// When `format == .v7` and `terms` is non-empty, inserts `<terms>...</terms>\n`;
    /// when `terms` is empty, omits the `<terms>` line completely.
    public static func translateUserMessage(
        text: String,
        sourceLanguage: String,
        targetLanguage: String,
        format: PromptFormat = .v6,
        terms: [String] = []
    ) -> String {
        let normalizedSource = TranslationLanguageResolver.normalizedLanguage(sourceLanguage)
        let source = ["auto", "und", "unknown", ""].contains(normalizedSource)
            ? languageTag(transcript: text)
            : normalizedSource
        let target = TranslationLanguageResolver.normalizedLanguage(targetLanguage)
        let header = "<mode>translate</mode><lang>\(source)</lang><target>\(target)</target>\n"
        if format.isV7Family {
            let cleanedTerms = terms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !cleanedTerms.isEmpty {
                return "\(header)<terms>\(cleanedTerms.joined(separator: ", "))</terms>\n<text>\(text)</text>"
            }
        }
        return "\(header)<text>\(text)</text>"
    }

    /// v6 command-mode user message (byte-identical to `user_msg` in experiments/v6/sft_data.py).
    /// Empty `selection` means drafting / open Q&A; non-empty means acting on the selected span.
    public static func commandUserMessage(
        selection: String,
        instruction: String,
        language: String? = nil
    ) -> String {
        let lang: String
        if let language {
            let normalized = TranslationLanguageResolver.normalizedLanguage(language)
            lang = ["auto", "und", "unknown", ""].contains(normalized)
                ? languageTag(transcript: instruction)
                : normalized
        } else {
            lang = languageTag(transcript: instruction)
        }
        return "<mode>command</mode><lang>\(lang)</lang>\n<selection>\(selection)</selection>\n<instruction>\(instruction)</instruction>"
    }

    /// Locates the polish model directory: `VELORA_POLISH_MODEL_DIR`, else
    /// `<modelsDir>/<name>` across `VeloraModelPaths.modelSearchDirectories`
    /// (prioritizing `VELORA_MODELS_DIR` / `VELORA_SENSEVOICE_ROOT`, then
    /// `~/Library/Application Support/Velora/Models`, then developer fallbacks).
    /// Nil when no complete model exists.
    public static func resolvedModelDirectory(
        profile: SpeculativePolishProfile? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        var candidates: [String] = []
        if let explicit = environment["VELORA_POLISH_MODEL_DIR"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        let names = profile?.preferredDirectoryNames ?? modelDirectoryNames
        for dir in VeloraModelPaths.candidateSubdirectories(names: names, environment: environment) {
            candidates.append(dir.path)
        }

        for path in candidates {
            if isCompleteModelDirectory(path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// True when the profile's dedicated model directory (`polish-mlx-4b` or
    /// `polish-mlx-1.7b`) exists and contains complete weights & tokenizer files
    /// in the active models directory (isolated to explicit env overrides when set).
    public static func isProfileInstalled(
        _ profile: SpeculativePolishProfile,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let modelDirs = VeloraModelPaths.explicitModelDirectories(environment: environment)
            ?? VeloraModelPaths.modelSearchDirectories(environment: environment)
        for modelDir in modelDirs {
            let path = modelDir.appendingPathComponent(profile.dedicatedDirectoryName, isDirectory: true).path
            if isCompleteModelDirectory(path) {
                return true
            }
        }
        return false
    }

    private static func isCompleteModelDirectory(_ path: String) -> Bool {
        let fm = FileManager.default
        let required = ["config.json", "tokenizer.json", "tokenizer_config.json"]
        guard required.allSatisfy({ fm.fileExists(atPath: "\(path)/\($0)") }) else { return false }
        return (try? fm.contentsOfDirectory(atPath: path))?
            .contains { $0.hasSuffix(".safetensors") } ?? false
    }
}

/// User-selectable on-device polish model tier:
/// - `quality`: 4B model (`Models/polish-mlx-4b`), highest accuracy (beats cloud C/S).
/// - `fast`: 1.7B model (`Models/polish-mlx-1.7b`), lowest latency (~490 ms T4).
public enum SpeculativePolishProfile: String, CaseIterable, Identifiable, Sendable, Codable {
    case quality
    case fast

    public var id: String { rawValue }

    public static let defaultsKey = "velora.speculativePolish.modelProfile"

    public var dedicatedDirectoryName: String {
        switch self {
        case .quality: return "polish-mlx-4b"
        case .fast: return "polish-mlx-1.7b"
        }
    }

    public var shortTierLabel: String {
        switch self {
        case .quality: return "4B"
        case .fast: return "1.7B"
        }
    }

    /// Infers the actual loaded tier label (`"4B"` or `"1.7B"`) from the resolved
    /// model directory name so the UI never misreports a fallback 4B model as 1.7B
    /// (and never confuses a `-4bit` quantization suffix with a `4B` parameter size).
    public static func resolvedTierLabel(
        forLoadedModelName name: String?,
        fallbackProfile: SpeculativePolishProfile
    ) -> String {
        guard let lower = name?.lowercased(), !lower.isEmpty else {
            return fallbackProfile.shortTierLabel
        }
        if lower.range(of: #"(^|[^a-z0-9])1[._]7b([^a-z0-9]|$)"#, options: .regularExpression) != nil {
            return "1.7B"
        }
        if lower.range(of: #"(^|[^a-z0-9])4b([^a-z0-9]|$)"#, options: .regularExpression) != nil {
            return "4B"
        }
        return fallbackProfile.shortTierLabel
    }

    public var preferredDirectoryNames: [String] {
        switch self {
        case .quality:
            return ["polish-mlx-4b", "polish-mlx", "qwen3-1_7b-v6-mlx-4bit", SpeculativePolishAssets.modelName]
        case .fast:
            return ["polish-mlx-1.7b", "polish-mlx", "qwen3-1_7b-v6-mlx-4bit", SpeculativePolishAssets.modelName]
        }
    }
}

/// Output cleanup for the polish model: drop a `<think>…</think>` block (the
/// chat template disables thinking, but an empty block may still be echoed)
/// and surrounding whitespace. Nothing else is touched.
public enum PolishOutputCleanup {
    public static func clean(_ text: String) -> String {
        var cleaned = text
        while let open = cleaned.range(of: "<think>"),
              let close = cleaned.range(of: "</think>", range: open.upperBound..<cleaned.endIndex) {
            cleaned.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Per-call measurements of one polish regeneration.
public struct PolishStats: Sendable, Codable, Equatable {
    public var promptTokens: Int
    /// Prompt tokens served from the KV cache (longest common prefix with the previous prompt).
    public var reusedPrefixTokens: Int
    /// Call start to first output token: prompt templating, prefill of the
    /// uncached tail and the first decoding round (MLX evaluates lazily, so
    /// prefill cannot be timed apart from that round).
    public var firstTokenMS: Double
    public var wallMS: Double
    public var outputTokens: Int
    public var draftTokens: Int
    public var acceptedDraftTokens: Int
    public var targetCalls: Int

    public init(
        promptTokens: Int = 0,
        reusedPrefixTokens: Int = 0,
        firstTokenMS: Double = 0,
        wallMS: Double = 0,
        outputTokens: Int = 0,
        draftTokens: Int = 0,
        acceptedDraftTokens: Int = 0,
        targetCalls: Int = 0
    ) {
        self.promptTokens = promptTokens
        self.reusedPrefixTokens = reusedPrefixTokens
        self.firstTokenMS = firstTokenMS
        self.wallMS = wallMS
        self.outputTokens = outputTokens
        self.draftTokens = draftTokens
        self.acceptedDraftTokens = acceptedDraftTokens
        self.targetCalls = targetCalls
    }
}

public struct PolishResult: Sendable, Equatable {
    public var text: String
    /// Output token IDs (no EOS); the next regeneration's draft.
    public var tokens: [Int]
    public var stats: PolishStats

    public init(text: String, tokens: [Int], stats: PolishStats) {
        self.text = text
        self.tokens = tokens
        self.stats = stats
    }
}

/// Canonical v7 `<app>` category (`experiments/v7/eval/SPEC.md` §2.2).
public enum VeloraAppCategory: String, CaseIterable, Identifiable, Sendable, Codable {
    case chat
    case email
    case doc
    case code
    case search
    case general

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chat: return "即时沟通 (Chat)"
        case .email: return "邮件 (Email)"
        case .doc: return "文档与笔记 (Doc)"
        case .code: return "代码与终端 (Code)"
        case .search: return "搜索与启动器 (Search)"
        case .general: return "通用 (General)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .chat: return "Chat"
        case .email: return "Email"
        case .doc: return "Doc"
        case .code: return "Code"
        case .search: return "Search"
        case .general: return "General"
        }
    }

    public var styleDescription: String {
        switch self {
        case .chat: return "自然简洁，保留口语节奏，避免过度书面化"
        case .email: return "礼貌清晰，保留段落层次与收尾措辞"
        case .doc: return "结构分明，支持要点列表与分段排版"
        case .code: return "严格保留代码标识符、CLI 命令、路径与英文术语"
        case .search: return "精简关键词，不把提问当作对话去回答"
        case .general: return "默认平衡风格，忠实还原原意与格式"
        }
    }
}

/// Optional per-utterance context passed to v7 polishers (`<app>` + `<terms>`).
public struct PolishContext: Sendable, Equatable {
    public var app: VeloraAppCategory
    public var terms: [String]

    public init(app: VeloraAppCategory = .general, terms: [String] = []) {
        self.app = app
        self.terms = terms
    }
}

/// Regenerates the polished text for a full transcript, optionally verifying
/// a draft (the previous output's tokens). Implementations serialize calls and
/// stop with `CancellationError` when the calling task is cancelled.
public protocol DraftPolisher: Sendable {
    func polish(transcript: String, draft: [Int]?) async throws -> PolishResult
    func polish(transcript: String, draft: [Int]?, context: PolishContext) async throws -> PolishResult
}

public extension DraftPolisher {
    func polish(transcript: String, draft: [Int]?, context: PolishContext) async throws -> PolishResult {
        try await polish(transcript: transcript, draft: draft)
    }
}

/// How a v6 command-mode response should be delivered to the user:
/// - `replace`: replace the currently selected text in the target app
/// - `insert`: insert drafted/generated text at the cursor
/// - `notify`: present an answer/explanation in a non-destructive card
public enum CommandDelivery: String, Sendable, Codable, Equatable {
    case replace
    case insert
    case notify
}

public struct CommandResult: Sendable, Equatable {
    public var delivery: CommandDelivery
    public var text: String
    public var rawOutput: String
    public var stats: PolishStats

    public init(delivery: CommandDelivery, text: String, rawOutput: String, stats: PolishStats = PolishStats()) {
        self.delivery = delivery
        self.text = text
        self.rawOutput = rawOutput
        self.stats = stats
    }
}

/// Parses v6 command-mode output: first line `<delivery>replace|insert|notify</delivery>`,
/// followed by a newline and the body text. Falls back gracefully if the tag is absent.
public enum CommandOutputParser {
    public static func parse(_ raw: String, selectionIsEmpty: Bool) -> (delivery: CommandDelivery, text: String) {
        let cleaned = PolishOutputCleanup.clean(raw)
        guard !cleaned.isEmpty else {
            return (selectionIsEmpty ? .insert : .replace, "")
        }

        let lines = cleaned.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let firstLine = String(lines[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        if firstLine.hasPrefix("<delivery>"), firstLine.hasSuffix("</delivery>") {
            let start = firstLine.index(firstLine.startIndex, offsetBy: "<delivery>".count)
            let end = firstLine.index(firstLine.endIndex, offsetBy: -"</delivery>".count)
            let tag = String(firstLine[start..<end])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if let delivery = CommandDelivery(rawValue: tag) {
                let body = lines.count > 1
                    ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                return (delivery, body)
            }
        }

        return (selectionIsEmpty ? .insert : .replace, cleaned)
    }
}

/// Step-2 translator for two-step translate mode on a v6 local model.
public protocol LocalV6Translator: Sendable {
    func translate(text: String, sourceLanguage: String, targetLanguage: String) async throws -> PolishResult
}

/// Command-mode runner on a v6 local model.
public protocol LocalV6CommandRunner: Sendable {
    func runCommand(selection: String, instruction: String, language: String?) async throws -> CommandResult
}
