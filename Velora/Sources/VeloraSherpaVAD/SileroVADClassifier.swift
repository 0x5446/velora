#if os(macOS)
import CryptoKit
import Foundation
import SherpaOnnxC
import Velora

/// Neural per-frame `VoiceActivityClassifier` powered by Silero VAD v6 (MIT)
/// running on `sherpa-onnx`'s in-process ONNX Runtime C API.
///
/// Architectural contract:
/// - Acts strictly as a fixed-frame (`512` samples = 32 ms @ 16 kHz) binary
///   frame tagger feeding `SpeechSegmenter`'s unified policy state machine.
/// - Disables sherpa-onnx's internal max-speech 0.9 threshold spike
///   (`maxSpeechDuration = 3600`), keeps lightweight onset/hangover hysteresis
///   (`minSpeechDuration = 0.032`, `minSilenceDuration = 0.064`), and clears
///   completed internal segments after every frame so memory stays O(1).
/// - Validates model file existence, SHA-256 checksum, and config bounds BEFORE
///   calling `SherpaOnnxCreateVoiceActivityDetector` to prevent C++
///   `SHERPA_ONNX_EXIT(-1)` aborts.
/// - Designed to be instantiated once, pooled, and reused across dictation
///   sessions via `reset()` (0 ms ORT allocation on hotkey press).
public final class SileroVADClassifier: VoiceActivityClassifier, @unchecked Sendable {
    public enum SileroVADError: Error, Equatable, CustomStringConvertible {
        case missingBundledModel
        case unreadableModel(String)
        case checksumMismatch(expected: String, actual: String)
        case invalidConfiguration(String)
        case detectorCreationFailed

        public var description: String {
            switch self {
            case .missingBundledModel:
                return "Bundled silero_vad.onnx resource not found in VeloraSherpaVAD bundle"
            case .unreadableModel(let path):
                return "Unable to read Silero VAD model at \(path)"
            case .checksumMismatch(let expected, let actual):
                return "Silero VAD SHA-256 mismatch (expected \(expected), got \(actual))"
            case .invalidConfiguration(let detail):
                return "Invalid Silero VAD configuration: \(detail)"
            case .detectorCreationFailed:
                return "SherpaOnnxCreateVoiceActivityDetector returned nil"
            }
        }
    }

    public struct Configuration: Sendable, Equatable {
        /// Path to `silero_vad.onnx`.
        public var modelURL: URL
        /// Expected lowercase hex SHA-256 digest checked before ORT initialization.
        /// Set to `SileroVADClassifier.bundledModelSHA256` for the bundled v6.3 asset;
        /// pass `nil` only when benchmarking an unpinned experimental model.
        public var expectedSHA256: String?
        /// Speech probability threshold in `(0, 1)`. Defaults to `0.30`, the
        /// Pareto-optimal knee from our 25-clip (656s) real MBP dictation ROC
        /// sweep (lower CER, fewer deletions, 40% fewer false alarms, 0 echo drops,
        /// and faster p50/p95 tail release latency than the DSP baseline).
        public var threshold: Float
        /// Minimum contiguous speech confirmation window inside sherpa-onnx (default 32 ms = 1 frame).
        public var minSpeechDuration: Float
        /// Lightweight internal hysteresis hangover (default 64 ms = 2 frames) bridging
        /// brief stop-consonant dips while leaving pause cutting to `SpeechSegmenter`.
        public var minSilenceDuration: Float
        /// Disabled via 3600s ceiling so sherpa-onnx's `max_speech_duration` branch
        /// NEVER silently raises threshold to 0.9 mid-monologue.
        public var maxSpeechDuration: Float
        /// Internal circular buffer capacity in seconds (O(1) bounded memory).
        public var bufferSizeInSeconds: Float
        /// Telemetry name reported in `EmittedChunk.classifierName` / `seg=`.
        public var classifierName: String

        public init(
            modelURL: URL,
            expectedSHA256: String? = SileroVADClassifier.bundledModelSHA256,
            threshold: Float = SileroVADClassifier.defaultThreshold,
            minSpeechDuration: Float = 0.032,
            minSilenceDuration: Float = 0.064,
            maxSpeechDuration: Float = 3_600.0,
            bufferSizeInSeconds: Float = 30.0,
            classifierName: String = "silero_v6"
        ) {
            self.modelURL = modelURL
            self.expectedSHA256 = expectedSHA256
            self.threshold = threshold
            self.minSpeechDuration = minSpeechDuration
            self.minSilenceDuration = minSilenceDuration
            self.maxSpeechDuration = maxSpeechDuration
            self.bufferSizeInSeconds = bufferSizeInSeconds
            self.classifierName = classifierName
        }

        /// Resolves the bundled `silero_vad.onnx` (v6.3, MIT) from `Bundle.module`,
        /// with optional `VELORA_SILERO_VAD_MODEL_PATH` override for local benchmarking.
        public static func bundled(
            threshold: Float = SileroVADClassifier.defaultThreshold,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) throws -> Configuration {
            if let overridePath = environment["VELORA_SILERO_VAD_MODEL_PATH"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !overridePath.isEmpty {
                return Configuration(
                    modelURL: URL(fileURLWithPath: overridePath),
                    expectedSHA256: nil,
                    threshold: threshold
                )
            }
            guard let url = Bundle.module.url(forResource: "silero_vad", withExtension: "onnx") else {
                throw SileroVADError.missingBundledModel
            }
            return Configuration(
                modelURL: url,
                expectedSHA256: SileroVADClassifier.bundledModelSHA256,
                threshold: threshold
            )
        }
    }

    /// Official `snakers4/silero-vad` release `v6.3` (MIT) `silero_vad.onnx` SHA-256.
    public static let bundledModelSHA256 = "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31"
    /// Benchmarked Pareto-optimal speech probability threshold on real MBP dictation audio.
    public static let defaultThreshold: Float = 0.30
    /// Fixed Silero VAD v5/v6 analysis window shift at 16 kHz (32 ms).
    public static let fixedWindowSamples = 512
    /// Silero VAD v5/v6 causal context overlap in `sherpa-onnx` (`WindowSize = 512 + 64 = 576`).
    /// Priming `vad` with 64 zeros after init/reset aligns Frame 0 to `[64 zeros, Frame_0(512)]`,
    /// Frame k to `[Frame_{k-1}[448..<512], Frame_k(512)]`, and eliminates 1-frame lag & tail loss.
    public static let contextOverlapSamples = 64
    private static let contextOverlapZeros = [Float](repeating: 0, count: contextOverlapSamples)
    /// Fixed sample rate for `SileroVADClassifier`.
    public static let fixedSampleRate = 16_000

    public let configuration: Configuration
    public let classifierName: String
    public var frameSamples: Int { Self.fixedWindowSamples }
    public var sampleRate: Int { Self.fixedSampleRate }
    /// Neural VAD does not track an adaptive noise floor (`nil` -> telemetry logs `nf=na`).
    public var currentNoiseFloorRMS: Float? { nil }
    /// Neural VAD suppresses mechanical key clicks acoustically; never blind-drop
    /// the last 96 ms before key release.
    public var requiresKeyReleaseTransientGuard: Bool { false }

    private let lock = NSLock()
    private let vad: OpaquePointer

    public init(configuration: Configuration) throws {
        try Self.validate(configuration: configuration)
        try Self.verifyModelFile(url: configuration.modelURL, expectedSHA256: configuration.expectedSHA256)

        self.configuration = configuration
        self.classifierName = configuration.classifierName

        let modelPath = configuration.modelURL.path
        let created: OpaquePointer? = modelPath.withCString { modelPtr in
            "cpu".withCString { providerPtr in
                "".withCString { emptyPtr in
                    let silero = SherpaOnnxSileroVadModelConfig(
                        model: modelPtr,
                        threshold: configuration.threshold,
                        min_silence_duration: configuration.minSilenceDuration,
                        min_speech_duration: configuration.minSpeechDuration,
                        window_size: Int32(Self.fixedWindowSamples),
                        max_speech_duration: configuration.maxSpeechDuration
                    )
                    let tenVad = SherpaOnnxTenVadModelConfig(
                        model: emptyPtr,
                        threshold: 0.5,
                        min_silence_duration: 0.25,
                        min_speech_duration: 0.5,
                        window_size: 256,
                        max_speech_duration: 5.0
                    )
                    var vadConfig = SherpaOnnxVadModelConfig(
                        silero_vad: silero,
                        sample_rate: Int32(Self.fixedSampleRate),
                        num_threads: 1,
                        provider: providerPtr,
                        debug: 0,
                        ten_vad: tenVad
                    )
                    return SherpaOnnxCreateVoiceActivityDetector(&vadConfig, configuration.bufferSizeInSeconds)
                }
            }
        }
        guard let detector = created else {
            throw SileroVADError.detectorCreationFailed
        }
        self.vad = detector
        primeContextOverlapLocked()
    }

    deinit {
        SherpaOnnxDestroyVoiceActivityDetector(vad)
    }

    public func classify(
        _ frame: [Float],
        inQuietInterval: Bool
    ) -> VoiceActivityFrameDecision {
        _ = inQuietInterval
        let rms = Self.frameRMS(frame)
        let normalizedFrame: [Float]
        if frame.count == Self.fixedWindowSamples {
            normalizedFrame = frame
        } else if frame.count > Self.fixedWindowSamples {
            normalizedFrame = Array(frame.prefix(Self.fixedWindowSamples))
        } else {
            var padded = frame
            padded.append(contentsOf: repeatElement(Float(0), count: Self.fixedWindowSamples - frame.count))
            normalizedFrame = padded
        }

        let detected: Bool = lock.withLock {
            normalizedFrame.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, base, Int32(Self.fixedWindowSamples))
                }
            }
            let isSpeech = SherpaOnnxVoiceActivityDetectorDetected(vad) != 0
            // Drain internal segment queue immediately so sherpa-onnx never
            // accumulates unused speech buffers; `SpeechSegmenter` owns audio buffering.
            SherpaOnnxVoiceActivityDetectorClear(vad)
            return isSpeech
        }

        return VoiceActivityFrameDecision(
            isStrongSpeech: detected,
            isWeakAudible: detected,
            isClickCandidate: false,
            rms: rms,
            noiseFloorRMS: nil,
            probability: nil
        )
    }

    public func reset() {
        lock.withLock {
            SherpaOnnxVoiceActivityDetectorReset(vad)
            SherpaOnnxVoiceActivityDetectorClear(vad)
            primeContextOverlapLocked()
        }
    }

    /// Pre-feeds 64 zero samples into `sherpa-onnx`'s `last_` staging buffer so
    /// every subsequent 512-sample `classify()` frame runs immediately with
    /// exact causal `[prev_tail_64, current_512]` context (zero lag, zero dropped tail).
    private func primeContextOverlapLocked() {
        Self.contextOverlapZeros.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                SherpaOnnxVoiceActivityDetectorAcceptWaveform(
                    vad,
                    base,
                    Int32(Self.contextOverlapSamples)
                )
            }
        }
    }

    /// Creates a `SileroVADClassifier` from the bundled `silero_vad.onnx` (or
    /// `configuration` if supplied), falling back explicitly to an
    /// `EnergyActivityClassifier` tagged `"dsp_fallback"` if loading or SHA-256
    /// verification fails.
    public static func makeDefaultOrFallback(
        configuration: Configuration? = nil,
        threshold: Float = SileroVADClassifier.defaultThreshold,
        initialNoiseFloorRMS: Float? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (classifier: any VoiceActivityClassifier, fallbackReason: String?) {
        do {
            let resolved = try configuration ?? Configuration.bundled(
                threshold: threshold,
                environment: environment
            )
            let silero = try SileroVADClassifier(configuration: resolved)
            return (silero, nil)
        } catch {
            let reason = String(describing: error)
            fputs("[Velora][SileroVAD] falling back to dsp_fallback: \(reason)\n", stderr)
            let fallback = EnergyActivityClassifier(
                initialNoiseFloorRMS: initialNoiseFloorRMS,
                classifierName: "dsp_fallback"
            )
            return (fallback, reason)
        }
    }

    /// Computes lowercase hex SHA-256 of a local file.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
            throw SileroVADError.unreadableModel(url.path)
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func validate(configuration: Configuration) throws {
        guard configuration.threshold.isFinite,
              configuration.threshold > 0 && configuration.threshold < 1 else {
            throw SileroVADError.invalidConfiguration("threshold \(configuration.threshold) must be finite and in (0, 1)")
        }
        guard configuration.minSpeechDuration.isFinite,
              configuration.minSpeechDuration >= 0 else {
            throw SileroVADError.invalidConfiguration("minSpeechDuration must be finite and >= 0")
        }
        guard configuration.minSilenceDuration.isFinite,
              configuration.minSilenceDuration >= 0 else {
            throw SileroVADError.invalidConfiguration("minSilenceDuration must be finite and >= 0")
        }
        guard configuration.maxSpeechDuration.isFinite,
              configuration.maxSpeechDuration > 0 else {
            throw SileroVADError.invalidConfiguration("maxSpeechDuration must be finite and > 0")
        }
        guard configuration.bufferSizeInSeconds.isFinite,
              configuration.bufferSizeInSeconds >= 1.0 && configuration.bufferSizeInSeconds <= 600.0 else {
            throw SileroVADError.invalidConfiguration("bufferSizeInSeconds must be finite and in [1, 600]")
        }
    }

    private static func verifyModelFile(url: URL, expectedSHA256: String?) throws {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw SileroVADError.unreadableModel(url.path)
        }
        let actual = try sha256Hex(ofFileAt: url)
        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty {
            guard actual == expected else {
                throw SileroVADError.checksumMismatch(expected: expected, actual: actual)
            }
        }
    }
}
#endif
