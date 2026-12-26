import Foundation

/// Curated, high-signal developer and workplace proper nouns used strictly as
/// ASR hotword biasing candidates (never unconditional text replacement).
///
/// Every entry is multi-syllable or distinctive enough to avoid false-positive
/// acoustic hallucinations while improving out-of-the-box accuracy on technical
/// terms such as `Cursor`, `Claude`, `Kubernetes`, and `TypeScript`.
public enum VeloraStarterHotwords {
    public static let defaultsKey = "velora.hotwords.starterPack.enabled.v1"

    public static let curatedTerms: [String] = [
        "Velora",
        "Cursor",
        "Claude",
        "GitHub",
        "TypeScript",
        "JavaScript",
        "Python",
        "Swift",
        "SwiftUI",
        "Xcode",
        "Kubernetes",
        "Docker",
        "Postgres",
        "Redis",
        "GraphQL",
        "WebSocket",
        "gRPC",
        "Terraform",
        "Cloudflare",
        "Vercel",
        "Raycast",
        "Notion",
        "Linear",
        "Figma",
        "Slack",
        "Feishu",
        "OpenAI",
        "Anthropic",
        "Gemini",
        "Qwen",
        "Homebrew",
        "OAuth",
        "JSON",
        "SQLite",
        "Markdown",
        "Apple Silicon",
    ]

    /// Merges hotwords in strict priority order:
    /// 1. User dictionary hotwords (highest priority)
    /// 2. Live screen-context terms
    /// 3. Curated starter pack (when enabled)
    /// Deduplicates case-insensitively and caps at `limit`.
    public static func merged(
        userHotwords: [String],
        screenTerms: [String] = [],
        includeStarterPack: Bool,
        limit: Int
    ) -> [String] {
        guard limit > 0 else { return [] }
        var result: [String] = []
        var seen = Set<String>()

        func appendList(_ list: [String]) {
            for raw in list {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = trimmed.lowercased()
                guard seen.insert(key).inserted else { continue }
                result.append(trimmed)
                if result.count >= limit { return }
            }
        }

        appendList(userHotwords)
        if result.count < limit {
            appendList(screenTerms)
        }
        if includeStarterPack, result.count < limit {
            appendList(curatedTerms)
        }
        return result
    }
}
