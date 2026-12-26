import Foundation
import Testing
@testable import Velora

// MARK: - Pinyin domain

@Test func pinyinLatinizationAndDistance() {
    #expect(VeloraPinyin.latinized("超时") == "chaoshi")
    #expect(VeloraPinyin.distance("超市", "超时") == 0)
    #expect(VeloraPinyin.isNearHomophone("文当", "文档"))
    #expect(VeloraPinyin.isNearHomophone("疑程", "议程"))
    // Different sounds must not pass: near-homophone is the asr_fix gate.
    #expect(!VeloraPinyin.isNearHomophone("方案", "预算"))
    // Latin text passes through: their/there are near, apple/window are not.
    #expect(VeloraPinyin.isNearHomophone("their", "there"))
    #expect(!VeloraPinyin.isNearHomophone("apple", "window"))
}

// MARK: - Edit spans

@Test func editSpansFindSingleSubstitution() {
    let spans = VeloraEditAnalyzer.editSpans(before: "接口超市了", after: "接口超时了")
    #expect(spans.count == 1)
    #expect(spans.first?.before == "市")
    #expect(spans.first?.after == "时")
}

@Test func editSpansBridgeSingleUnchangedCharacter() {
    // 反回接果 → 返回结果: two sound-alike misrecognitions separated by an
    // unchanged 回/果 must merge into ONE logical edit, not confetti.
    let spans = VeloraEditAnalyzer.editSpans(before: "反回接果", after: "返回结果")
    #expect(spans.count == 1)
    #expect(spans.first?.before.contains("反") == true)
    #expect(spans.first?.after.contains("返") == true)
}

@Test func editSpansSeparateDistantEdits() {
    let spans = VeloraEditAnalyzer.editSpans(
        before: "把超市参数发给张三看一下",
        after: "把超时参数发给章衫看一下"
    )
    #expect(spans.count == 2)
}

// MARK: - Classification

@Test func analyzeClassifiesHomophoneFixAsASRFix() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "接口超市了需要重试",
        userFinal: "接口超时了需要重试"
    )
    #expect(!analysis.isRewrite)
    #expect(analysis.blocks.count == 1)
    #expect(analysis.blocks.first?.kind == .asrFix)
    #expect(analysis.blocks.first?.before == "市")
    #expect(analysis.blocks.first?.after == "时")
}

@Test func analyzeClassifiesPureInsertionAsContent() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "明天开会",
        userFinal: "明天上午开会"
    )
    #expect(analysis.blocks.count == 1)
    #expect(analysis.blocks.first?.kind == .content)
}

@Test func analyzeClassifiesNumericFormattingAsStyle() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "下午三点碰一下",
        userFinal: "下午3点碰一下"
    )
    #expect(analysis.blocks.allSatisfy { $0.kind == .style })
}

@Test func analyzeDetectsRevertedHotword() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "用户都很支持这个方案",
        userFinal: "拥护都很支持这个方案",
        appliedEdits: [TextEdit(from: "拥护", to: "用户", reason: "selected_hotword", confidence: 0.9)]
    )
    #expect(analysis.blocks.first?.kind == .revertedHotword)
}

@Test func analyzeTreatsHeavyRewriteAsNoSignal() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "今天天气不错我们出去走走吧",
        userFinal: "会议纪要已经发到群里请大家确认"
    )
    #expect(analysis.isRewrite)
    #expect(!analysis.blocks.contains { $0.kind == .asrFix })
}

@Test func analyzeCapturesPunctuationChurnAsStyle() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "好的，明天见。",
        userFinal: "好的，明天见！"
    )
    #expect(analysis.blocks.count == 1)
    #expect(analysis.blocks.first?.kind == .style)
    #expect(analysis.blocks.first?.before == "。")
    #expect(analysis.blocks.first?.after == "！")
}

@Test func analyzeCapturesInsertedLineBreakAsStyle() {
    let analysis = VeloraEditAnalyzer.analyze(
        inserted: "第一点。第二点。",
        userFinal: "第一点。\n第二点。"
    )
    #expect(analysis.blocks.count == 1)
    #expect(analysis.blocks.first?.kind == .style)
    #expect(analysis.blocks.first?.before == "")
    #expect(analysis.blocks.first?.after == "\n")
}

// MARK: - Learn gate

@Test func learnGateBansStopwordsDigitsAndLongSpans() {
    #expect(VeloraLearnGate.isLearnablePair(term: "超市", replacement: "超时"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "的", replacement: "地"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "我们", replacement: "沃门"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "v2版本", replacement: "威二版本"))
    #expect(!VeloraLearnGate.isLearnablePair(term: "这是一个很长的跨度", replacement: "这是一个很长的跨读"))
}

// MARK: - Span anchoring

@Test func spanAnchorExtractsEditedSpanViaContext() {
    let baseline = "会前准备：这里是我们插入的听写内容。会后跟进事项。"
    let inserted = "这里是我们插入的听写内容。"
    let spanStart = 5
    // The user fixed one character inside the span; surrounding text intact.
    let updated = "会前准备：这里是我们插入的听写內容。会后跟进事项。"
    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: baseline,
        spanStart: spanStart,
        spanLength: inserted.count,
        updated: updated
    )
    #expect(extraction?.span == "这里是我们插入的听写內容。")
}

@Test func spanAnchorHandlesInsertionAtDocumentEnd() {
    let baseline = "已有内容。新插入的句子"
    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: baseline,
        spanStart: 5,
        spanLength: 6,
        updated: "已有内容。新插入的句子改了尾巴"
    )
    #expect(extraction?.span == "新插入的句子改了尾巴")
}

@Test func spanAnchorWholeFieldWhenSpanIsEverything() {
    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: "整段就是插入内容",
        spanStart: 0,
        spanLength: 8,
        updated: "整段就是插入內容"
    )
    #expect(extraction?.span == "整段就是插入內容")
}

@Test func spanAnchorPicksCorrectSpanWhenPrefixRepeatsAfterSpan() {
    // The 16-char prefix context before the span also appears AFTER it. Naive
    // last-occurrence anchoring would pick the trailing copy and miss the span;
    // pair-solving by gap length must select the real one.
    let baseline = "请参考下面的说明开始操作插入的正文内容请参考下面的说明结束"
    let inserted = "插入的正文内容"
    let spanStart = baseline.distance(
        from: baseline.startIndex,
        to: baseline.range(of: inserted)!.lowerBound
    )
    let updated = "请参考下面的说明开始操作插入的正文內容请参考下面的说明结束"
    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: baseline,
        spanStart: spanStart,
        spanLength: inserted.count,
        updated: updated
    )
    #expect(extraction?.span == "插入的正文內容")
}

@Test func spanAnchorSurvivesEditsBeforeTheSpan() {
    // Offsets drift when the user edits text ABOVE the span; anchors survive.
    let baseline = "第一段落写了一些别的东西。插入的内容在这里。结尾。"
    let updated = "第一段落被用户大改特改过了，完全不同。插入的内容在这里没变。结尾。"
    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: baseline,
        spanStart: 13,
        spanLength: 9,
        updated: updated
    )
    #expect(extraction?.span.contains("插入的内容在这里") == true)
}

// MARK: - Memory store promotion gate

private func temporaryPromotionStore() throws -> SQLiteMemoryStore {
    let path = NSTemporaryDirectory() + "velora-memory-promo-\(UUID().uuidString).sqlite"
    return try SQLiteMemoryStore(path: path)
}

@Test func learnedPairStaysCandidateUntilSecondSession() async throws {
    let store = try temporaryPromotionStore()
    let snapshot = ContextSnapshot(appBundle: "test", mode: .input)

    store.recordAcceptedCorrection(term: "超市", replacement: "超时", sessionKey: "s1")
    var ranked = try await store.rankHotwords(for: snapshot, limit: 5)
    #expect(ranked.isEmpty)

    // Same session again: still one session — stays a candidate.
    store.recordAcceptedCorrection(term: "超市", replacement: "超时", sessionKey: "s1")
    ranked = try await store.rankHotwords(for: snapshot, limit: 5)
    #expect(ranked.isEmpty)

    // Second distinct session clears the gate.
    store.recordAcceptedCorrection(term: "超市", replacement: "超时", sessionKey: "s2")
    ranked = try await store.rankHotwords(for: snapshot, limit: 5)
    #expect(ranked.first?.term == "超市")
}

@Test func legacyNilSessionKeepsImmediatePromotion() async throws {
    let store = try temporaryPromotionStore()
    store.recordAcceptedCorrection(term: "理点需求", replacement: "理清需求")
    let ranked = try await store.rankHotwords(
        for: ContextSnapshot(appBundle: "test", mode: .input),
        limit: 5
    )
    #expect(ranked.first?.term == "理点需求")
}

@Test func ingestPostInsertEditBlocks() async throws {
    let store = try temporaryPromotionStore()
    let journal = URL(fileURLWithPath: NSTemporaryDirectory() + "velora-journal-pie-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: journal) }

    let entries = [
        #"{"kind":"insertion","session_id":"a","asr_text":"x","polished_text":"y","final_text":"y"}"#,
        #"{"kind":"post_insert_edit","session_id":"a","lang":"zh","edit_blocks":[{"type":"asr_fix","before":"超市","after":"超时"},{"type":"reverted_hotword","before":"用户","after":"拥护"},{"type":"style","before":"，","after":"。"}]}"#,
        #"{"kind":"post_insert_edit","session_id":"b","lang":"zh","edit_blocks":[{"type":"asr_fix","before":"超市","after":"超时"}]}"#,
    ]
    try (entries.joined(separator: "\n") + "\n").write(to: journal, atomically: true, encoding: .utf8)

    let summary = store.ingestCorrectionJournal(at: journal)
    #expect(summary.acceptedPairs == 2)
    #expect(summary.negativeSignals == 1)

    // Two distinct sessions → promoted and rankable.
    let ranked = try await store.rankHotwords(
        for: ContextSnapshot(appBundle: "test", mode: .input),
        limit: 5
    )
    #expect(ranked.contains { $0.term == "超市" && $0.replacement == "超时" })
}

@Test func laterPostInsertEditForSameSessionWins() async throws {
    // Session s1: first the user makes an asr_fix, then (lazy re-diff, same
    // session, later in the file) reverts it. Only the LAST event should apply,
    // so no 超市→超时 pair should be learned.
    let store = try temporaryPromotionStore()
    let journal = URL(fileURLWithPath: NSTemporaryDirectory() + "velora-journal-latest-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: journal) }
    let entries = [
        #"{"kind":"post_insert_edit","session_id":"s1","lang":"zh","edit_blocks":[{"type":"asr_fix","before":"超市","after":"超时"}]}"#,
        #"{"kind":"post_insert_edit","session_id":"s1","lang":"zh","edit_blocks":[]}"#,
        // A different session confirms the pair once — not enough on its own.
        #"{"kind":"post_insert_edit","session_id":"s2","lang":"zh","edit_blocks":[{"type":"asr_fix","before":"超市","after":"超时"}]}"#,
    ]
    try (entries.joined(separator: "\n") + "\n").write(to: journal, atomically: true, encoding: .utf8)

    store.ingestCorrectionJournal(at: journal)
    // s1's asr_fix was superseded by its empty re-diff, so only s2 contributed:
    // one session, below the 2-session gate → not promoted → not ranked.
    let ranked = try await store.rankHotwords(for: ContextSnapshot(appBundle: "t", mode: .input), limit: 5)
    #expect(!ranked.contains { $0.term == "超市" })
}

@Test func translateTargetEditsDoNotEnterHotwordTable() throws {
    // Target-side (translated) edits must NOT be mined into `terms` — only the
    // source-language multi-char edit is a hotword candidate; 1-char diffs stay
    // in `correction_examples` only.
    let store = try temporaryPromotionStore()
    let journal = URL(fileURLWithPath: NSTemporaryDirectory() + "velora-journal-tgt-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: journal) }
    let entries = [
        #"{"kind":"translate_review_edit","language_pair":"zh-en","source_before":"开个会画","source_after":"开个对话","target_before":"reviewthe aganda","target_after":"review the agenda"}"#,
        #"{"kind":"translate_review_edit","language_pair":"zh-en","source_before":"过一遍疑程","source_after":"过一遍议程","target_before":"reviewthe aganda","target_after":"review the agenda"}"#,
    ]
    try (entries.joined(separator: "\n") + "\n").write(to: journal, atomically: true, encoding: .utf8)

    let summary = store.ingestCorrectionJournal(at: journal)
    #expect(summary.acceptedPairs == 2)
    let terms = store.listTerms()
    #expect(terms.contains { $0.term == "会画" && $0.replacement == "对话" })
    // 1-char source diff (`疑→议`) stays out of standalone `terms` while still
    // recording sentence context in `correction_examples`.
    #expect(!terms.contains { $0.term == "疑" && $0.replacement == "议" })
    #expect(!terms.contains { $0.replacement.contains("agenda") })
    #expect(store.recentCorrectionExamples(limit: 10).contains { $0.beforeSpan == "疑" && $0.afterSpan == "议" })
}

@Test func migrationPreservesExistingLearnedTermsAsPromoted() throws {
    // A store created fresh has the new columns; reopening the same file must
    // not fail and must keep terms rankable.
    let path = NSTemporaryDirectory() + "velora-memory-migrate-\(UUID().uuidString).sqlite"
    let first = try SQLiteMemoryStore(path: path)
    first.recordAcceptedCorrection(term: "文当", replacement: "文档")
    let reopened = try SQLiteMemoryStore(path: path)
    #expect(reopened.termCount() == 1)
}

@Test func dictionaryManagementAPIs() throws {
    let store = try temporaryPromotionStore()
    store.recordAcceptedCorrection(term: "超市", replacement: "超时")
    store.recordAcceptedCorrection(term: "文当", replacement: "文档")

    var terms = store.listTerms()
    #expect(terms.count == 2)
    #expect(terms.allSatisfy { $0.isAutoLearned })

    store.setTermDisabled(term: "超市", replacement: "超时", disabled: true)
    terms = store.listTerms()
    #expect(terms.first { $0.term == "超市" }?.disabled == true)

    store.removeTerm(term: "文当", replacement: "文档")
    #expect(store.listTerms().count == 1)
}

// MARK: - Terminal grid hard-wrap handling

/// Re-wraps text into fixed-width rows the way a terminal grid renders it —
/// hard \n injected mid-span, breakpoints shifting as content changes.
private func gridWrapped(_ text: String, width: Int) -> String {
    var rows: [String] = []
    var current = ""
    for ch in text {
        current.append(ch)
        if current.count == width {
            rows.append(current)
            current = ""
        }
    }
    if !current.isEmpty {
        rows.append(current)
    }
    return rows.joined(separator: "\n")
}

@Test func hardWrapStripRemovesNewlinesAndCarriageReturns() {
    #expect(VeloraSpanAnchor.strippingHardWraps("ab\ncd\r\nef") == "abcdef")
    #expect(VeloraSpanAnchor.strippingHardWraps("无换行") == "无换行")
}

@Test func hardWrapStripDropsRowTailPaddingButKeepsContentSpaces() {
    // iTerm2 (probed 2026-07-07): CJK double-width chars leave a one-column
    // gap at the row end, rendered as trailing space(s) before the newline.
    #expect(VeloraSpanAnchor.strippingHardWraps("中文行尾 \n继续") == "中文行尾继续")
    #expect(VeloraSpanAnchor.strippingHardWraps("双空格  \n继续") == "双空格继续")
    // Interior spaces are content and must survive.
    #expect(VeloraSpanAnchor.strippingHardWraps("How old\nare you") == "How oldare you")
    #expect(VeloraSpanAnchor.strippingHardWraps("a b c") == "a b c")
}

@Test func wrappedTerminalSpanLocatesAndDiffsAfterRewrap() {
    // The exact scenario that failed live in iTerm2 (2026-07-07): a dictated
    // sentence longer than one terminal row. The grid injects \n inside the
    // span, so an exact match on the raw value can never hit — capture must
    // fall back to wrap-stripped space, and the whole observation (baseline,
    // updated reads, diff) then runs there.
    let inserted = "所以现在终端这边也可以去记录这个商品文字的修改了呗。"
    let baselineGrid = "prompt> " + gridWrapped(inserted, width: 10)

    // Raw grid: exact match fails (this is what broke the live capture).
    #expect(baselineGrid.range(of: inserted) == nil)

    // Wrap-stripped: match succeeds — mirrors tryCapture's fallback.
    let baseline = VeloraSpanAnchor.strippingHardWraps(baselineGrid)
    let range = baseline.range(of: inserted, options: [.backwards])
    #expect(range != nil)
    guard let range else { return }
    let spanStart = baseline.distance(from: baseline.startIndex, to: range.lowerBound)

    // The user fixes the ASR near-homophone (商品 → 上屏); the grid re-wraps
    // at a different width, moving every break point.
    let edited = inserted.replacingOccurrences(of: "商品", with: "上屏")
    let updatedGrid = "prompt> " + gridWrapped(edited, width: 13)
    let updated = VeloraSpanAnchor.strippingHardWraps(updatedGrid)

    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: baseline,
        spanStart: spanStart,
        spanLength: inserted.count,
        updated: updated
    )
    #expect(extraction?.span == edited)

    // And the diff classifies it as the hotword candidate it is.
    let analysis = VeloraEditAnalyzer.analyze(inserted: inserted, userFinal: edited, appliedEdits: [])
    let fix = analysis.blocks.first { $0.kind == .asrFix }
    #expect(fix?.before == "商品")
    #expect(fix?.after == "上屏")
}

@Test func wrappedSpanSurvivesPhantomNewlineFreeDiff() {
    // Even when nothing was edited, comparing stripped baseline against a
    // re-wrapped-then-stripped read must be a clean no-op — phantom newlines
    // must never surface as content edits.
    let inserted = "测试一段会被终端折行的比较长的中文句子内容。"
    let a = VeloraSpanAnchor.strippingHardWraps(gridWrapped(inserted, width: 7))
    let b = VeloraSpanAnchor.strippingHardWraps(gridWrapped(inserted, width: 11))
    #expect(a == b)
    #expect(a == inserted)
}

/// Renders text the way iTerm2's accessibility buffer does (probed live
/// 2026-07-07): every double-width CJK char is followed by a U+0000 filler
/// for its second cell, rows are hard-wrapped and may carry tail padding.
private func iTermGrid(_ text: String, width: Int) -> String {
    var cells = ""
    for ch in text {
        cells.append(ch)
        if ch.unicodeScalars.first.map({ $0.value > 0x2E7F }) == true {
            cells.append("\0")
        }
    }
    return gridWrapped(cells, width: width)
}

@Test func hardWrapStripRemovesITermDoubleWidthNULFillers() {
    let inserted = "正常听写不用特意配合"
    let grid = iTermGrid("提示> " + inserted, width: 9)
    // Raw and even whitespace-free matching fail on the NUL-riddled grid —
    // this is exactly why iTerm2 Chinese captures never armed.
    #expect(!grid.contains(inserted))
    // Wrap-strip now drops the fillers too, so the span matches again.
    let stripped = VeloraSpanAnchor.strippingHardWraps(grid)
    #expect(stripped.contains(inserted))
}

@Test func iTermNULGridSpanExtractsAndClassifiesAfterEdit() {
    // The live 2026-07-07 iTerm2 failure: a CJK sentence pasted into the
    // Claude Code input box, hand-fixed (near-homophone), then re-rendered
    // by the grid. 会画→会话 share pinyin (huìhuà) — a true asr_fix.
    let inserted = "新开的会画，看看这个问题还存不存在。"
    let baselineGrid = iTermGrid("> " + inserted, width: 11)
    let baseline = VeloraSpanAnchor.strippingHardWraps(baselineGrid)
    guard let range = baseline.range(of: inserted, options: [.backwards]) else {
        Issue.record("span must locate in stripped space")
        return
    }
    let spanStart = baseline.distance(from: baseline.startIndex, to: range.lowerBound)

    let edited = inserted.replacingOccurrences(of: "会画", with: "会话")
    let updated = VeloraSpanAnchor.strippingHardWraps(iTermGrid("> " + edited, width: 13))
    let extraction = VeloraSpanAnchor.extractSpan(
        baseline: baseline,
        spanStart: spanStart,
        spanLength: inserted.count,
        updated: updated
    )
    #expect(extraction?.span == edited)
    let analysis = VeloraEditAnalyzer.analyze(inserted: inserted, userFinal: edited, appliedEdits: [])
    // singleSpanDiff trims the shared 会 — the learned pair is 画→话.
    let fix = analysis.blocks.first { $0.kind == .asrFix }
    #expect(fix?.before == "画")
    #expect(fix?.after == "话")
}

// MARK: - Manual dictionary editing

@Test func manualTermIsActiveImmediatelyAndUpserts() async throws {
    let store = try temporaryPromotionStore()
    store.addManualTerm(term: "薇拉", replacement: "Velora")
    let ranked = try await store.rankHotwords(for: ContextSnapshot(appBundle: "t", mode: .input), limit: 5)
    #expect(ranked.contains { $0.term == "薇拉" })

    // Re-adding a disabled pair re-enables it instead of duplicating.
    store.setTermDisabled(term: "薇拉", replacement: "Velora", disabled: true)
    store.addManualTerm(term: "薇拉", replacement: "Velora")
    let terms = store.listTerms()
    #expect(terms.filter { $0.term == "薇拉" }.count == 1)
    #expect(terms.first { $0.term == "薇拉" }?.disabled == false)
    // Rejected inputs: empty side, identity pair.
    store.addManualTerm(term: " ", replacement: "x")
    store.addManualTerm(term: "same", replacement: "same")
    #expect(store.listTerms().count == 1)
}

@Test func updateTermMovesPairAndMergesOnCollision() throws {
    let store = try temporaryPromotionStore()
    store.recordAcceptedCorrection(term: "会画", replacement: "对话")
    store.updateTerm(term: "会画", replacement: "对话", newTerm: "会画", newReplacement: "会话")

    var terms = store.listTerms()
    #expect(terms.count == 1)
    #expect(terms.first?.replacement == "会话")
    // Editing is deliberate: the pair is active even if it was a candidate.
    #expect(terms.first?.promoted == true)

    // Collision merges: editing another pair onto 会画→会话 keeps one row.
    store.addManualTerm(term: "绘画", replacement: "绘图")
    store.updateTerm(term: "绘画", replacement: "绘图", newTerm: "会画", newReplacement: "会话")
    terms = store.listTerms()
    #expect(terms.count == 1)
    #expect(terms.first?.term == "会画")
}

// MARK: - Contextual-by-default correction channels

@Test func hotwordCorrectorOnlyAppliesHardTerms() {
    let contextual = HotwordCandidate(term: "拥护", replacement: "用户", score: 8, reasons: ["memory_term"])
    let hard = HotwordCandidate(
        term: "薇拉", replacement: "Velora", score: 8,
        reasons: ["memory_term", HotwordCorrector.hardReplaceReason]
    )
    let result = HotwordCorrector.correct(text: "大家都拥护薇拉这个方案", hotwords: [contextual, hard])
    // The legitimate word 拥护 must survive; only the explicit hard pair applies.
    #expect(result.correctedText == "大家都拥护Velora这个方案")
    #expect(result.edits.count == 1)
}

@Test func rankHotwordsMarksHardTermsAndUIRoundTripsApplyMode() async throws {
    let store = try temporaryPromotionStore()
    store.addManualTerm(term: "薇拉", replacement: "Velora")
    var ranked = try await store.rankHotwords(for: ContextSnapshot(appBundle: "t", mode: .input), limit: 5)
    // Default is contextual — no hard marker anywhere.
    #expect(ranked.allSatisfy { !$0.reasons.contains(HotwordCorrector.hardReplaceReason) })

    store.setTermApplyMode(term: "薇拉", replacement: "Velora", hard: true)
    ranked = try await store.rankHotwords(for: ContextSnapshot(appBundle: "t", mode: .input), limit: 5)
    #expect(ranked.first { $0.term == "薇拉" }?.reasons.contains(HotwordCorrector.hardReplaceReason) == true)
    #expect(store.listTerms().first { $0.term == "薇拉" }?.hardReplace == true)
}

@Test func correctionExamplesIngestRetrieveAndSelectByPinyin() throws {
    let store = try temporaryPromotionStore()
    let journal = URL(fileURLWithPath: NSTemporaryDirectory() + "velora-journal-ex-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: journal) }
    let entry = #"{"kind":"post_insert_edit","session_id":"s1","lang":"zh","inserted_text":"新开的会画，看看这个问题还存不存在。","user_final_span":"新开的会话，看看这个问题还存不存在。","edit_blocks":[{"type":"asr_fix","before":"会画","after":"会话"}]}"#
    try (entry + "\n").write(to: journal, atomically: true, encoding: .utf8)
    _ = store.ingestCorrectionJournal(at: journal)

    let examples = store.recentCorrectionExamples(limit: 10)
    #expect(examples.count == 1)
    #expect(examples.first?.beforeSpan == "会画")
    #expect(examples.first?.pinyinKey == VeloraPinyin.latinized("会画"))

    // The schema backfill and incremental ingest may both see the same event;
    // the projection must remain idempotent across future launches.
    _ = store.ingestCorrectionJournal(at: journal)
    #expect(store.recentCorrectionExamples(limit: 10).count == 1)

    // Selection: sound present in the utterance → included; absent → not.
    let hit = OllamaTextIntelligenceEngine.relevantCorrectionExamples(text: "再开一个会画确认一下", examples: examples)
    #expect(hit.contains("会话"))
    let miss = OllamaTextIntelligenceEngine.relevantCorrectionExamples(text: "明天上午发布版本", examples: examples)
    #expect(miss.isEmpty)
}

@Test func correctionExampleWindowKeepsSpanVisible() {
    let long = String(repeating: "前", count: 100) + "目标词" + String(repeating: "后", count: 100)
    let window = SQLiteMemoryStore.windowed(long, around: "目标词", limit: 60)
    #expect(window.count == 60)
    #expect(window.contains("目标词"))
}

@Test func analyzeExtractsFullASCIIBrandAndTechWordsAsASRFix() {
    let velora1 = VeloraEditAnalyzer.analyze(
        inserted: "所以现在是最新版的 Valer，对吗？",
        userFinal: "所以现在是最新版的 Velora，对吗？"
    )
    #expect(velora1.blocks.contains { $0.kind == .asrFix && $0.before == "Valer" && $0.after == "Velora" })

    let velora2 = VeloraEditAnalyzer.analyze(
        inserted: "所以现在是最新版的 Vivalo，对吗？",
        userFinal: "所以现在是最新版的 Velora，对吗？"
    )
    #expect(velora2.blocks.contains { $0.kind == .asrFix && $0.before == "Vivalo" && $0.after == "Velora" })

    let typeless = VeloraEditAnalyzer.analyze(
        inserted: "我用 Typeles 录了一段话",
        userFinal: "我用 Typeless 录了一段话"
    )
    #expect(typeless.blocks.contains { $0.kind == .asrFix && $0.before == "Typeles" && $0.after == "Typeless" })

    let longTech = VeloraEditAnalyzer.analyze(
        inserted: "我在用 Antigravit 写代码",
        userFinal: "我在用 Antigravity 写代码"
    )
    #expect(longTech.blocks.contains { $0.kind == .asrFix && $0.before == "Antigravit" && $0.after == "Antigravity" })
}

@Test func promotionAggregatesDifferentMishearingsForSameTarget() throws {
    let store = try temporaryPromotionStore()
    store.recordAcceptedCorrection(term: "Valer", replacement: "Velora", sessionKey: "s1")
    #expect(store.activeHotwordTerms(limit: 10).isEmpty)

    // Different ASR misspelling for the SAME target word in a second session must promote!
    store.recordAcceptedCorrection(term: "Vivalo", replacement: "Velora", sessionKey: "s2")
    let active = store.activeHotwordTerms(limit: 10)
    #expect(active.contains { $0.replacement == "Velora" })
}

@Test func activeHotwordsExcludeDemoSeedsAndRecallRefreshesFreshness() throws {
    let store = try temporaryPromotionStore()
    store.seedIfEmpty(InMemoryHotwordStore.defaultTerms)
    store.recordAcceptedCorrection(term: "Valer", replacement: "Velora")
    store.addManualTerm(term: "Typeles", replacement: "Typeless")

    // Demo seed terms (e.g. 上屏, 议程) must not crowd out user hotwords;
    // manual & recently edited terms rank ahead of any legacy seed entries.
    let active = store.activeHotwordTerms(limit: 10)
    #expect(Array(active.prefix(2).map(\.replacement)) == ["Typeless", "Velora"])
    #expect(!active.contains { $0.replacement == "上屏" || $0.replacement == "议程" || $0.replacement == "回归测试" })

    // Simulate 100 days later: touching recalled "Velora" keeps it alive through 90-day maintenance.
    let future = Date().addingTimeInterval(100 * 86_400)
    store.touchRecalledTerms(in: "Testing Velora today.", now: future)
    store.performMaintenance(now: future)
    let afterMaintenance = store.activeHotwordTerms(limit: 10)
    #expect(afterMaintenance.contains { $0.replacement == "Velora" })
}

@Test func standaloneProperHotwordExtractsCrossScriptAndHeavyMishearingsWithoutNoise() throws {
    // 1. Real morning cases: cross-script `酿 -> Neon` and heavy mishearing `v815.6 -> Opus 5.6`
    //    must extract ONLY proper-noun hotwords (`Neon`, `Opus`) — never `5.6`, `v815.6`, or common English.
    let case1 = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "你是觉得你一般是用那个 Opus 5.5 和 Gemini 的酿吗？",
        userFinal: "你是觉得你一般是用那个 Opus 5.5 和 Gemini 的 Neon 吗？"
    )
    #expect(case1 == ["Neon"])

    let case2 = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "哈喽，你那边能用 v815.6 吗？",
        userFinal: "哈喽，你那边能用 Opus 5.6 吗？"
    )
    #expect(case2 == ["Opus"])

    // 2. Rejects common English words (`Done`, `Hello`, `OK`), short codes (`P0`, `v7.2`),
    //    empty-field clears (`fin_ch <= 1`), and pasted large essays.
    let noiseCase = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "这个艺术里面不是只要求 P0 搞定吗？为什么还不能当？",
        userFinal: "这个 issue 里面不是只要求 P0 搞定吗？为什么还不能 Done？"
    )
    #expect(noiseCase.isEmpty)

    let clearedCase = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "哈喽，你那边能用 v815.6 吗？",
        userFinal: " "
    )
    #expect(clearedCase.isEmpty)

    // P0-1: English contractions (`Don't`, `Didn't`, `Let's`) MUST NOT split into
    // `Don` / `Didn` / `Let`, and sentence-initial TitleCase ordinary words
    // (`Because it failed`, `Meeting at 3pm`) MUST NOT enter the hotword table.
    let contractionCase = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "Do not deploy yet, let us wait.",
        userFinal: "Don't deploy yet, Let's wait — Didn't pass."
    )
    #expect(contractionCase.isEmpty)

    let sentenceInitialCase = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "Since it failed. Check at 3pm.",
        userFinal: "Because it failed. Meeting at 3pm."
    )
    #expect(sentenceInitialCase.isEmpty)

    // P0-2: Unrelated zero-similarity full-sentence rewrite MUST be rejected.
    let unrelatedRewrite = VeloraEditAnalyzer.extractStandaloneProperHotwords(
        inserted: "今天开会讨论一下进度",
        userFinal: "ping Alice about Redis"
    )
    #expect(unrelatedRewrite.isEmpty)

    // 3. Storage & biasing parity for BOTH X-ASR (`extract`) and Qwen3-ASR (`extractForQwenASR`)
    //    plus zero hard-replacement side effects, dedup against existing replacement pairs,
    //    and in-place `updateTerm` editing for biasing-only rows (P1).
    let store = try temporaryPromotionStore()
    store.addManualTerm(term: "Plaud", replacement: "Claude", language: "zh")
    #expect(store.addBiasingHotword("Claude", language: "zh") == false)
    #expect(store.addBiasingHotword("Neo", language: "zh") == true)
    store.updateTerm(term: "Neo", replacement: "Neo", newTerm: "Neon", newReplacement: "Neon")
    #expect(store.addBiasingHotword("Opus", language: "zh") == true)
    #expect(store.addBiasingHotword("Done", language: "zh") == false)
    #expect(store.addBiasingHotword("P0", language: "zh") == false)

    let active = store.activeHotwordTerms(limit: 20)
    #expect(!active.contains { $0.replacement == "Neo" })
    let xasrList = ScreenTermExtractor.extract(windowTitle: "", nearbyText: "", glossary: active, limit: 20)
    let qwenList = ScreenTermExtractor.extractForQwenASR(windowTitle: "", nearbyText: "", glossary: active, limit: 8)
    for word in ["Claude", "Neon", "Opus"] {
        #expect(xasrList.contains(word))
        #expect(qwenList.contains(word))
    }

    // Biasing-only rows (`term == replacement`) must never rewrite text in HotwordCorrector.
    let corrected = HotwordCorrector.correct(text: "酿酒和 Neon", hotwords: active)
    #expect(corrected.correctedText == "酿酒和 Neon")
    #expect(corrected.edits.isEmpty)

    // 4. Automatic post_insert_edit path obeys 2-session candidate pool before promotion,
    //    never reverse-learns `reverted_hotword`, and never duplicates an `asr_fix` candidate!
    let autoStore = try temporaryPromotionStore()
    let journalURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("velora-biasing-journal-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: journalURL) }

    let journalLines = [
        // Event 1: user reverts our `Claude` back to `Plaud` -> must NOT learn `Plaud`!
        #"{"kind":"post_insert_edit","at":"2026-12-22T01:00:00Z","session_id":"s-rev","lang":"zh","inserted_text":"我在用 Claude 录音","user_final_span":"我在用 Plaud 录音","edit_blocks":[{"type":"reverted_hotword","before":"Claude","after":"Plaud"}]}"#,
        // Event 2: normal asr_fix `Velor -> Velora` -> must NOT create a duplicate `(Velora, Velora)` candidate row!
        #"{"kind":"post_insert_edit","at":"2026-12-22T01:01:00Z","session_id":"s-fix","lang":"zh","inserted_text":"试试 Velor","user_final_span":"试试 Velora","edit_blocks":[{"type":"asr_fix","before":"Velor","after":"Velora"}]}"#,
        // Event 3 & 4: cross-script `酿 -> Kimi` across 2 distinct sessions -> promotes `(Kimi, Kimi)`!
        #"{"kind":"post_insert_edit","at":"2026-12-22T01:02:00Z","session_id":"s-k1","lang":"zh","inserted_text":"你用过酿吗","user_final_span":"你用过 Kimi 吗","edit_blocks":[{"type":"style","before":"酿","after":"Kimi"}]}"#,
        #"{"kind":"post_insert_edit","at":"2026-12-22T01:03:00Z","session_id":"s-k2","lang":"zh","inserted_text":"试试酿效果","user_final_span":"试试 Kimi 效果","edit_blocks":[{"type":"style","before":"酿","after":"Kimi"}]}"#,
    ].joined(separator: "\n") + "\n"
    try Data(journalLines.utf8).write(to: journalURL)

    _ = autoStore.ingestCorrectionJournal(at: journalURL)
    let allAutoRows = autoStore.listTerms(limit: 50)
    #expect(!allAutoRows.contains { $0.replacement == "Plaud" })
    #expect(allAutoRows.filter { $0.replacement == "Velora" }.count == 1)
    #expect(autoStore.activeHotwordTerms(limit: 10).contains { $0.replacement == "Kimi" })
}

/// Not a test of behavior: exports the SHIPPED system prompt into the eval
/// candidate files so pocs/tuning gates always run against the real thing.
/// Inert unless VELORA_EXPORT_PROMPTS=1.
@Test func exportPromptCandidatesWhenRequested() throws {
    guard ProcessInfo.processInfo.environment["VELORA_EXPORT_PROMPTS"] == "1" else {
        return
    }
    let dir = URL(fileURLWithPath: "/tmp/velora-eval")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let candidates: [[String: Any]] = [[
        "id": "shipped",
        "model": ProcessInfo.processInfo.environment["VELORA_OLLAMA_MODEL"] ?? "qwen3:8b",
        "system": OllamaPromptLibrary.inputSystem,
        // num_predict matches the production input-mode CAP (predictBudget),
        // so paragraph/list eval outputs are never truncated by the harness.
        "options": ["temperature": 0.1, "num_ctx": 4096, "repeat_penalty": 1.0, "num_predict": 1_024],
    ]]
    let data = try JSONSerialization.data(withJSONObject: candidates)
    for name in ["repair_candidates.json", "format_candidates.json", "homophone_candidates.json", "ambiguity_candidates.json", "filler_candidates.json"] {
        try data.write(to: dir.appendingPathComponent(name))
    }
    try OllamaPromptLibrary.inputSystem.write(
        to: dir.appendingPathComponent("input_system.txt"),
        atomically: true,
        encoding: .utf8
    )
    try OllamaPromptLibrary.translateSystem.write(
        to: dir.appendingPathComponent("translate_system.txt"),
        atomically: true,
        encoding: .utf8
    )
}
