import Foundation

/// High-level language preset chosen in onboarding or settings so first-run
/// defaults match both English-primary global users and Chinese-English bilingual users.
public enum VeloraLanguagePreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case english
    case zhEnBilingual
    case multilingual

    public var id: String { rawValue }

    public static let defaultsKey = "velora.language.preset.v1"

    public static func defaultPreset(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> VeloraLanguagePreset {
        guard let first = preferredLanguages.first?.lowercased() else {
            return .english
        }
        if first.hasPrefix("zh") {
            return .zhEnBilingual
        }
        if first.hasPrefix("en") {
            return .english
        }
        return .multilingual
    }

    public func defaultSourceLanguage(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        switch self {
        case .english: return "en"
        case .zhEnBilingual: return "zh"
        case .multilingual:
            let primary = preferredLanguages.first.map(TranslationLanguageResolver.normalizedLanguage) ?? "en"
            return ["zh", "en", "ja", "ko", "fr", "de", "es"].contains(primary) ? primary : "en"
        }
    }

    public func defaultTargetLanguage(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        switch self {
        case .english: return "zh"
        case .zhEnBilingual: return "en"
        case .multilingual:
            return defaultSourceLanguage(preferredLanguages: preferredLanguages) == "en" ? "zh" : "en"
        }
    }

    public var defaultSourceLanguage: String {
        defaultSourceLanguage()
    }

    public var defaultTargetLanguage: String {
        defaultTargetLanguage()
    }
}

/// Configurable idle timeout after which Velora releases resident MLX GPU weights
/// to avoid competing with IDEs and browsers on 16 GB / 8 GB Macs.
public enum VeloraIdleUnloadPolicy: Int, CaseIterable, Identifiable, Sendable, Codable {
    case fiveMinutes = 300
    case tenMinutes = 600
    case thirtyMinutes = 1_800
    case never = 0

    public var id: Int { rawValue }

    public static let defaultsKey = "velora.speculativePolish.idleUnloadSeconds.v1"

    public static let defaultPolicy: VeloraIdleUnloadPolicy = .tenMinutes

    public var timeoutSeconds: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }
}

/// Deterministic RAM-tier and language-preset hardware recommendation.
public struct VeloraHardwareRecommendation: Equatable, Sendable {
    public var physicalMemoryGB: Int
    public var polishProfile: SpeculativePolishProfile
    /// True when pause-chunked Qwen3-ASR is recommended over streaming X-ASR.
    public var prefersQwenASR: Bool
    /// True on <= 12 GB Macs where keeping a 4B model resident would cause swap pressure.
    public var isLowMemoryMac: Bool

    public init(
        physicalMemoryGB: Int,
        polishProfile: SpeculativePolishProfile,
        prefersQwenASR: Bool,
        isLowMemoryMac: Bool
    ) {
        self.physicalMemoryGB = physicalMemoryGB
        self.polishProfile = polishProfile
        self.prefersQwenASR = prefersQwenASR
        self.isLowMemoryMac = isLowMemoryMac
    }

    public static func recommend(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        languagePreset: VeloraLanguagePreset = .defaultPreset()
    ) -> VeloraHardwareRecommendation {
        let gb = max(1, Int(physicalMemoryBytes / (1 << 30)))
        let isHighMemory = gb >= 24
        let isLowMemory = gb <= 12

        let polishProfile: SpeculativePolishProfile = isHighMemory ? .quality : .fast
        // On >=24 GB Macs, Qwen3-ASR 1.7B-4bit gives the strongest accuracy across
        // English, Chinese, and code-switching. On <=16 GB Macs, prefer Qwen3-ASR
        // (0.6B-8bit) for English / Multilingual users where zipformer zh-en is less
        // optimal, and lightweight streaming X-ASR (~150 MB) for zh-en bilingual users
        // unless they opt into Qwen3-ASR.
        let prefersQwenASR: Bool
        if isHighMemory {
            prefersQwenASR = true
        } else {
            prefersQwenASR = (languagePreset != .zhEnBilingual) && !isLowMemory
        }

        return VeloraHardwareRecommendation(
            physicalMemoryGB: gb,
            polishProfile: polishProfile,
            prefersQwenASR: prefersQwenASR,
            isLowMemoryMac: isLowMemory
        )
    }
}
