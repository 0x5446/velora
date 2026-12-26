import Foundation

/// Events a streaming recognizer emits while audio is still arriving.
public enum StreamingRecognizerEvent: Sendable, Equatable {
    /// Live in-progress transcript (confirmed text + current uncommitted tail),
    /// for HUD preview while speaking. May revise its tail until endpoint.
    case partial(String)
    /// The full confirmed transcript so far. Confirmed text is append-only:
    /// every value starts with the previous one.
    case confirmed(String)
    /// The recognizer detected an endpoint (trailing silence) and confirmed
    /// the segment before it. `seq` counts endpoints that added text,
    /// starting at 1; `text` is the full confirmed transcript.
    case endpoint(seq: Int, text: String)
}

/// Streaming speech recognition for one utterance at a time:
/// `start` → `accept`* → `finish`.
public protocol StreamingRecognizer: AnyObject, Sendable {
    /// Begins a new utterance and returns its event stream. `sampleRate` is
    /// the rate of every buffer later passed to `accept(samples:)`. Starting
    /// again abandons any utterance still open (its stream finishes).
    func start(sampleRate: Int) -> AsyncStream<StreamingRecognizerEvent>
    /// Queues mono float samples in [-1, 1]. Never blocks on decoding, so it
    /// is safe to call from an audio callback. Ignored when no utterance is open.
    func accept(samples: [Float])
    /// Ends input (key release), decodes the remainder and returns the final
    /// transcript. The event stream finishes after the last event.
    func finish() async -> String
}

/// Append-only transcript assembly shared by streaming recognizers.
///
/// Mirrors the speculative-dictation paper harness (pipeline.py
/// `_xasr_feed` / `join` / `clean`): each endpoint segment is stripped and
/// appended with `join`, the result is whitespace-collapsed with `clean`.
/// Spaces X-ASR puts after CJK punctuation ("交易， 就") are kept, as in the
/// harness — the polish model was trained on exactly that form.
public struct StreamingTranscript: Sendable, Equatable {
    public private(set) var confirmed = ""
    public private(set) var endpointCount = 0

    public init() {}

    /// The recognizer reached an endpoint; `segment` is the text decoded since
    /// its last reset. Empty segments confirm nothing and emit nothing.
    public mutating func endpoint(_ segment: String) -> [StreamingRecognizerEvent] {
        guard append(segment) else { return [] }
        endpointCount += 1
        return [.confirmed(confirmed), .endpoint(seq: endpointCount, text: confirmed)]
    }

    /// Input finished; `segment` is the remainder decoded after the last endpoint.
    /// Release is a commit, not a speculative trigger, so no endpoint event.
    public mutating func finish(_ segment: String) -> [StreamingRecognizerEvent] {
        append(segment) ? [.confirmed(confirmed)] : []
    }

    /// Live preview combining confirmed text with the current uncommitted tail.
    public func preview(with currentSegment: String) -> String {
        let trimmed = currentSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return confirmed }
        return Self.clean(Self.join(confirmed, trimmed))
    }

    private mutating func append(_ segment: String) -> Bool {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        confirmed = Self.clean(Self.join(confirmed, trimmed))
        return true
    }

    /// pipeline.py `join`: a space between segments when either side of the
    /// seam is ASCII (English words, digits, ASCII punctuation); CJK joins directly.
    public static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        return last.isASCII || first.isASCII ? a + " " + b : a + b
    }

    /// pipeline.py `clean`: collapse whitespace runs to one space and trim.
    public static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
