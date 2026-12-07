#if os(macOS)
import AVFoundation
import Accelerate
import Foundation
import MLX

public enum AudioLoadError: LocalizedError {
    case fileNotFound(URL)
    case unsupportedAudio(URL, String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            "Audio file not found: \(url.path)"
        case .unsupportedAudio(let url, let detail):
            "Failed to load audio from \(url.path): \(detail)"
        }
    }
}

/// Whisper-compatible 128-bin log-mel spectrogram extractor matching
/// HuggingFace `WhisperFeatureExtractor` (`n_fft=400`, `hop_length=160`, `n_mels=128`,
/// Slaney mel scale & area normalization, `log10` dynamic-range clamping).
///
/// Uses double-precision Accelerate BLAS (`cblas_dgemm`) for the 400-point real DFT
/// and mel filterbank projection so output matches NumPy/HF `WhisperFeatureExtractor`
/// to ~1e-7 without needing a power-of-2 FFT size.
public struct WhisperMelExtractor: Sendable {
    public let sampleRate: Int
    public let nFFT: Int
    public let hopLength: Int
    public let nMels: Int
    public let numFrequencyBins: Int

    /// Row-major `[nFFT, 2 * numFrequencyBins]` DFT basis pre-multiplied by the periodic Hann window.
    /// Columns `0..<numFrequencyBins` are cosine (real), `numFrequencyBins..<2*numFrequencyBins` are sine (imag).
    private let windowedDFTMatrix: [Double]

    /// Row-major `[nMels, numFrequencyBins]` Slaney-normalized triangular mel filterbank.
    private let melFilterBankT: [Double]

    public init(
        sampleRate: Int = 16_000,
        nFFT: Int = 400,
        hopLength: Int = 160,
        nMels: Int = 128
    ) {
        precondition(nFFT > 0 && hopLength > 0 && nMels > 0 && sampleRate > 0)
        self.sampleRate = sampleRate
        self.nFFT = nFFT
        self.hopLength = hopLength
        self.nMels = nMels
        self.numFrequencyBins = nFFT / 2 + 1

        let window = Self.periodicHannWindow(length: nFFT)
        self.windowedDFTMatrix = Self.buildWindowedDFTMatrix(
            nFFT: nFFT,
            numFrequencyBins: numFrequencyBins,
            window: window
        )
        self.melFilterBankT = Self.buildMelFilterBankTransposed(
            numFrequencyBins: numFrequencyBins,
            nMels: nMels,
            minFrequency: 0.0,
            maxFrequency: Double(sampleRate) / 2.0,
            sampleRate: sampleRate
        )
    }

    /// Computes `[1, nMels, numFrames]` float32 log-mel spectrogram matching
    /// `WhisperFeatureExtractor(..., sampling_rate=16000, truncation=False, padding=True)`.
    public func extractMelFeatures(waveform: [Float]) -> MLXArray {
        let (values, numFrames) = extractMelArray(waveform: waveform)
        return MLXArray(values, [1, nMels, numFrames])
    }

    /// Computes flattened row-major `[nMels, numFrames]` float32 values and frame count.
    public func extractMelArray(waveform: [Float]) -> (values: [Float], numFrames: Int) {
        let numFrames = waveform.count / hopLength
        guard numFrames > 0, !waveform.isEmpty else {
            return ([], 0)
        }

        let pad = nFFT / 2
        let cols = 2 * numFrequencyBins

        // 1. Center-reflect pad and extract [numFrames, nFFT] double-precision frames.
        var frames = [Double](repeating: 0.0, count: numFrames * nFFT)
        let nSamples = waveform.count
        waveform.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            frames.withUnsafeMutableBufferPointer { dstBuf in
                guard let dst = dstBuf.baseAddress else { return }
                for t in 0 ..< numFrames {
                    let start = t * hopLength - pad
                    let end = start + nFFT
                    let row = dst.advanced(by: t * nFFT)
                    if start >= 0 && end <= nSamples {
                        vDSP_vspdp(src.advanced(by: start), 1, row, 1, vDSP_Length(nFFT))
                    } else {
                        for i in 0 ..< nFFT {
                            let idx = Self.reflectIndex(start + i, count: nSamples)
                            row[i] = Double(src[idx])
                        }
                    }
                }
            }
        }

        // 2. Windowed 400-pt DFT via cblas_dgemm: [numFrames, nFFT] x [nFFT, 2 * numFrequencyBins]
        var dftOut = [Double](repeating: 0.0, count: numFrames * cols)
        frames.withUnsafeBufferPointer { aBuf in
            windowedDFTMatrix.withUnsafeBufferPointer { bBuf in
                dftOut.withUnsafeMutableBufferPointer { cBuf in
                    cblas_dgemm(
                        CblasRowMajor,
                        CblasNoTrans,
                        CblasNoTrans,
                        Int32(numFrames),
                        Int32(cols),
                        Int32(nFFT),
                        1.0,
                        aBuf.baseAddress!,
                        Int32(nFFT),
                        bBuf.baseAddress!,
                        Int32(cols),
                        0.0,
                        cBuf.baseAddress!,
                        Int32(cols)
                    )
                }
            }
        }

        // 3. Power spectrum |X|^2: [numFrames, numFrequencyBins]
        var power = [Double](repeating: 0.0, count: numFrames * numFrequencyBins)
        dftOut.withUnsafeBufferPointer { dftBuf in
            power.withUnsafeMutableBufferPointer { powBuf in
                let dftPtr = dftBuf.baseAddress!
                let powPtr = powBuf.baseAddress!
                for t in 0 ..< numFrames {
                    let re = dftPtr.advanced(by: t * cols)
                    let im = re.advanced(by: numFrequencyBins)
                    let dst = powPtr.advanced(by: t * numFrequencyBins)
                    for k in 0 ..< numFrequencyBins {
                        let r = re[k]
                        let j = im[k]
                        dst[k] = r * r + j * j
                    }
                }
            }
        }

        // 4. Mel filterbank projection: [nMels, numFrequencyBins] x [numFrames, numFrequencyBins]^T -> [nMels, numFrames]
        var melSpec = [Double](repeating: 0.0, count: nMels * numFrames)
        melFilterBankT.withUnsafeBufferPointer { aBuf in
            power.withUnsafeBufferPointer { bBuf in
                melSpec.withUnsafeMutableBufferPointer { cBuf in
                    cblas_dgemm(
                        CblasRowMajor,
                        CblasNoTrans,
                        CblasTrans,
                        Int32(nMels),
                        Int32(numFrames),
                        Int32(numFrequencyBins),
                        1.0,
                        aBuf.baseAddress!,
                        Int32(numFrequencyBins),
                        bBuf.baseAddress!,
                        Int32(numFrequencyBins),
                        0.0,
                        cBuf.baseAddress!,
                        Int32(numFrames)
                    )
                }
            }
        }

        // 5. Clamp floor (1e-10), log10, dynamic range clamp (max - 8.0), normalize ((x + 4.0) / 4.0)
        let totalCount = melSpec.count
        var minFloor = 1e-10
        vDSP_vthrD(melSpec, 1, &minFloor, &melSpec, 1, vDSP_Length(totalCount))

        var count32 = Int32(totalCount)
        vvlog10(&melSpec, melSpec, &count32)

        var maxVal = -Double.infinity
        vDSP_maxvD(melSpec, 1, &maxVal, vDSP_Length(totalCount))
        var dynamicFloor = maxVal - 8.0
        vDSP_vthrD(melSpec, 1, &dynamicFloor, &melSpec, 1, vDSP_Length(totalCount))

        var addFour = 4.0
        var scaleQuarter = 0.25
        vDSP_vsaddD(melSpec, 1, &addFour, &melSpec, 1, vDSP_Length(totalCount))
        vDSP_vsmulD(melSpec, 1, &scaleQuarter, &melSpec, 1, vDSP_Length(totalCount))

        var output = [Float](repeating: 0.0, count: totalCount)
        vDSP_vdpsp(melSpec, 1, &output, 1, vDSP_Length(totalCount))
        return (output, numFrames)
    }

    // MARK: - Audio Loading

    /// Loads an audio file as 16 kHz mono float32 samples in [-1, 1].
    /// Fast-paths RIFF/WAVE PCM16 & Float32 16 kHz mono files (matching `miniaudio` / `32768.0`
    /// bit-for-bit) and falls back to `AVFoundation` for resampling or other audio formats.
    public static func loadAudio16kMono(url: URL) async throws -> [Float] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AudioLoadError.fileNotFound(url)
        }
        if let wavSamples = tryLoad16kMonoWAV(url: url) {
            return wavSamples
        }
        return try await loadViaAVFoundation(url: url, sampleRate: 16_000)
    }

    private static func tryLoad16kMonoWAV(url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count >= 44
        else { return nil }

        return data.withUnsafeBytes { raw -> [Float]? in
            guard let base = raw.baseAddress else { return nil }
            let bytes = raw.bindMemory(to: UInt8.self)
            func tag(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            }
            func u16(_ offset: Int) -> UInt16 {
                raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian
            }
            func u32(_ offset: Int) -> UInt32 {
                raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
            }

            // "RIFF" = 0x46464952, "WAVE" = 0x45564157
            guard tag(0) == 0x46464952, tag(8) == 0x45564157 else { return nil }

            var audioFormat: UInt16 = 0
            var channels: UInt16 = 0
            var sampleRate: UInt32 = 0
            var bitsPerSample: UInt16 = 0
            var dataOffset = 0
            var dataSize = 0
            var foundFmt = false
            var foundData = false

            var pos = 12
            while pos + 8 <= data.count {
                let chunkID = tag(pos)
                let chunkSize = Int(u32(pos + 4))
                let payload = pos + 8
                guard payload + chunkSize <= data.count else { break }

                if chunkID == 0x2074_6D66 && chunkSize >= 16 {  // "fmt "
                    audioFormat = u16(payload)
                    channels = u16(payload + 2)
                    sampleRate = u32(payload + 4)
                    bitsPerSample = u16(payload + 14)
                    foundFmt = true
                } else if chunkID == 0x6174_6164 {  // "data"
                    dataOffset = payload
                    dataSize = chunkSize
                    foundData = true
                    break
                }
                pos = payload + chunkSize + (chunkSize & 1)
            }

            guard foundFmt && foundData && sampleRate == 16_000 && channels == 1 else {
                return nil
            }

            if audioFormat == 1 && bitsPerSample == 16 {
                let count = dataSize / 2
                var samples = [Float](repeating: 0.0, count: count)
                let int16Ptr = base.advanced(by: dataOffset).assumingMemoryBound(to: Int16.self)
                // Match miniaudio int16 -> float32 normalization (/ 32768.0)
                let scale: Float = 1.0 / 32768.0
                for i in 0 ..< count {
                    samples[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
                }
                return samples
            } else if audioFormat == 3 && bitsPerSample == 32 {
                let count = dataSize / 4
                var samples = [Float](repeating: 0.0, count: count)
                samples.withUnsafeMutableBytes { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: dataOffset), count: count * 4))
                }
                return samples
            }
            return nil
        }
    }

    private static func loadViaAVFoundation(url: URL, sampleRate: Int) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AudioLoadError.unsupportedAudio(url, "No audio track found")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        guard reader.startReading() else {
            throw AudioLoadError.unsupportedAudio(url, reader.error?.localizedDescription ?? "startReading failed")
        }

        var samples: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteCount = CMBlockBufferGetDataLength(blockBuffer)
            var chunk = [Float](repeating: 0, count: byteCount / MemoryLayout<Float>.size)
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: byteCount, destination: &chunk)
            samples.append(contentsOf: chunk)
        }
        guard reader.status == .completed else {
            throw AudioLoadError.unsupportedAudio(url, reader.error?.localizedDescription ?? "reader failed")
        }
        return samples
    }

    // MARK: - Math Helpers

    private static func reflectIndex(_ i: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let period = 2 * (count - 1)
        var r = ((i % period) + period) % period
        if r >= count {
            r = period - r
        }
        return r
    }

    private static func periodicHannWindow(length: Int) -> [Double] {
        // Matches `transformers.audio_utils.window_function(length, "hann", periodic=True)`
        // which computes `np.hanning(length + 1)[:-1]`.
        var win = [Double](repeating: 0.0, count: length)
        let denom = Double(length)
        for n in 0 ..< length {
            win[n] = 0.5 * (1.0 - cos(2.0 * .pi * Double(n) / denom))
        }
        return win
    }

    private static func buildWindowedDFTMatrix(
        nFFT: Int,
        numFrequencyBins: Int,
        window: [Double]
    ) -> [Double] {
        let cols = 2 * numFrequencyBins
        var mat = [Double](repeating: 0.0, count: nFFT * cols)
        let twoPiOverN = -2.0 * .pi / Double(nFFT)
        for n in 0 ..< nFFT {
            let w = window[n]
            let rowBase = n * cols
            for k in 0 ..< numFrequencyBins {
                let angle = twoPiOverN * Double(n * k)
                mat[rowBase + k] = cos(angle) * w
                mat[rowBase + numFrequencyBins + k] = sin(angle) * w
            }
        }
        return mat
    }

    private static func hertzToMelSlaney(_ freq: Double) -> Double {
        let minLogHertz = 1000.0
        let minLogMel = 15.0
        let logstep = 27.0 / log(6.4)
        if freq >= minLogHertz {
            return minLogMel + log(freq / minLogHertz) * logstep
        }
        return 3.0 * freq / 200.0
    }

    private static func melToHertzSlaney(_ mel: Double) -> Double {
        let minLogHertz = 1000.0
        let minLogMel = 15.0
        let logstep = log(6.4) / 27.0
        if mel >= minLogMel {
            return minLogHertz * exp(logstep * (mel - minLogMel))
        }
        return 200.0 * mel / 3.0
    }

    private static func linspace(_ start: Double, _ end: Double, count: Int) -> [Double] {
        guard count > 1 else { return count == 1 ? [start] : [] }
        let step = (end - start) / Double(count - 1)
        return (0 ..< count).map { start + Double($0) * step }
    }

    private static func buildMelFilterBankTransposed(
        numFrequencyBins: Int,
        nMels: Int,
        minFrequency: Double,
        maxFrequency: Double,
        sampleRate: Int
    ) -> [Double] {
        let melMin = hertzToMelSlaney(minFrequency)
        let melMax = hertzToMelSlaney(maxFrequency)
        let melFreqs = linspace(melMin, melMax, count: nMels + 2)
        let filterFreqs = melFreqs.map(melToHertzSlaney)
        let fftFreqs = linspace(0.0, Double(sampleRate / 2), count: numFrequencyBins)

        var filtersT = [Double](repeating: 0.0, count: nMels * numFrequencyBins)
        for m in 0 ..< nMels {
            let fLow = filterFreqs[m]
            let fCenter = filterFreqs[m + 1]
            let fHigh = filterFreqs[m + 2]
            let enorm = 2.0 / (fHigh - fLow)
            let rowBase = m * numFrequencyBins
            for f in 0 ..< numFrequencyBins {
                let freq = fftFreqs[f]
                let downSlope = (freq - fLow) / (fCenter - fLow)
                let upSlope = (fHigh - freq) / (fHigh - fCenter)
                let val = max(0.0, min(downSlope, upSlope))
                filtersT[rowBase + f] = val * enorm
            }
        }
        return filtersT
    }
}

#endif
