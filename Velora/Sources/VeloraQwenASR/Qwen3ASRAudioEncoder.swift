#if os(macOS)
import Foundation
import MLX
import MLXNN

/// Configuration for `Qwen3ASRAudioEncoder`, matching `thinker_config.audio_config`.
public struct Qwen3ASRAudioEncoderConfig: Codable, Sendable {
    public let numMelBins: Int
    public let encoderLayers: Int
    public let encoderAttentionHeads: Int
    public let encoderFFNDim: Int
    public let dModel: Int
    public let scaleEmbedding: Bool
    public let maxSourcePositions: Int
    public let nWindow: Int
    public let outputDim: Int
    public let nWindowInfer: Int
    public let convChunksize: Int
    public let downsampleHiddenSize: Int

    enum CodingKeys: String, CodingKey {
        case numMelBins = "num_mel_bins"
        case encoderLayers = "encoder_layers"
        case encoderAttentionHeads = "encoder_attention_heads"
        case encoderFFNDim = "encoder_ffn_dim"
        case dModel = "d_model"
        case scaleEmbedding = "scale_embedding"
        case maxSourcePositions = "max_source_positions"
        case nWindow = "n_window"
        case outputDim = "output_dim"
        case nWindowInfer = "n_window_infer"
        case convChunksize = "conv_chunksize"
        case downsampleHiddenSize = "downsample_hidden_size"
    }

    public init(
        numMelBins: Int = 128,
        encoderLayers: Int = 24,
        encoderAttentionHeads: Int = 16,
        encoderFFNDim: Int = 4096,
        dModel: Int = 1024,
        scaleEmbedding: Bool = false,
        maxSourcePositions: Int = 1500,
        nWindow: Int = 50,
        outputDim: Int = 2048,
        nWindowInfer: Int = 800,
        convChunksize: Int = 500,
        downsampleHiddenSize: Int = 480
    ) {
        self.numMelBins = numMelBins
        self.encoderLayers = encoderLayers
        self.encoderAttentionHeads = encoderAttentionHeads
        self.encoderFFNDim = encoderFFNDim
        self.dModel = dModel
        self.scaleEmbedding = scaleEmbedding
        self.maxSourcePositions = maxSourcePositions
        self.nWindow = nWindow
        self.outputDim = outputDim
        self.nWindowInfer = nWindowInfer
        self.convChunksize = convChunksize
        self.downsampleHiddenSize = downsampleHiddenSize
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.numMelBins = try c.decodeIfPresent(Int.self, forKey: .numMelBins) ?? 128
        self.encoderLayers = try c.decodeIfPresent(Int.self, forKey: .encoderLayers) ?? 24
        self.encoderAttentionHeads = try c.decodeIfPresent(Int.self, forKey: .encoderAttentionHeads) ?? 16
        self.encoderFFNDim = try c.decodeIfPresent(Int.self, forKey: .encoderFFNDim) ?? 4096
        self.dModel = try c.decodeIfPresent(Int.self, forKey: .dModel) ?? 1024
        self.scaleEmbedding = try c.decodeIfPresent(Bool.self, forKey: .scaleEmbedding) ?? false
        self.maxSourcePositions = try c.decodeIfPresent(Int.self, forKey: .maxSourcePositions) ?? 1500
        self.nWindow = try c.decodeIfPresent(Int.self, forKey: .nWindow) ?? 50
        self.outputDim = try c.decodeIfPresent(Int.self, forKey: .outputDim) ?? 2048
        self.nWindowInfer = try c.decodeIfPresent(Int.self, forKey: .nWindowInfer) ?? 800
        self.convChunksize = try c.decodeIfPresent(Int.self, forKey: .convChunksize) ?? 500
        self.downsampleHiddenSize = try c.decodeIfPresent(Int.self, forKey: .downsampleHiddenSize) ?? 480
    }
}

/// Floor division matching Python `//` semantics for negative dividends.
@inline(__always)
func pythonFloorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    let r = a % b
    return (r != 0 && ((a < 0) != (b < 0))) ? q - 1 : q
}

/// Computes output sequence length after the 3x stride-2 Conv2d frontend,
/// matching `_get_feat_extract_output_lengths` in `mlx_audio/stt/models/qwen3_asr/qwen3_asr.py`.
public func qwen3ASREncoderOutputLength(melFrameCount: Int) -> Int {
    guard melFrameCount > 0 else { return 0 }
    let leave = melFrameCount % 100
    let featLengths = pythonFloorDiv(leave - 1, 2) + 1
    let afterConv2 = pythonFloorDiv(featLengths - 1, 2) + 1
    let afterConv3 = pythonFloorDiv(afterConv2 - 1, 2) + 1
    return afterConv3 + (melFrameCount / 100) * 13
}

/// Non-parameter sinusoidal position embedding table matching `SinusoidalPositionEmbedding` in `qwen3_asr.py`.
final class Qwen3ASRSinusoidalPositionEmbedding: @unchecked Sendable {
    private let table: MLXArray

    init(length: Int, channels: Int, maxTimescale: Double = 10_000.0) {
        precondition(channels % 2 == 0, "SinusoidalPositionEmbedding requires even channel count")
        let half = channels / 2
        let logTimescaleIncrement = log(maxTimescale) / Double(half - 1)
        let invTimescales = exp(
            -Float(logTimescaleIncrement) * MLXArray(0 ..< half).asType(.float32)
        )
        let positions = MLXArray(0 ..< length).asType(.float32).expandedDimensions(axis: 1)
        let scaledTime = positions * invTimescales.expandedDimensions(axis: 0)
        self.table = concatenated([sin(scaledTime), cos(scaledTime)], axis: 1)
        eval(self.table)
    }

    func slice(seqLen: Int) -> MLXArray {
        table[..<seqLen, 0...]
    }
}

final class Qwen3ASRAudioAttention: Module {
    let embedDim: Int
    let numHeads: Int
    let headDim: Int
    let scaling: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ config: Qwen3ASRAudioEncoderConfig) {
        self.embedDim = config.dModel
        self.numHeads = config.encoderAttentionHeads
        self.headDim = embedDim / numHeads
        precondition(headDim * numHeads == embedDim, "d_model must be divisible by encoder_attention_heads")
        self.scaling = pow(Float(headDim), -0.5)

        self._qProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._kProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._vProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._outProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        super.init()
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        let (bsz, seqLen) = (hiddenStates.dim(0), hiddenStates.dim(1))

        var queries = qProj(hiddenStates) * scaling
        var keys = kProj(hiddenStates)
        var values = vProj(hiddenStates)

        queries = queries.reshaped(bsz, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
        keys = keys.reshaped(bsz, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
        values = values.reshaped(bsz, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)

        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode = mask.map { .array($0) } ?? .none
        let attnOutput = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: 1.0,
            mask: maskMode
        )

        let merged = attnOutput.transposed(0, 2, 1, 3).reshaped(bsz, seqLen, embedDim)
        return outProj(merged)
    }
}

final class Qwen3ASRAudioEncoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3ASRAudioAttention
    @ModuleInfo(key: "self_attn_layer_norm") var selfAttnLayerNorm: LayerNorm
    @ModuleInfo(key: "fc1") var fc1: Linear
    @ModuleInfo(key: "fc2") var fc2: Linear
    @ModuleInfo(key: "final_layer_norm") var finalLayerNorm: LayerNorm

    init(_ config: Qwen3ASRAudioEncoderConfig) {
        let embedDim = config.dModel
        self._selfAttn.wrappedValue = Qwen3ASRAudioAttention(config)
        self._selfAttnLayerNorm.wrappedValue = LayerNorm(dimensions: embedDim)
        self._fc1.wrappedValue = Linear(embedDim, config.encoderFFNDim, bias: true)
        self._fc2.wrappedValue = Linear(config.encoderFFNDim, embedDim, bias: true)
        self._finalLayerNorm.wrappedValue = LayerNorm(dimensions: embedDim)
        super.init()
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        var residual = hiddenStates
        var h = selfAttnLayerNorm(hiddenStates)
        h = selfAttn(h, mask: mask)
        h = residual + h

        residual = h
        h = finalLayerNorm(h)
        h = gelu(fc1(h))
        h = fc2(h)
        return residual + h
    }
}

/// Qwen3-ASR Audio Encoder: 3x stride-2 Conv2d frontend, sinusoidal positional embeddings,
/// chunked block-diagonal Transformer encoder, and 2-layer output projection.
public final class Qwen3ASRAudioEncoder: Module {
    public let config: Qwen3ASRAudioEncoderConfig

    @ModuleInfo(key: "conv2d1") var conv2d1: Conv2d
    @ModuleInfo(key: "conv2d2") var conv2d2: Conv2d
    @ModuleInfo(key: "conv2d3") var conv2d3: Conv2d
    @ModuleInfo(key: "conv_out") var convOut: Linear
    @ModuleInfo(key: "layers") var layers: [Qwen3ASRAudioEncoderLayer]
    @ModuleInfo(key: "ln_post") var lnPost: LayerNorm
    @ModuleInfo(key: "proj1") var proj1: Linear
    @ModuleInfo(key: "proj2") var proj2: Linear

    private let positionalEmbedding: Qwen3ASRSinusoidalPositionEmbedding

    public init(_ config: Qwen3ASRAudioEncoderConfig) {
        self.config = config
        let embedDim = config.dModel
        let ds = config.downsampleHiddenSize

        self._conv2d1.wrappedValue = Conv2d(
            inputChannels: 1, outputChannels: ds, kernelSize: 3, stride: 2, padding: 1
        )
        self._conv2d2.wrappedValue = Conv2d(
            inputChannels: ds, outputChannels: ds, kernelSize: 3, stride: 2, padding: 1
        )
        self._conv2d3.wrappedValue = Conv2d(
            inputChannels: ds, outputChannels: ds, kernelSize: 3, stride: 2, padding: 1
        )

        let freqAfterConv = ((((config.numMelBins + 1) / 2) + 1) / 2 + 1) / 2
        self._convOut.wrappedValue = Linear(ds * freqAfterConv, embedDim, bias: false)
        self.positionalEmbedding = Qwen3ASRSinusoidalPositionEmbedding(
            length: config.maxSourcePositions, channels: embedDim
        )
        self._layers.wrappedValue = (0 ..< config.encoderLayers).map { _ in
            Qwen3ASRAudioEncoderLayer(config)
        }
        self._lnPost.wrappedValue = LayerNorm(dimensions: embedDim)
        self._proj1.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._proj2.wrappedValue = Linear(embedDim, config.outputDim, bias: true)
        super.init()
    }

    public func callAsFunction(
        _ inputFeatures: MLXArray,
        featureAttentionMask: MLXArray? = nil
    ) -> MLXArray {
        let batchSize = inputFeatures.dim(0)
        let featureLens: [Int]
        if let featureAttentionMask {
            featureLens = featureAttentionMask.asType(.int32).sum(axis: -1).asArray(Int.self)
        } else {
            featureLens = Array(repeating: inputFeatures.dim(-1), count: batchSize)
        }

        let afterCnnLens = featureLens.map { qwen3ASREncoderOutputLength(melFrameCount: $0) }
        let chunkSize = config.nWindow * 2

        var chunkLengths: [Int] = []
        var chunks: [MLXArray] = []
        for i in 0 ..< batchSize {
            let feat = inputFeatures[i]  // [numMelBins, T]
            let featLen = featureLens[i]
            let numChunks = (featLen + chunkSize - 1) / chunkSize
            var pos = 0
            for j in 0 ..< numChunks {
                let clen: Int
                if j == numChunks - 1 {
                    let rem = featLen % chunkSize
                    clen = rem == 0 ? chunkSize : rem
                } else {
                    clen = chunkSize
                }
                chunkLengths.append(clen)
                chunks.append(feat[0..., pos ..< (pos + clen)])
                pos += clen
            }
        }

        let maxChunkLen = chunkLengths.max() ?? 0
        let paddedChunks = chunks.enumerated().map { idx, chunk -> MLXArray in
            let clen = chunkLengths[idx]
            if clen < maxChunkLen {
                return padded(chunk, widths: [.init(0), .init((0, maxChunkLen - clen))])
            }
            return chunk
        }

        let paddedFeature = stacked(paddedChunks, axis: 0)  // [numChunks, numMelBins, maxChunkLen]
        let featureLensAfterCnn = chunkLengths.map { qwen3ASREncoderOutputLength(melFrameCount: $0) }
        let maxLenAfterCnn = featureLensAfterCnn.max() ?? 0

        // Conv2d expects NHWC: [numChunks, numMelBins, maxChunkLen, 1]
        var x = paddedFeature.expandedDimensions(axis: -1)
        x = gelu(conv2d1(x))
        x = gelu(conv2d2(x))
        x = gelu(conv2d3(x))

        let (b, f, t, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        x = x.transposed(0, 2, 3, 1).reshaped(b, t, c * f)
        x = convOut(x)

        let posEmb = positionalEmbedding.slice(seqLen: x.dim(1))
        x = x + posEmb.expandedDimensions(axis: 0)

        var hiddenList: [MLXArray] = []
        hiddenList.reserveCapacity(b)
        for i in 0 ..< b {
            let validLen = featureLensAfterCnn[i]
            hiddenList.append(x[i, ..<validLen, 0...])
        }
        var hiddenStates = concatenated(hiddenList, axis: 0)  // [seqLen, dModel]

        let windowAfterCnn = maxLenAfterCnn * (config.nWindowInfer / (config.nWindow * 2))
        var blockLengths: [Int] = []
        for cnnLen in afterCnnLens {
            let numFull = cnnLen / windowAfterCnn
            if numFull > 0 {
                blockLengths.append(contentsOf: Array(repeating: windowAfterCnn, count: numFull))
            }
            let rem = cnnLen % windowAfterCnn
            if rem != 0 {
                blockLengths.append(rem)
            }
        }

        let seqLen = hiddenStates.dim(0)
        let attentionMask: MLXArray?
        if blockLengths.count <= 1 {
            attentionMask = nil
        } else {
            attentionMask = Self.buildBlockDiagonalMask(
                seqLen: seqLen,
                blockLengths: blockLengths,
                dtype: hiddenStates.dtype
            ).expandedDimensions(axes: [0, 1])
        }

        hiddenStates = hiddenStates.expandedDimensions(axis: 0)
        for layer in layers {
            hiddenStates = layer(hiddenStates, mask: attentionMask)
        }

        hiddenStates = hiddenStates[0]
        hiddenStates = lnPost(hiddenStates)
        hiddenStates = gelu(proj1(hiddenStates))
        hiddenStates = proj2(hiddenStates)
        return hiddenStates
    }

    private static func buildBlockDiagonalMask(
        seqLen: Int,
        blockLengths: [Int],
        dtype: DType
    ) -> MLXArray {
        var blockIds = [Int32](repeating: 0, count: seqLen)
        var pos = 0
        for (blockIdx, len) in blockLengths.enumerated() {
            let id = Int32(blockIdx)
            for _ in 0 ..< len {
                blockIds[pos] = id
                pos += 1
            }
        }
        let ids = MLXArray(blockIds)
        let sameBlock = ids.expandedDimensions(axis: 1) .== ids.expandedDimensions(axis: 0)
        return MLX.where(
            sameBlock,
            MLXArray(Float(0.0)).asType(dtype),
            MLXArray(Float(-1e9)).asType(dtype)
        )
    }
}

#endif
