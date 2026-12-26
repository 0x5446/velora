import Foundation
import Testing
@testable import Velora

@Test("Hardware recommendation selects 4B + Qwen3 on 24GB+ Macs and 1.7B on <=16GB Macs")
func hardwareRecommendationTiers() {
    let rec32Zh = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 32 * (1 << 30),
        languagePreset: .zhEnBilingual
    )
    #expect(rec32Zh.polishProfile == .quality)
    #expect(rec32Zh.prefersQwenASR == true)
    #expect(rec32Zh.isLowMemoryMac == false)

    let rec16Zh = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 16 * (1 << 30),
        languagePreset: .zhEnBilingual
    )
    #expect(rec16Zh.polishProfile == .fast)
    #expect(rec16Zh.prefersQwenASR == false)
    #expect(rec16Zh.isLowMemoryMac == false)

    let rec16En = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 16 * (1 << 30),
        languagePreset: .english
    )
    #expect(rec16En.polishProfile == .fast)
    #expect(rec16En.prefersQwenASR == true)

    let rec8En = VeloraHardwareRecommendation.recommend(
        physicalMemoryBytes: 8 * (1 << 30),
        languagePreset: .english
    )
    #expect(rec8En.polishProfile == .fast)
    #expect(rec8En.prefersQwenASR == false)
    #expect(rec8En.isLowMemoryMac == true)
}

@Test("Language preset auto-detects zh vs en vs multilingual from locale")
func languagePresetDetection() {
    #expect(VeloraLanguagePreset.defaultPreset(preferredLanguages: ["zh-Hans-CN"]) == .zhEnBilingual)
    #expect(VeloraLanguagePreset.defaultPreset(preferredLanguages: ["en-US"]) == .english)
    #expect(VeloraLanguagePreset.defaultPreset(preferredLanguages: ["ja-JP"]) == .multilingual)
    #expect(VeloraLanguagePreset.english.defaultSourceLanguage == "en")
    #expect(VeloraLanguagePreset.zhEnBilingual.defaultSourceLanguage == "zh")
    #expect(VeloraLanguagePreset.multilingual.defaultSourceLanguage(preferredLanguages: ["ja-JP"]) == "ja")
    #expect(VeloraLanguagePreset.multilingual.defaultTargetLanguage(preferredLanguages: ["ja-JP"]) == "en")
    #expect(VeloraLanguagePreset.multilingual.defaultSourceLanguage(preferredLanguages: ["en-US"]) == "en")
    #expect(VeloraLanguagePreset.multilingual.defaultTargetLanguage(preferredLanguages: ["en-US"]) == "zh")

    let enSettings = VeloraRuntimeSettings.defaults(environment: [:], languagePreset: .english)
    #expect(enSettings.sourceLanguage == "en")
    #expect(enSettings.targetLanguage == "zh")
    #expect(enSettings.preferredInsertLanguage == "zh")

    let zhSettings = VeloraRuntimeSettings.defaults(environment: [:], languagePreset: .zhEnBilingual)
    #expect(zhSettings.sourceLanguage == "zh")
    #expect(zhSettings.targetLanguage == "en")
    #expect(zhSettings.preferredInsertLanguage == "en")
}

@Test("Starter hotwords preserve strict priority, deduplicate case-insensitively, and respect toggle")
func starterHotwordsPriorityAndDedup() {
    let merged = VeloraStarterHotwords.merged(
        userHotwords: ["MyBrand", "cursor"],
        screenTerms: ["Kubernetes", "CustomFlag"],
        includeStarterPack: true,
        limit: 8
    )
    #expect(merged.count == 8)
    #expect(merged[0] == "MyBrand")
    #expect(merged[1] == "cursor")
    #expect(merged[2] == "Kubernetes")
    #expect(merged[3] == "CustomFlag")
    // "Cursor" and "Kubernetes" from starter pack must not duplicate user/screen entries.
    let lowered = merged.map { $0.lowercased() }
    #expect(Set(lowered).count == lowered.count)

    let withoutStarter = VeloraStarterHotwords.merged(
        userHotwords: ["MyBrand"],
        screenTerms: ["CustomFlag"],
        includeStarterPack: false,
        limit: 20
    )
    #expect(withoutStarter == ["MyBrand", "CustomFlag"])
}

@Test("Voice snippet matcher handles punctuation, casing, disabled rules, and persistence")
func voiceSnippetMatchingAndStore() throws {
    let snippets = [
        VeloraSnippet(trigger: "my calendly", expansion: "https://cal.com/example", isEnabled: true),
        VeloraSnippet(trigger: "我的邮箱", expansion: "hello@example.com", isEnabled: true),
        VeloraSnippet(trigger: "disabled trigger", expansion: "should not fire", isEnabled: false),
    ]

    #expect(VeloraSnippetMatcher.match(utterance: "My Calendly.", snippets: snippets)?.expansion == "https://cal.com/example")
    #expect(VeloraSnippetMatcher.match(utterance: "  我的邮箱。 ", snippets: snippets)?.expansion == "hello@example.com")
    #expect(VeloraSnippetMatcher.match(utterance: "please send my calendly link", snippets: snippets) == nil)
    #expect(VeloraSnippetMatcher.match(utterance: "disabled trigger", snippets: snippets) == nil)

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("velora-snippets-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = VeloraSnippetStore(fileURL: tmp)
    try store.save(snippets)
    let loaded = store.load()
    #expect(loaded == snippets)
}
