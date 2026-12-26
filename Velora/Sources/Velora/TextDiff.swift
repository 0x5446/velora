import Foundation

/// Lightweight CJK + Latin token-level diff for comparing Raw ASR transcripts
/// against Polished output in History view and suggesting 1-click dictionary
/// entries.
public enum VeloraTextDiff {
    public struct Segment: Equatable, Sendable, Identifiable {
        public enum Kind: String, Equatable, Sendable {
            case equal
            case removed
            case added
        }

        public let id: Int
        public let kind: Kind
        public let text: String

        public init(id: Int, kind: Kind, text: String) {
            self.id = id
            self.kind = kind
            self.text = text
        }
    }

    public struct CorrectionPair: Equatable, Sendable {
        public let from: String
        public let to: String

        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    /// Computes coalesced equal/removed/added segments between `raw` and `polished`.
    /// Tokenizes into English words, single CJK characters, numbers, and whitespace/punctuation
    /// so bilingual zh-en diffs highlight exact terms without breaking words.
    public static func diff(raw: String, polished: String) -> [Segment] {
        if raw == polished {
            return raw.isEmpty ? [] : [Segment(id: 0, kind: .equal, text: raw)]
        }
        let a = tokenize(raw)
        let b = tokenize(polished)
        if a.count * b.count > 160_000 {
            // Very long text safeguard: coarse fallback
            var segs: [Segment] = []
            if !raw.isEmpty { segs.append(Segment(id: 0, kind: .removed, text: raw)) }
            if !polished.isEmpty { segs.append(Segment(id: segs.count, kind: .added, text: polished)) }
            return segs
        }

        let n = a.count
        let m = b.count
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if a[i] == b[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        var rawOps: [(Segment.Kind, String)] = []
        var i = 0
        var j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                rawOps.append((.equal, a[i]))
                i += 1
                j += 1
            } else if i < n, (j == m || dp[i + 1][j] >= dp[i][j + 1]) {
                rawOps.append((.removed, a[i]))
                i += 1
            } else {
                rawOps.append((.added, b[j]))
                j += 1
            }
        }

        // Coalesce adjacent segments of the same kind.
        var coalesced: [Segment] = []
        for (kind, token) in rawOps {
            if let last = coalesced.last, last.kind == kind {
                coalesced[coalesced.count - 1] = Segment(id: last.id, kind: kind, text: last.text + token)
            } else {
                coalesced.append(Segment(id: coalesced.count, kind: kind, text: token))
            }
        }
        return coalesced
    }

    /// Extracts likely term replacement pairs (removed span immediately followed
    /// by an added span, excluding pure punctuation/whitespace edits) so the
    /// History UI can pre-fill "Add to Dictionary" in one click.
    public static func suggestedDictionaryPairs(raw: String, polished: String) -> [CorrectionPair] {
        let segments = diff(raw: raw, polished: polished)
        var pairs: [CorrectionPair] = []
        var seen = Set<String>()
        var idx = 0
        while idx + 1 < segments.count {
            let cur = segments[idx]
            let next = segments[idx + 1]
            if cur.kind == .removed && next.kind == .added {
                let from = trimEdgePunctuation(cur.text)
                let to = trimEdgePunctuation(next.text)
                if isMeaningfulPair(from: from, to: to) {
                    let key = "\(from.lowercased())=>\(to.lowercased())"
                    if seen.insert(key).inserted {
                        pairs.append(CorrectionPair(from: from, to: to))
                    }
                }
                idx += 2
            } else {
                idx += 1
            }
        }
        return pairs
    }

    private static func isMeaningfulPair(from: String, to: String) -> Bool {
        guard !from.isEmpty, !to.isEmpty, from != to else { return false }
        guard from.count <= 32, to.count <= 32 else { return false }
        let hasAlphaOrHan: (String) -> Bool = { s in
            s.unicodeScalars.contains { scalar in
                CharacterSet.letters.contains(scalar) || (0x4E00...0x9FFF).contains(scalar.value)
            }
        }
        return hasAlphaOrHan(from) && hasAlphaOrHan(to)
    }

    private static func trimEdgePunctuation(_ text: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(CharacterSet(charactersIn: "，。！？；：、“”‘’（）【】《》、"))
        return text.trimmingCharacters(in: trimSet)
    }

    private static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        enum Bucket { case latin, digit, space, other }
        var bucket: Bucket?

        func flush() {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
            bucket = nil
        }

        for ch in text {
            guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
                flush()
                tokens.append(String(ch))
                continue
            }
            if (0x4E00...0x9FFF).contains(scalar.value) {
                flush()
                tokens.append(String(ch))
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if bucket != .space { flush(); bucket = .space }
                current.append(ch)
            } else if (0x30...0x39).contains(scalar.value) {
                if bucket != .digit && bucket != .latin { flush(); bucket = .digit }
                current.append(ch)
            } else if CharacterSet.letters.contains(scalar) || ch == "_" || ch == "-" || ch == "'" {
                if bucket != .latin && bucket != .digit { flush(); bucket = .latin }
                current.append(ch)
            } else {
                flush()
                tokens.append(String(ch))
            }
        }
        flush()
        return tokens
    }
}
