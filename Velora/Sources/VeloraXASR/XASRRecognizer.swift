#if os(macOS)
import Foundation
import SherpaOnnx
import SherpaOnnxC
import Velora

/// In-process streaming recognizer: X-ASR zh-en streaming zipformer
/// transducer (480 ms chunks) on sherpa-onnx's official Swift/C API.
///
/// Recognizer settings, endpointing and the release tail copy the
/// speculative-dictation paper harness (pipeline.py `xasr_recognizer`,
/// `_xasr_feed`, `stop`): greedy search, 4 threads, endpoint rule2 = 0.3 s
/// trailing silence after text (rule1 2.4 s, rule3 300 s), reset after every
/// endpoint; on release 1.5 s of silence, input-finished, decode the rest.
///
/// The model loads once in `init`; each utterance gets a fresh stream (a
/// stream cannot take audio after input-finished). All decoding runs on one
/// serial queue, so `accept` returns immediately and calls stay ordered.
public final class XASRRecognizer: StreamingRecognizer, @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public var modelDirectory: URL
        public var numThreads = 4
        /// sherpa-onnx endpoint rule2: trailing silence after decoded text.
        public var endpointTrailingSilence: Float = 0.3
        /// Silence fed on release; shorter loses sentence-final words.
        public var tailPaddingSeconds: Double = 1.5
        /// Use `modified_beam_search` with `modeling_unit = "bpe"` and
        /// `xasr_bpe.vocab` so per-stream raw-text hotwords bias recognition
        /// across English, CJK, and mixed terms.
        public var enableHotwordBeamSearch = true
        public var maxActivePaths = 8
        public var hotwordsScore: Float = 2.0

        public init(modelDirectory: URL) {
            self.modelDirectory = modelDirectory
        }

        /// Release asset name, also the directory name under Models/.
        public static let modelName = "sherpa-onnx-x-asr-480ms-streaming-zipformer-transducer-zh-en-punct-int8-2026-06-05"

        /// Locates the model the way SenseVoice is located: `VELORA_XASR_DIR`,
        /// else `Models/<modelName>` under `VELORA_SENSEVOICE_ROOT`, the current
        /// directory, or ~/workspace/velora. Nil when no complete model exists.
        public static func resolvedDefault(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Configuration? {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            var candidates = [environment["VELORA_XASR_DIR"]].compactMap { $0 }
            candidates += [
                environment["VELORA_SENSEVOICE_ROOT"],
                FileManager.default.currentDirectoryPath,
                "\(home)/workspace/velora",
            ].compactMap { $0 }.map { "\($0)/Models/\(modelName)" }

            for path in candidates {
                let configuration = Configuration(modelDirectory: URL(fileURLWithPath: path))
                if (try? configuration.modelFiles()) != nil {
                    return configuration
                }
            }
            return nil
        }

        /// Picks files like the harness: int8 encoder/joiner, plain decoder,
        /// plus optional `xasr_bpe.vocab` for SentencePiece BPE hotword biasing.
        func modelFiles() throws -> (tokens: String, encoder: String, decoder: String, joiner: String, bpeVocab: String?) {
            let names = try FileManager.default.contentsOfDirectory(atPath: modelDirectory.path).sorted()
            func pick(_ prefix: String) throws -> String {
                let match = names.first {
                    $0.hasPrefix(prefix) && $0.hasSuffix(".onnx") && ($0.contains("int8") || prefix == "decoder")
                }
                guard let match else { throw XASRError.missingModelFile("\(prefix)*.onnx") }
                return modelDirectory.appendingPathComponent(match).path
            }
            let tokens = modelDirectory.appendingPathComponent("tokens.txt").path
            guard FileManager.default.fileExists(atPath: tokens) else { throw XASRError.missingModelFile("tokens.txt") }
            let vocabPath = modelDirectory.appendingPathComponent("xasr_bpe.vocab").path
            let bpeVocab = FileManager.default.fileExists(atPath: vocabPath) ? vocabPath : nil
            return (tokens, try pick("encoder"), try pick("decoder"), try pick("joiner"), bpeVocab)
        }
    }

    public enum XASRError: Error, Equatable {
        case missingModelFile(String)
        case recognizerCreationFailed
    }

    public let configuration: Configuration
    private let recognizer: OpaquePointer
    private let hotwordsActive: Bool
    private let queue = DispatchQueue(label: "app.velora.xasr", qos: .userInitiated)
    /// Confined to `queue`.
    private var session: Session?

    private final class Session {
        let stream: OpaquePointer
        let sampleRate: Int
        let continuation: AsyncStream<StreamingRecognizerEvent>.Continuation
        var transcript = StreamingTranscript()
        var lastPreview = ""

        init(stream: OpaquePointer, sampleRate: Int, continuation: AsyncStream<StreamingRecognizerEvent>.Continuation) {
            self.stream = stream
            self.sampleRate = sampleRate
            self.continuation = continuation
        }
    }

    /// Loads the model (about a second for the int8 encoder); call off the main thread.
    public init(configuration: Configuration) throws {
        self.configuration = configuration
        let files = try configuration.modelFiles()
        let useBpeHotwords = configuration.enableHotwordBeamSearch && files.bpeVocab != nil
        self.hotwordsActive = useBpeHotwords
        let transducer = sherpaOnnxOnlineTransducerModelConfig(
            encoder: files.encoder,
            decoder: files.decoder,
            joiner: files.joiner
        )
        let model = sherpaOnnxOnlineModelConfig(
            tokens: files.tokens,
            transducer: transducer,
            numThreads: configuration.numThreads,
            modelingUnit: useBpeHotwords ? "bpe" : "cjkchar",
            bpeVocab: useBpeHotwords ? (files.bpeVocab ?? "") : ""
        )
        var config = sherpaOnnxOnlineRecognizerConfig(
            featConfig: sherpaOnnxFeatureConfig(sampleRate: 16_000, featureDim: 80),
            modelConfig: model,
            enableEndpoint: true,
            rule1MinTrailingSilence: 2.4,
            rule2MinTrailingSilence: configuration.endpointTrailingSilence,
            rule3MinUtteranceLength: 300,
            decodingMethod: useBpeHotwords ? "modified_beam_search" : "greedy_search",
            maxActivePaths: configuration.maxActivePaths,
            hotwordsScore: configuration.hotwordsScore
        )
        guard let recognizer = SherpaOnnxCreateOnlineRecognizer(&config) else {
            throw XASRError.recognizerCreationFailed
        }
        self.recognizer = recognizer
    }

    deinit {
        // Every queued block retains self, so none can be pending here; and
        // deinit may itself run on `queue` (last release at a block's end),
        // so it must not dispatch back onto it.
        if let session { close(session) }
        SherpaOnnxDestroyOnlineRecognizer(recognizer)
    }

    public func start(sampleRate: Int) -> AsyncStream<StreamingRecognizerEvent> {
        start(sampleRate: sampleRate, hotwords: [])
    }

    /// Starts a streaming session with optional per-utterance hotwords (passed as
    /// raw plain text to sherpa-onnx `modified_beam_search` with `bpe` modeling).
    public func start(sampleRate: Int, hotwords: [String]) -> AsyncStream<StreamingRecognizerEvent> {
        let (events, continuation) = AsyncStream<StreamingRecognizerEvent>.makeStream()
        let hotwordsBuffer = hotwordsActive
            ? ScreenTermExtractor.formatHotwordsBuffer(phrases: hotwords)
            : ""
        queue.async { [self] in
            if let session { close(session) }
            let createdStream: OpaquePointer?
            if !hotwordsBuffer.isEmpty {
                createdStream = hotwordsBuffer.withCString { ptr in
                    SherpaOnnxCreateOnlineStreamWithHotwords(recognizer, ptr)
                } ?? SherpaOnnxCreateOnlineStream(recognizer)
            } else {
                createdStream = SherpaOnnxCreateOnlineStream(recognizer)
            }
            guard let stream = createdStream else {
                continuation.finish()
                return
            }
            session = Session(stream: stream, sampleRate: sampleRate, continuation: continuation)
        }
        return events
    }

    public func accept(samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard let session else { return }
            feed(samples, to: session)
            decodeReady(session)
            let segment = currentText(session)
            let preview = session.transcript.preview(with: segment)
            if !preview.isEmpty, preview != session.lastPreview {
                session.lastPreview = preview
                session.continuation.yield(.partial(preview))
            }
            // pipeline.py _xasr_feed: read the hypothesis, and at an endpoint
            // confirm it and reset (also when it is empty).
            guard SherpaOnnxOnlineStreamIsEndpoint(recognizer, session.stream) != 0 else { return }
            for event in session.transcript.endpoint(segment) {
                session.continuation.yield(event)
            }
            session.lastPreview = session.transcript.confirmed
            SherpaOnnxOnlineStreamReset(recognizer, session.stream)
        }
    }

    public func finish() async -> String {
        await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            queue.async { [self] in
                guard let session else {
                    done.resume(returning: "")
                    return
                }
                let padding = Int((Double(session.sampleRate) * configuration.tailPaddingSeconds).rounded())
                feed([Float](repeating: 0, count: padding), to: session)
                SherpaOnnxOnlineStreamInputFinished(session.stream)
                decodeReady(session)
                for event in session.transcript.finish(currentText(session)) {
                    session.continuation.yield(event)
                }
                let text = session.transcript.confirmed
                close(session)
                done.resume(returning: text)
            }
        }
    }

    // MARK: - Queue-confined helpers

    private func feed(_ samples: [Float], to session: Session) {
        samples.withUnsafeBufferPointer { buffer in
            SherpaOnnxOnlineStreamAcceptWaveform(
                session.stream, Int32(session.sampleRate), buffer.baseAddress, Int32(buffer.count))
        }
    }

    private func decodeReady(_ session: Session) {
        while SherpaOnnxIsOnlineStreamReady(recognizer, session.stream) != 0 {
            SherpaOnnxDecodeOnlineStream(recognizer, session.stream)
        }
    }

    private func currentText(_ session: Session) -> String {
        guard let result = SherpaOnnxGetOnlineStreamResult(recognizer, session.stream) else { return "" }
        // The official wrapper frees the C result in deinit.
        return SherpaOnnxOnlineRecognitionResult(result: result).text
    }

    private func close(_ session: Session) {
        session.continuation.finish()
        SherpaOnnxDestroyOnlineStream(session.stream)
        if self.session === session { self.session = nil }
    }
}
#endif
