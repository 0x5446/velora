#if os(macOS)
import Foundation
import Hub
import MLX
import MLXLMCommon
import MLXNN
import Tokenizers
import Velora

// MARK: - Configuration

public struct Qwen3ASRTextConfig: Codable, Sendable {
    public let modelType: String
    public let vocabSize: Int
    public let hiddenSize: Int
    public let intermediateSize: Int
    public let numHiddenLayers: Int
    public let numAttentionHeads: Int
    public let numKeyValueHeads: Int
    public let headDim: Int
    public let maxPositionEmbeddings: Int
    public let rmsNormEps: Float
    public let tieWordEmbeddings: Bool
    public let ropeTheta: Float
    public let ropeScaling: [String: StringOrNumber]?

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case vocabSize = "vocab_size"
        case hiddenSize = "hidden_size"
        case intermediateSize = "intermediate_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case numKeyValueHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case maxPositionEmbeddings = "max_position_embeddings"
        case rmsNormEps = "rms_norm_eps"
        case tieWordEmbeddings = "tie_word_embeddings"
        case ropeTheta = "rope_theta"
        case ropeScaling = "rope_scaling"
    }

    public init(from decoder: any Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen3"
        self.vocabSize = try c.decodeIfPresent(Int.self, forKey: .vocabSize) ?? 151_936
        self.hiddenSize = try c.decodeIfPresent(Int.self, forKey: .hiddenSize) ?? 2048
        self.intermediateSize = try c.decodeIfPresent(Int.self, forKey: .intermediateSize) ?? 6144
        self.numHiddenLayers = try c.decodeIfPresent(Int.self, forKey: .numHiddenLayers) ?? 28
        self.numAttentionHeads = try c.decodeIfPresent(Int.self, forKey: .numAttentionHeads) ?? 16
        self.numKeyValueHeads = try c.decodeIfPresent(Int.self, forKey: .numKeyValueHeads) ?? 8
        self.headDim = try c.decodeIfPresent(Int.self, forKey: .headDim) ?? 128
        self.maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? 65536
        self.rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 1e-6
        self.tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? true
        self.ropeTheta = try c.decodeIfPresent(Float.self, forKey: .ropeTheta) ?? 1_000_000.0
        self.ropeScaling = try c.decodeIfPresent([String: StringOrNumber].self, forKey: .ropeScaling)
    }
}

public struct Qwen3ASRConfiguration: Decodable, Sendable {
    public let modelType: String
    public let audioConfig: Qwen3ASRAudioEncoderConfig
    public let textConfig: Qwen3ASRTextConfig
    public let audioTokenId: Int
    public let audioStartTokenId: Int
    public let audioEndTokenId: Int
    public let supportLanguages: [String]
    public let quantization: BaseConfiguration.Quantization?
    public let perLayerQuantization: BaseConfiguration.PerLayerQuantization?

    private struct ThinkerConfig: Decodable {
        let audioConfig: Qwen3ASRAudioEncoderConfig?
        let textConfig: Qwen3ASRTextConfig?
        let audioTokenId: Int?
        let audioStartTokenId: Int?
        let audioEndTokenId: Int?

        enum CodingKeys: String, CodingKey {
            case audioConfig = "audio_config"
            case textConfig = "text_config"
            case audioTokenId = "audio_token_id"
            case audioStartTokenId = "audio_start_token_id"
            case audioEndTokenId = "audio_end_token_id"
        }
    }

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case thinkerConfig = "thinker_config"
        case audioConfig = "audio_config"
        case textConfig = "text_config"
        case audioTokenId = "audio_token_id"
        case audioStartTokenId = "audio_start_token_id"
        case audioEndTokenId = "audio_end_token_id"
        case supportLanguages = "support_languages"
        case quantizationConfig = "quantization_config"
    }

    public init(from decoder: any Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let thinker = try c.decodeIfPresent(ThinkerConfig.self, forKey: .thinkerConfig)

        self.modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen3_asr"
        let topAudioConfig = try c.decodeIfPresent(Qwen3ASRAudioEncoderConfig.self, forKey: .audioConfig)
        if let ac = thinker?.audioConfig ?? topAudioConfig {
            self.audioConfig = ac
        } else {
            self.audioConfig = Qwen3ASRAudioEncoderConfig()
        }
        let topTextConfig = try c.decodeIfPresent(Qwen3ASRTextConfig.self, forKey: .textConfig)
        if let tc = thinker?.textConfig ?? topTextConfig {
            self.textConfig = tc
        } else {
            self.textConfig = try JSONDecoder().decode(Qwen3ASRTextConfig.self, from: Data("{}".utf8))
        }

        let topAudioTokenId = try c.decodeIfPresent(Int.self, forKey: .audioTokenId)
        let topAudioStartTokenId = try c.decodeIfPresent(Int.self, forKey: .audioStartTokenId)
        let topAudioEndTokenId = try c.decodeIfPresent(Int.self, forKey: .audioEndTokenId)
        self.audioTokenId = thinker?.audioTokenId ?? topAudioTokenId ?? 151_676
        self.audioStartTokenId = thinker?.audioStartTokenId ?? topAudioStartTokenId ?? 151_669
        self.audioEndTokenId = thinker?.audioEndTokenId ?? topAudioEndTokenId ?? 151_670
        self.supportLanguages = try c.decodeIfPresent([String].self, forKey: .supportLanguages) ?? []

        // BaseConfiguration handles per-layer `quantization` overrides cleanly.
        let baseConfig = try? BaseConfiguration(from: decoder)
        let quantFallback = try c.decodeIfPresent(BaseConfiguration.Quantization.self, forKey: .quantizationConfig)
        self.quantization = baseConfig?.perLayerQuantization?.quantization ?? quantFallback
        self.perLayerQuantization = baseConfig?.perLayerQuantization
            ?? quantFallback.map { BaseConfiguration.PerLayerQuantization(quantization: $0, perLayerQuantization: [:]) }
    }
}

// MARK: - Text Decoder (Qwen3 architecture with inputsEmbeds support)

final class Qwen3ASRTextAttention: Module {
    let config: Qwen3ASRTextConfig
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    let rope: RoPELayer

    init(_ config: Qwen3ASRTextConfig) {
        self.config = config
        let dim = config.hiddenSize
        let heads = config.numAttentionHeads
        let kvHeads = config.numKeyValueHeads
        let headDim = config.headDim
        self.scale = pow(Float(headDim), -0.5)

        self._qProj.wrappedValue = Linear(dim, heads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(dim, kvHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(dim, kvHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(heads * headDim, dim, bias: false)

        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)

        self.rope = initializeRope(
            dims: headDim,
            base: config.ropeTheta,
            traditional: false,
            scalingConfig: config.ropeScaling,
            maxPositionEmbeddings: config.maxPositionEmbeddings
        )
        super.init()
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: KVCache?
    ) -> MLXArray {
        let (b, l) = (hiddenStates.dim(0), hiddenStates.dim(1))

        var queries = qProj(hiddenStates)
        var keys = kProj(hiddenStates)
        var values = vProj(hiddenStates)

        queries = qNorm(queries.reshaped(b, l, config.numAttentionHeads, config.headDim))
            .transposed(0, 2, 1, 3)
        keys = kNorm(keys.reshaped(b, l, config.numKeyValueHeads, config.headDim))
            .transposed(0, 2, 1, 3)
        values = values.reshaped(b, l, config.numKeyValueHeads, config.headDim)
            .transposed(0, 2, 1, 3)

        let offset = cache?.ropeOffset
        queries = applyRotaryPosition(rope, to: queries, offset: offset)
        keys = applyRotaryPosition(rope, to: keys, offset: offset)

        let output = attentionWithCacheUpdate(
            queries: queries,
            keys: keys,
            values: values,
            cache: cache,
            scale: scale,
            mask: mask
        )
        .transposed(0, 2, 1, 3)
        .reshaped(b, l, -1)

        return oProj(output)
    }
}

final class Qwen3ASRTextMLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(dimensions: Int, hiddenDimensions: Int) {
        self._gateProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        self._upProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        self._downProj.wrappedValue = Linear(hiddenDimensions, dimensions, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

final class Qwen3ASRTextDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3ASRTextAttention
    @ModuleInfo(key: "mlp") var mlp: Qwen3ASRTextMLP
    @ModuleInfo(key: "input_layernorm") var inputLayerNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayerNorm: RMSNorm

    init(_ config: Qwen3ASRTextConfig) {
        self._selfAttn.wrappedValue = Qwen3ASRTextAttention(config)
        self._mlp.wrappedValue = Qwen3ASRTextMLP(
            dimensions: config.hiddenSize,
            hiddenDimensions: config.intermediateSize
        )
        self._inputLayerNorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        self._postAttentionLayerNorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        super.init()
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: KVCache?
    ) -> MLXArray {
        var r = selfAttn(inputLayerNorm(hiddenStates), mask: mask, cache: cache)
        let h = hiddenStates + r
        r = mlp(postAttentionLayerNorm(h))
        return h + r
    }
}

public final class Qwen3ASRTextModel: Module {
    public let config: Qwen3ASRTextConfig

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [Qwen3ASRTextDecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    public init(_ config: Qwen3ASRTextConfig) {
        self.config = config
        self._embedTokens.wrappedValue = Embedding(
            embeddingCount: config.vocabSize,
            dimensions: config.hiddenSize
        )
        self._layers.wrappedValue = (0 ..< config.numHiddenLayers).map { _ in
            Qwen3ASRTextDecoderLayer(config)
        }
        self._norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        super.init()
    }

    public func callAsFunction(
        inputIds: MLXArray? = nil,
        inputsEmbeds: MLXArray? = nil,
        cache: [KVCache]? = nil
    ) -> MLXArray {
        var h: MLXArray
        if let inputsEmbeds {
            h = inputsEmbeds
        } else if let inputIds {
            h = embedTokens(inputIds)
        } else {
            fatalError("Qwen3ASRTextModel requires either inputIds or inputsEmbeds")
        }

        let mask = createAttentionMask(h: h, cache: cache?.first)
        for (i, layer) in layers.enumerated() {
            h = layer(h, mask: mask, cache: cache?[i])
        }
        return norm(h)
    }
}

// MARK: - Transcription Output

public struct Qwen3ASRResult: Sendable {
    public let language: String?
    public let text: String
    public let rawText: String
    public let generatedTokens: [Int]
    public let promptTokens: Int
    public let audioTokens: Int
    public let melFrames: Int
    public let melMS: Double
    public let encodeMS: Double
    public let prefillMS: Double
    public let decodeMS: Double
    public let totalMS: Double
    public let audioSeconds: Double
    public let effectiveMaxTokens: Int
    public let stoppedByRepetition: Bool
    public let isNoSpeech: Bool
    public let gateWaitMS: Int

    public init(
        language: String?,
        text: String,
        rawText: String,
        generatedTokens: [Int],
        promptTokens: Int,
        audioTokens: Int,
        melFrames: Int,
        melMS: Double,
        encodeMS: Double,
        prefillMS: Double,
        decodeMS: Double,
        totalMS: Double,
        audioSeconds: Double = 0,
        effectiveMaxTokens: Int = 0,
        stoppedByRepetition: Bool = false,
        isNoSpeech: Bool = false,
        gateWaitMS: Int = 0
    ) {
        self.language = language
        self.text = text
        self.rawText = rawText
        self.generatedTokens = generatedTokens
        self.promptTokens = promptTokens
        self.audioTokens = audioTokens
        self.melFrames = melFrames
        self.melMS = melMS
        self.encodeMS = encodeMS
        self.prefillMS = prefillMS
        self.decodeMS = decodeMS
        self.totalMS = totalMS
        self.audioSeconds = audioSeconds
        self.effectiveMaxTokens = effectiveMaxTokens
        self.stoppedByRepetition = stoppedByRepetition
        self.isNoSpeech = isNoSpeech
        self.gateWaitMS = gateWaitMS
    }

    public func withGateWaitMS(_ waitMS: Int) -> Qwen3ASRResult {
        Qwen3ASRResult(
            language: language,
            text: text,
            rawText: rawText,
            generatedTokens: generatedTokens,
            promptTokens: promptTokens,
            audioTokens: audioTokens,
            melFrames: melFrames,
            melMS: melMS,
            encodeMS: encodeMS,
            prefillMS: prefillMS,
            decodeMS: decodeMS,
            totalMS: totalMS,
            audioSeconds: audioSeconds,
            effectiveMaxTokens: effectiveMaxTokens,
            stoppedByRepetition: stoppedByRepetition,
            isNoSpeech: isNoSpeech,
            gateWaitMS: waitMS
        )
    }
}

public enum Qwen3ASRError: LocalizedError {
    case missingConfig(URL)
    case emptyAudio
    case audioTokenMismatch(expected: Int, actual: Int)
    case missingRequiredToken(String)

    public var errorDescription: String? {
        switch self {
        case .missingConfig(let url):
            "Missing config.json at \(url.path)"
        case .emptyAudio:
            "Audio input contains too few samples to extract mel features."
        case .audioTokenMismatch(let expected, let actual):
            "Audio token mismatch: prompt has \(expected) <|audio_pad|> tokens, encoder produced \(actual)."
        case .missingRequiredToken(let token):
            "Tokenizer is missing required special token: \(token)"
        }
    }
}

// MARK: - Qwen3ASRModel

public final class Qwen3ASRModel: Module, BaseLanguageModel, @unchecked Sendable {
    public let config: Qwen3ASRConfiguration
    public let melExtractor: WhisperMelExtractor
    public let tokenizer: any Tokenizers.Tokenizer

    @ModuleInfo(key: "audio_tower") public var audioTower: Qwen3ASRAudioEncoder
    @ModuleInfo(key: "model") public var model: Qwen3ASRTextModel
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    private let eosTokenIds: Set<Int>
    private let imStartId: Int
    private let imEndId: Int
    private let audioStartId: Int
    private let audioEndId: Int
    private let audioPadId: Int

    public init(config: Qwen3ASRConfiguration, tokenizer: any Tokenizers.Tokenizer) throws {
        self.config = config
        self.tokenizer = tokenizer
        self.melExtractor = WhisperMelExtractor(
            sampleRate: 16_000,
            nFFT: 400,
            hopLength: 160,
            nMels: config.audioConfig.numMelBins
        )

        self._audioTower.wrappedValue = Qwen3ASRAudioEncoder(config.audioConfig)
        self._model.wrappedValue = Qwen3ASRTextModel(config.textConfig)
        if !config.textConfig.tieWordEmbeddings {
            self._lmHead.wrappedValue = Linear(
                config.textConfig.hiddenSize,
                config.textConfig.vocabSize,
                bias: false
            )
        }

        var eos = Set<Int>()
        if let e = tokenizer.eosTokenId { eos.insert(e) }
        for tok in ["<|im_end|>", "<|endoftext|>"] {
            if let id = tokenizer.convertTokenToId(tok) { eos.insert(id) }
        }
        if eos.isEmpty {
            eos = [151_645, 151_643]
        }
        self.eosTokenIds = eos

        guard let imStart = tokenizer.convertTokenToId("<|im_start|>"),
              let imEnd = tokenizer.convertTokenToId("<|im_end|>")
        else {
            throw Qwen3ASRError.missingRequiredToken("<|im_start|>/<|im_end|>")
        }
        self.imStartId = imStart
        self.imEndId = imEnd
        self.audioStartId = tokenizer.convertTokenToId("<|audio_start|>") ?? config.audioStartTokenId
        self.audioEndId = tokenizer.convertTokenToId("<|audio_end|>") ?? config.audioEndTokenId
        self.audioPadId = tokenizer.convertTokenToId("<|audio_pad|>") ?? config.audioTokenId

        super.init()
    }

    /// Loads `Qwen3ASRModel` from a local model snapshot directory (8-bit or 4-bit quantized or fp16/bf16).
    public static func load(from directory: URL) async throws -> Qwen3ASRModel {
        let configURL = directory.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw Qwen3ASRError.missingConfig(configURL)
        }
        let configData = try Data(contentsOf: configURL)
        let config = try JSONDecoder().decode(Qwen3ASRConfiguration.self, from: configData)
        let tokenizer = try await loadTokenizer(from: directory)
        let model = try Qwen3ASRModel(config: config, tokenizer: tokenizer)

        try await loadWeights(
            modelDirectory: directory,
            model: model,
            quantization: config.quantization,
            perLayerQuantization: config.perLayerQuantization
        )
        return model
    }

    /// Loads tokenizer from `tokenizer.json` if present, or synthesizes a Qwen2 BPE `Config`
    /// in-memory from `tokenizer_config.json`, `vocab.json`, and `merges.txt` (as shipped by
    /// `Qwen/Qwen3-ASR-*` and `mlx-community/Qwen3-ASR-*`).
    private static func loadTokenizer(from directory: URL) async throws -> any Tokenizers.Tokenizer {
        let tokenizerJSONURL = directory.appendingPathComponent("tokenizer.json")
        if FileManager.default.fileExists(atPath: tokenizerJSONURL.path) {
            return try await AutoTokenizer.from(modelFolder: directory)
        }

        let tokenizerConfigURL = directory.appendingPathComponent("tokenizer_config.json")
        let vocabURL = directory.appendingPathComponent("vocab.json")
        let mergesURL = directory.appendingPathComponent("merges.txt")

        let tokConfigData = try Data(contentsOf: tokenizerConfigURL)
        let tokenizerConfig = try JSONDecoder().decode(Config.self, from: tokConfigData)

        let vocabData = try Data(contentsOf: vocabURL)
        let vocabConfig = try JSONDecoder().decode(Config.self, from: vocabData)

        let mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        var mergesConfigs: [Config] = []
        mergesConfigs.reserveCapacity(160_000)
        mergesText.enumerateLines { line, _ in
            if line.isEmpty || line.hasPrefix("#version:") { return }
            mergesConfigs.append(Config(line))
        }

        // Convert `added_tokens_decoder` map from tokenizer_config.json into `added_tokens` array.
        var addedTokenEntries: [(Int, Config)] = []
        if let addedDict = tokenizerConfig["added_tokens_decoder"].dictionary() {
            addedTokenEntries.reserveCapacity(addedDict.count)
            for (idKey, entry) in addedDict {
                guard let id = Int(idKey.string) else { continue }
                let entryDict: [String: Config] = [
                    "id": Config(id),
                    "content": entry["content"],
                    "single_word": Config(entry["single_word"].boolean(or: false)),
                    "lstrip": Config(entry["lstrip"].boolean(or: false)),
                    "rstrip": Config(entry["rstrip"].boolean(or: false)),
                    "normalized": Config(entry["normalized"].boolean(or: false)),
                    "special": Config(entry["special"].boolean(or: false)),
                ]
                addedTokenEntries.append((id, Config(entryDict)))
            }
            addedTokenEntries.sort { $0.0 < $1.0 }
        }
        let addedTokensConfig = Config(addedTokenEntries.map(\.1))

        let qwen2Regex =
            #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#

        let byteLevelConfig = Config([
            "type": Config("ByteLevel"),
            "add_prefix_space": Config(false),
            "trim_offsets": Config(false),
            "use_regex": Config(false),
        ])

        let preTokenizerConfig = Config([
            "type": Config("Sequence"),
            "pretokenizers": Config([
                Config([
                    "type": Config("Split"),
                    "pattern": Config(["Regex": Config(qwen2Regex)]),
                    "behavior": Config("Isolated"),
                    "invert": Config(false),
                ]),
                byteLevelConfig,
            ]),
        ])

        let modelConfig = Config([
            "type": Config("BPE"),
            "fuse_unk": Config(false),
            "byte_fallback": Config(false),
            "ignore_merges": Config(false),
            "vocab": vocabConfig,
            "merges": Config(mergesConfigs),
        ])

        let tokenizerData = Config([
            "version": Config("1.0"),
            "normalizer": Config(["type": Config("NFC")]),
            "pre_tokenizer": preTokenizerConfig,
            "post_processor": byteLevelConfig,
            "decoder": byteLevelConfig,
            "added_tokens": addedTokensConfig,
            "model": modelConfig,
        ])

        return try AutoTokenizer.from(
            tokenizerConfig: tokenizerConfig,
            tokenizerData: tokenizerData
        )
    }

    public func sanitize(weights: [String: MLXArray], metadata: [String: String]) throws -> [String: MLXArray] {
        let isFormatted = metadata["format"] == "mlx" || !weights.keys.contains { $0.hasPrefix("thinker.") }
        var sanitized: [String: MLXArray] = [:]
        sanitized.reserveCapacity(weights.count)

        for (rawKey, rawValue) in weights {
            var key = rawKey
            if key.hasPrefix("thinker.") {
                key.removeFirst("thinker.".count)
            }
            if config.textConfig.tieWordEmbeddings && key.split(separator: ".").contains("lm_head") {
                continue
            }
            var value = rawValue
            if !isFormatted && key.contains("conv2d") && key.contains("weight") && value.ndim == 4 {
                value = value.transposed(0, 2, 3, 1)
            }
            sanitized[key] = value
        }
        return sanitized
    }

    // MARK: - Audio & Prompt Building

    public func getAudioFeatures(_ inputFeatures: MLXArray, featureAttentionMask: MLXArray? = nil) -> MLXArray {
        audioTower(inputFeatures, featureAttentionMask: featureAttentionMask)
    }

    /// Builds exact prompt token IDs matching Python `Qwen3ASRModel._build_prompt`:
    /// `<|im_start|>system\n{systemPrompt}<|im_end|>\n<|im_start|>user\n<|audio_start|>{<|audio_pad|> * N}<|audio_end|><|im_end|>\n<|im_start|>assistant\n{prefix}`
    public func buildPromptTokenIds(
        numAudioTokens: Int,
        language: String? = nil,
        systemPrompt: String? = nil
    ) -> [Int] {
        let sysContent = systemPrompt ?? ""
        let prefixTokens = tokenizer.encode(
            text: "<|im_start|>system\n\(sysContent)<|im_end|>\n<|im_start|>user\n<|audio_start|>",
            addSpecialTokens: false
        )
        let normalizedLang = Self.normalizeLanguage(language, supported: config.supportLanguages)
        let assistantPrefix = normalizedLang.map { "language \($0)<asr_text>" } ?? ""
        let suffixTokens = tokenizer.encode(
            text: "<|audio_end|><|im_end|>\n<|im_start|>assistant\n\(assistantPrefix)",
            addSpecialTokens: false
        )

        var ids: [Int] = []
        ids.reserveCapacity(prefixTokens.count + numAudioTokens + suffixTokens.count)
        ids.append(contentsOf: prefixTokens)
        ids.append(contentsOf: repeatElement(audioPadId, count: numAudioTokens))
        ids.append(contentsOf: suffixTokens)
        return ids
    }

    /// Builds `[1, L, H]` input embeddings by embedding prompt tokens and splicing `audioFeatures`
    /// into the `<|audio_pad|>` positions.
    public func buildInputsEmbeds(inputIds: MLXArray, audioFeatures: MLXArray) throws -> MLXArray {
        let ids2D = inputIds.ndim == 1 ? inputIds.expandedDimensions(axis: 0) : inputIds
        let textEmbeds = model.embedTokens(ids2D)
        let features = audioFeatures.asType(textEmbeds.dtype)

        let idList = ids2D[0].asArray(Int32.self)
        let padId32 = Int32(audioPadId)
        var audioPositions: [Int] = []
        audioPositions.reserveCapacity(features.dim(0))
        for (idx, tok) in idList.enumerated() where tok == padId32 {
            audioPositions.append(idx)
        }

        guard audioPositions.count == features.dim(0) else {
            throw Qwen3ASRError.audioTokenMismatch(
                expected: audioPositions.count,
                actual: features.dim(0)
            )
        }
        guard !audioPositions.isEmpty else {
            return textEmbeds
        }

        // Fast contiguous splice when <|audio_pad|> occupies a single contiguous span (standard prompt).
        let first = audioPositions[0]
        let last = audioPositions[audioPositions.count - 1]
        if last - first + 1 == audioPositions.count {
            var parts: [MLXArray] = []
            if first > 0 {
                parts.append(textEmbeds[0..., ..<first, 0...])
            }
            parts.append(features.expandedDimensions(axis: 0))
            if last + 1 < idList.count {
                parts.append(textEmbeds[0..., (last + 1)..., 0...])
            }
            return concatenated(parts, axis: 1)
        }

        // General scatter fallback for non-contiguous <|audio_pad|> tokens.
        let flat = textEmbeds.reshaped(-1, textEmbeds.dim(-1))
        flat[MLXArray(audioPositions.map(Int32.init)), 0...] = features
        return flat.reshaped(textEmbeds.shape)
    }

    private func projectLastLogits(_ hiddenStates: MLXArray) -> MLXArray {
        let last = hiddenStates.dim(1) > 1
            ? hiddenStates[0..., (hiddenStates.dim(1) - 1)..., 0...]
            : hiddenStates
        if let lmHead {
            return lmHead(last)
        }
        return model.embedTokens.asLinear(last)
    }

    // MARK: - Transcription (Single & Chunked)

    /// Transcribes a 16 kHz mono float32 waveform using greedy decoding (`temperature = 0`).
    /// Mirrors `mlx_audio` `Qwen3ASRModel` (`_preprocess_audio` + `stream_generate` + `extract_language`),
    /// padding short audio (< 1.0 s) to 1.0 s to match `split_audio_into_chunks`.
    public func transcribe(
        waveform: [Float],
        hotwords: [String]? = nil,
        systemPrompt: String? = nil,
        language: String? = nil,
        maxTokens: Int = 8192,
        prefillStepSize: Int = 2048
    ) throws -> Qwen3ASRResult {
        let tStart = DispatchTime.now().uptimeNanoseconds

        var samples = waveform
        let audioSeconds = Double(waveform.count) / 16_000.0
        // Match split_audio_into_chunks(min_chunk_duration=1.0) padding for sub-1s clips.
        if samples.count < 16_000 {
            samples.append(contentsOf: repeatElement(Float(0.0), count: 16_000 - samples.count))
        }
        let tokenLimit = ASRDecodeGuard.effectiveMaxTokens(
            audioSampleCount: samples.count,
            sampleRate: 16_000,
            configuredMaxTokens: maxTokens
        )

        let effectiveSystemPrompt = Self.buildHotwordSystemPrompt(
            base: systemPrompt,
            hotwords: hotwords
        )

        // 1. Mel extraction
        let tMel0 = DispatchTime.now().uptimeNanoseconds
        let inputFeatures = melExtractor.extractMelFeatures(waveform: samples)
        let nFrames = inputFeatures.dim(-1)
        guard nFrames > 0 else { throw Qwen3ASRError.emptyAudio }
        let nAudioTokens = qwen3ASREncoderOutputLength(melFrameCount: nFrames)
        let melMS = Double(DispatchTime.now().uptimeNanoseconds - tMel0) / 1e6

        // 2. Audio encoding
        let tEnc0 = DispatchTime.now().uptimeNanoseconds
        let audioFeatures = getAudioFeatures(inputFeatures)
        eval(audioFeatures)
        let encodeMS = Double(DispatchTime.now().uptimeNanoseconds - tEnc0) / 1e6

        // 3. Prompt tokens + embedding splice
        let promptIds = buildPromptTokenIds(
            numAudioTokens: nAudioTokens,
            language: language,
            systemPrompt: effectiveSystemPrompt
        )
        let promptIdsArray = MLXArray(promptIds.map(Int32.init)).expandedDimensions(axis: 0)
        let inputsEmbeds = try buildInputsEmbeds(inputIds: promptIdsArray, audioFeatures: audioFeatures)

        // 4. Prefill (single-shot when <= prefillStepSize, chunked otherwise)
        let tPrefill0 = DispatchTime.now().uptimeNanoseconds
        let cache = (0 ..< config.textConfig.numHiddenLayers).map { _ in KVCacheSimple() }
        let totalLen = inputsEmbeds.dim(1)
        var processed = 0
        while totalLen - processed > prefillStepSize {
            let chunk = inputsEmbeds[0..., processed ..< (processed + prefillStepSize), 0...]
            _ = model(inputsEmbeds: chunk, cache: cache)
            eval(cache)
            processed += prefillStepSize
        }

        let finalChunk = inputsEmbeds[0..., processed ..< totalLen, 0...]
        let firstHidden = model(inputsEmbeds: finalChunk, cache: cache)
        let firstLogits = projectLastLogits(firstHidden)[0, -1, 0...]
        var currentTokenArr = argMax(firstLogits, axis: -1)
        eval(currentTokenArr)
        let prefillMS = Double(DispatchTime.now().uptimeNanoseconds - tPrefill0) / 1e6

        // 5. Greedy autoregressive decode loop with asyncEval overlap + repetition guard
        let tDecode0 = DispatchTime.now().uptimeNanoseconds
        var generatedTokens: [Int] = []
        var stoppedByRepetition = false
        var step = 0
        while step < tokenLimit {
            let nextEmbed = model.embedTokens(currentTokenArr.reshaped(1, 1))
            let nextHidden = model(inputsEmbeds: nextEmbed, cache: cache)
            let nextLogits = projectLastLogits(nextHidden)[0, -1, 0...]
            let nextTokenArr = argMax(nextLogits, axis: -1)
            asyncEval(nextTokenArr)

            let tokenId = Int(currentTokenArr.item(Int32.self))
            if eosTokenIds.contains(tokenId) {
                break
            }
            generatedTokens.append(tokenId)
            if let trimCount = ASRDecodeGuard.repetitionTrimCount(in: generatedTokens) {
                if trimCount > 0 && trimCount <= generatedTokens.count {
                    generatedTokens.removeLast(trimCount)
                }
                stoppedByRepetition = true
                break
            }
            currentTokenArr = nextTokenArr
            step += 1
        }
        let decodeMS = Double(DispatchTime.now().uptimeNanoseconds - tDecode0) / 1e6
        let totalMS = Double(DispatchTime.now().uptimeNanoseconds - tStart) / 1e6

        let rawText = tokenizer.decode(tokens: generatedTokens, skipSpecialTokens: true)
        let detectedLang: String?
        let isNoSpeech: Bool
        let text: String
        if let fixedLang = Self.normalizeLanguage(language, supported: config.supportLanguages) {
            detectedLang = fixedLang
            isNoSpeech = false
            text = rawText
        } else {
            let parsed = extractLanguageDetail(from: rawText)
            detectedLang = parsed.language
            isNoSpeech = parsed.isNoSpeech
            // When Qwen3-ASR explicitly predicts `language None`, discard any trailing
            // hallucinated tokens deterministically rather than letting them reach compose.
            text = parsed.isNoSpeech ? "" : parsed.transcript
        }

        return Qwen3ASRResult(
            language: detectedLang,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            rawText: rawText,
            generatedTokens: generatedTokens,
            promptTokens: promptIds.count,
            audioTokens: nAudioTokens,
            melFrames: nFrames,
            melMS: melMS,
            encodeMS: encodeMS,
            prefillMS: prefillMS,
            decodeMS: decodeMS,
            totalMS: totalMS,
            audioSeconds: audioSeconds,
            effectiveMaxTokens: tokenLimit,
            stoppedByRepetition: stoppedByRepetition,
            isNoSpeech: isNoSpeech,
            gateWaitMS: 0
        )
    }

    /// Convenience wrapper loading an audio file and transcribing it.
    public func transcribe(
        audioURL: URL,
        hotwords: [String]? = nil,
        systemPrompt: String? = nil,
        language: String? = nil,
        maxTokens: Int = 8192
    ) async throws -> Qwen3ASRResult {
        let waveform = try await WhisperMelExtractor.loadAudio16kMono(url: audioURL)
        return try transcribe(
            waveform: waveform,
            hotwords: hotwords,
            systemPrompt: systemPrompt,
            language: language,
            maxTokens: maxTokens
        )
    }

    // MARK: - Language & Hotword Helpers

    /// Parses `language X<asr_text>transcript` output produced by Qwen3-ASR,
    /// tolerating leading whitespace/newlines before `language `.
    public func extractLanguage(from text: String) -> (language: String?, transcript: String) {
        let parsed = extractLanguageDetail(from: text)
        return (parsed.language, parsed.transcript)
    }

    public func extractLanguageDetail(from text: String) -> (language: String?, isNoSpeech: Bool, transcript: String) {
        let parsed = ASRDecodeGuard.parseLanguageHeader(from: text)
        guard let rawLang = parsed.rawLanguage else {
            return (nil, parsed.isNoSpeech, parsed.transcript)
        }
        return (Self.normalizeLanguage(rawLang, supported: config.supportLanguages), parsed.isNoSpeech, parsed.transcript)
    }

    /// Formats optional hotword context for Qwen3-ASR's native `<|im_start|>system`
    /// slot as plain newline-separated terms without an English directive prefix
    /// (e.g. `"Keywords (use exact spelling):"`), avoiding both English language
    /// bias on Chinese audio and verbatim directive-list echoing during silence.
    public static func buildHotwordSystemPrompt(base: String?, hotwords: [String]?) -> String? {
        let terms = (hotwords ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return base }
        let joined = terms.joined(separator: "\n")
        if let base, !base.isEmpty {
            return "\(base)\n\(joined)"
        }
        return joined
    }

    private static let languageCodes: [String: String] = [
        "ar": "Arabic", "cs": "Czech", "da": "Danish", "de": "German",
        "el": "Greek", "en": "English", "es": "Spanish", "fa": "Persian",
        "fi": "Finnish", "fil": "Filipino", "fr": "French", "hi": "Hindi",
        "hu": "Hungarian", "id": "Indonesian", "it": "Italian", "ja": "Japanese",
        "ko": "Korean", "mk": "Macedonian", "ms": "Malay", "nl": "Dutch",
        "pl": "Polish", "pt": "Portuguese", "ro": "Romanian", "ru": "Russian",
        "sv": "Swedish", "th": "Thai", "tl": "Filipino", "tr": "Turkish",
        "vi": "Vietnamese", "yue": "Cantonese", "zh": "Chinese",
    ]

    private static let languageAliases: [String: String] = [
        "汉语": "Chinese", "中文": "Chinese", "普通话": "Chinese", "国语": "Chinese",
        "mandarin": "Chinese", "chinese": "Chinese",
        "粤语": "Cantonese", "广东话": "Cantonese", "cantonese": "Cantonese",
        "英语": "English", "英文": "English", "english": "English",
        "日语": "Japanese", "日文": "Japanese", "japanese": "Japanese",
        "韩语": "Korean", "韩文": "Korean", "korean": "Korean",
    ]

    public static func normalizeLanguage(_ language: String?, supported: [String] = []) -> String? {
        guard let trimmed = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        let key = trimmed.lowercased().replacingOccurrences(of: "_", with: "-")
        if let alias = languageAliases[key] {
            return alias
        }
        for name in supported where name.lowercased() == key {
            return name
        }
        let subtags = key.split(separator: "-", maxSplits: 2).map(String.init)
        if subtags.count >= 2 && subtags[0] == "zh" && subtags[1] == "yue" {
            return languageCodes["yue"]
        }
        return languageCodes[subtags[0]] ?? trimmed
    }
}

#endif
