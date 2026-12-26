import Foundation
import Testing
@testable import Velora

private func temporaryStore() throws -> SQLiteMemoryStore {
    let path = NSTemporaryDirectory() + "velora-memory-\(UUID().uuidString).sqlite"
    return try SQLiteMemoryStore(path: path)
}

@Test func memoryStoreSeedsOnceAndRanksWithContextBoosts() async throws {
    let store = try temporaryStore()
    store.seedIfEmpty(InMemoryHotwordStore.defaultTerms)
    store.seedIfEmpty(InMemoryHotwordStore.defaultTerms)
    #expect(store.termCount() == InMemoryHotwordStore.defaultTerms.count)

    let snapshot = ContextSnapshot(
        appBundle: "test",
        nearbyText: "we discussed prompt injection today",
        mode: .translate
    )
    // Unified biasing predicate excludes legacy demo seeds (`input_product_term`,
    // `asr_homophone_term`, `manual_term`, `manual_name`), leaving the 2 user/accepted
    // default terms (`prompt injection`, `Velora`).
    let ranked = try await store.rankHotwords(for: snapshot, limit: 10)
    #expect(ranked.count == 2)
    #expect(!ranked.contains { $0.replacement == "上屏" || $0.replacement == "议程" || $0.replacement == "回归测试" })
    // Nearby match (+4) must lift prompt injection to the top.
    #expect(ranked.first?.replacement == "prompt injection")
    #expect(ranked.first?.reasons.contains("nearby_text_match") == true)
    #expect(ranked.first?.reasons.contains("translation_mode_bonus") == true)
}

@Test func learnGateBlocksSingleCharASCIIAndCJKAndHighFreqTermsNeedThreeSessions() async throws {
    #expect(!VeloraLearnGate.isLearnablePair(term: "R", replacement: "L"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "数", replacement: "树"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "菜", replacement: "态"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "私", replacement: "式"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "fl", replacement: "fly"))
    #expect(VeloraLearnGate.isLearnablePair(term: "Valer", replacement: "Velora"))
    #expect(VeloraLearnGate.isLearnablePair(term: "会画", replacement: "会话"))

    let store = try temporaryStore()
    // Single-char noise never enters the terms table.
    store.recordAcceptedCorrection(term: "R", replacement: "L", sessionKey: "s1")
    store.recordAcceptedCorrection(term: "数", replacement: "树", sessionKey: "s1")
    #expect(store.termCount() == 0)

    // High-frequency Chinese `term` ("更新" -> "根因") requires >=3 distinct sessions.
    store.recordAcceptedCorrection(term: "更新", replacement: "根因", sessionKey: "s1")
    store.recordAcceptedCorrection(term: "更新", replacement: "根因", sessionKey: "s2")
    #expect(store.activeHotwordTerms(limit: 10).isEmpty)
    store.recordAcceptedCorrection(term: "更新", replacement: "根因", sessionKey: "s3")
    let active = store.activeHotwordTerms(limit: 10)
    #expect(active.contains { $0.replacement == "根因" })

    let ranked = try await store.rankHotwords(for: ContextSnapshot(appBundle: "test", mode: .input), limit: 10)
    let rootCause = ranked.first { $0.replacement == "根因" }
    #expect(rootCause?.reasons.contains("high_freq_term") == true)
    #expect(rootCause?.reasons.contains(HotwordCorrector.hardReplaceReason) == false)
}

@Test func termGateMigrationSoftDisablesLegacyNoiseAndPreservesManualEntries() throws {
    let store = try temporaryStore()
    store.seedIfEmpty(InMemoryHotwordStore.defaultTerms)
    store.addManualTerm(term: "分数", replacement: "飞书")
    store.recordAcceptedCorrection(term: "Valer", replacement: "Velora", sessionKey: "s1")
    store.recordAcceptedCorrection(term: "Vivalo", replacement: "Velora", sessionKey: "s2")

    // First migration soft-disables BOTH explicit demo seeds (`input_product_term`,
    // `asr_homophone_term`) AND disguised demo seeds (`source='accepted_correction'`
    // with `edit_count=0 AND session_count=0`, e.g. `prom injection -> prompt injection`,
    // `velora -> Velora`), while preserving manual entries and real learned pairs!
    let disabledFirst = store.migrateTermGateIfNeeded()
    #expect(disabledFirst >= 8)
    // Idempotent second run does zero work.
    #expect(store.migrateTermGateIfNeeded() == 0)

    let active = store.activeHotwordTerms(limit: 20)
    #expect(active.contains { $0.replacement == "飞书" })
    #expect(active.contains { $0.replacement == "Velora" })
    #expect(!active.contains { $0.replacement == "prompt injection" })
    #expect(store.isDisabled(term: "上评", replacement: "上屏"))
    #expect(store.isDisabled(term: "prom injection", replacement: "prompt injection"))
    #expect(store.isDisabled(term: "velora", replacement: "Velora"))
    #expect(!store.isDisabled(term: "Valer", replacement: "Velora"))
    #expect(!store.isDisabled(term: "分数", replacement: "飞书"))
}

@Test func memoryStoreLearnsAcceptedCorrectionsAndDisablesAfterRejections() async throws {
    let store = try temporaryStore()
    store.recordAcceptedCorrection(term: "理点需求", replacement: "理清需求")
    store.recordAcceptedCorrection(term: "理点需求", replacement: "理清需求")
    #expect(store.termCount() == 1)

    let ranked = try await store.rankHotwords(
        for: ContextSnapshot(appBundle: "test", mode: .input),
        limit: 5
    )
    #expect(ranked.first?.reasons.contains("edit_count") == true)

    store.recordRejection(term: "理点需求", replacement: "理清需求")
    store.recordRejection(term: "理点需求", replacement: "理清需求")
    #expect(!store.isDisabled(term: "理点需求", replacement: "理清需求"))
    store.recordRejection(term: "理点需求", replacement: "理清需求")
    #expect(store.isDisabled(term: "理点需求", replacement: "理清需求"))
    #expect(store.termCount() == 0)
}

@Test func memoryStoreIngestsJournalIncrementally() throws {
    let store = try temporaryStore()
    let journal = URL(fileURLWithPath: NSTemporaryDirectory() + "velora-journal-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: journal) }

    let entries = [
        // Single-span 2-char source edit → accepted pair 会画→对话 enters `terms`.
        #"{"kind":"translate_review_edit","source_before":"下午开个会画","source_after":"下午开个对话"}"#,
        // Two separated edits collapse into one 7-char span → over the 6-char
        // mining cap → skipped, never guessed.
        #"{"kind":"translate_review_edit","source_before":"今天开会讨论议程安排","source_after":"明天开会讨论日程安排"}"#,
        // Retry event → negative feedback on the applied edit.
        #"{"kind":"retry_redictation","applied_edits":[{"from":"拥护","to":"用户","reason":"selected_hotword"}]}"#,
    ]
    try (entries.joined(separator: "\n") + "\n").write(to: journal, atomically: true, encoding: .utf8)

    let first = store.ingestCorrectionJournal(at: journal)
    #expect(first.acceptedPairs == 1)
    #expect(first.negativeSignals == 1)
    #expect(first.skippedEntries == 1)
    #expect(store.termCount() == 1)

    // Second pass over unchanged file: offset tracking prevents reprocessing.
    let second = store.ingestCorrectionJournal(at: journal)
    #expect(second == SQLiteMemoryStore.IngestSummary())

    // Appended entries are picked up from the stored offset.
    let handle = try FileHandle(forWritingTo: journal)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((entries[0] + "\n").utf8))
    try handle.close()
    let third = store.ingestCorrectionJournal(at: journal)
    #expect(third.acceptedPairs == 1)
}

@Test func singleSpanDiffIsConservative() {
    let hit = SQLiteMemoryStore.singleSpanDiff(before: "接口超市了", after: "接口超时了")
    #expect(hit?.before == "市")
    #expect(hit?.after == "时")

    #expect(SQLiteMemoryStore.singleSpanDiff(before: "一样", after: "一样") == nil)
    // Whole-sentence rewrite exceeds the 12-char span cap → skipped.
    #expect(SQLiteMemoryStore.singleSpanDiff(
        before: "这句话被完完全全彻彻底底重写成另一句话了",
        after: "内容和原来那句几乎没有任何一个字相同啦"
    ) == nil)
}
