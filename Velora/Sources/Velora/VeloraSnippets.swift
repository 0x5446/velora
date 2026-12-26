import Foundation

/// A user-defined voice text expansion rule: speaking `trigger` inserts `expansion`.
public struct VeloraSnippet: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var trigger: String
    public var expansion: String
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        trigger: String,
        expansion: String,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
        self.isEnabled = isEnabled
    }
}

/// Pure full-utterance matcher for voice snippets.
///
/// Normalizes whitespace, strips surrounding/trailing sentence punctuation
/// (`。`, `.`, `！`, `!`, `？`, `?`, `,`, `，`, `；`, `;`, `:`, `：`), and matches
/// case-insensitively so dictating "My Calendly." or "我的日历。" expands cleanly
/// without accidentally triggering mid-sentence.
public enum VeloraSnippetMatcher {
    private static let trimPunctuation = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".,!?;:。，！？；：\"'“”‘’()（）"))

    public static func normalizeTrigger(_ text: String) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed
            .trimmingCharacters(in: trimPunctuation)
            .lowercased()
    }

    /// Returns the first enabled snippet whose normalized trigger matches the
    /// normalized spoken utterance, or `nil` when no snippet matches.
    public static func match(
        utterance: String,
        snippets: [VeloraSnippet]
    ) -> VeloraSnippet? {
        let key = normalizeTrigger(utterance)
        guard !key.isEmpty else { return nil }
        return snippets.first { snippet in
            guard snippet.isEnabled else { return false }
            let expansion = snippet.expansion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expansion.isEmpty else { return false }
            return normalizeTrigger(snippet.trigger) == key
        }
    }
}

/// File-backed JSON store for voice snippets (`~/Library/Application Support/Velora/snippets.json`).
public final class VeloraSnippetStore: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.fileURL = appSupport
                .appendingPathComponent("Velora", isDirectory: true)
                .appendingPathComponent("snippets.json")
        }
    }

    public func load() -> [VeloraSnippet] {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL),
                  let decoded = try? JSONDecoder().decode([VeloraSnippet].self, from: data) else {
                return []
            }
            return decoded
        }
    }

    public func save(_ snippets: [VeloraSnippet]) throws {
        try lock.withLock {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snippets)
            try data.write(to: fileURL, options: .atomic)
        }
    }
}
