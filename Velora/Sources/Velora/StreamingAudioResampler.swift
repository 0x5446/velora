import AVFoundation

/// Converts a stream of PCM buffers (any rate / channel count) to mono
/// Float32 at a fixed target rate — 16 kHz for the streaming recognizer.
///
/// Wraps one `AVAudioConverter` for the whole utterance so its resampling
/// filter state carries across buffers (no seams at buffer boundaries).
/// Not thread-safe: feed it from one thread (the audio tap), then `flush()`.
public final class StreamingAudioResampler {
    public let outputFormat: AVAudioFormat
    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter

    public enum ResamplerError: Error {
        case unsupportedFormat
    }

    public init(inputFormat: AVAudioFormat, outputSampleRate: Double = 16_000) throws {
        guard let output = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: outputSampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: output) else {
            throw ResamplerError.unsupportedFormat
        }
        // Average all input channels instead of keeping only the first.
        converter.downmix = true
        self.inputFormat = inputFormat
        self.outputFormat = output
        self.converter = converter
    }

    /// Resamples one input buffer. The converter keeps a few samples of
    /// filter history, so output lags input slightly until `flush()`.
    public func convert(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        let pending = PendingInput(buffer)
        return try drain { _, status in
            guard let buffer = pending.take() else {
                status.pointee = .noDataNow
                return nil
            }
            status.pointee = .haveData
            return buffer
        }
    }

    /// Hands the input buffer to the converter exactly once. The input block
    /// is typed @Sendable but AVAudioConverter calls it synchronously inside
    /// `convert(to:error:withInputFrom:)`, on the calling thread.
    private final class PendingInput: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func take() -> AVAudioPCMBuffer? {
            defer { buffer = nil }
            return buffer
        }
    }

    /// Emits the converter's remaining tail at end of input. The resampler
    /// cannot be fed after this.
    public func flush() throws -> [Float] {
        try drain { _, status in
            status.pointee = .endOfStream
            return nil
        }
    }

    /// Convenience for whole-buffer conversion (files, tests): convert + flush.
    public func convertAll(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        try convert(buffer) + flush()
    }

    private func drain(_ input: @escaping AVAudioConverterInputBlock) throws -> [Float] {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(4_096 * max(1, ratio).rounded(.up))
        var samples: [Float] = []
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                throw ResamplerError.unsupportedFormat
            }
            var conversionError: NSError?
            let status = converter.convert(to: out, error: &conversionError, withInputFrom: input)
            if let conversionError { throw conversionError }
            if out.frameLength > 0, let channel = out.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
            }
            switch status {
            case .haveData where out.frameLength == out.frameCapacity:
                continue  // output buffer was full; more may be pending
            case .error:
                throw ResamplerError.unsupportedFormat
            default:
                return samples
            }
        }
    }
}
