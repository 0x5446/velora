import CryptoKit
import Foundation
import Testing
@testable import Velora

/// Polisher stand-in: each call "decodes" in 10 ms rounds and checks for
/// cancellation between rounds, like the MLX polisher. Output is "P(<transcript>)".
private actor FakePolisher: DraftPolisher {
    struct Call: Equatable {
        var transcript: String
        var draft: [Int]?
    }

    private let roundsFor: @Sendable (String) -> Int
    private let failing: Set<String>
    private(set) var calls: [Call] = []
    private(set) var running = 0
    private(set) var maxRunning = 0

    init(failing: Set<String> = [], roundsFor: @escaping @Sendable (String) -> Int = { _ in 1 }) {
        self.failing = failing
        self.roundsFor = roundsFor
    }

    struct Failure: Error {}

    static func tokens(_ text: String) -> [Int] {
        text.unicodeScalars.map { Int($0.value) }
    }

    func polish(transcript: String, draft: [Int]?) async throws -> PolishResult {
        calls.append(Call(transcript: transcript, draft: draft))
        running += 1
        maxRunning = max(maxRunning, running)
        defer { running -= 1 }
        for _ in 0..<roundsFor(transcript) {
            try await Task.sleep(nanoseconds: 10_000_000)
            try Task.checkCancellation()
        }
        if failing.contains(transcript) { throw Failure() }
        let text = "P(\(transcript))"
        return PolishResult(text: text, tokens: Self.tokens(text), stats: PolishStats(draftTokens: draft?.count ?? 0))
    }
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<500 where !(await condition()) {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

@Test func punctuationOnlyEndpointsDoNotStartRegenerations() async throws {
    let polisher = FakePolisher()
    let composer = RollingComposer(polisher: polisher)

    await composer.onEndpoint("你好")
    await composer.onEndpoint("你好，")
    await composer.onEndpoint("你好， ")
    await composer.onEndpoint("你好， 世界")
    let output = try await composer.commit("你好， 世界")

    #expect(output.trace.endpoints.map(\.started) == [true, false, false, true])
    #expect(output.trace.started == 2)
    // The first may be superseded before it reaches the polisher.
    #expect(await polisher.calls.last?.transcript == "你好， 世界")
    #expect(output.text == "P(你好， 世界)")
}

@Test func runningRegenerationIsCancelledOnlyBySupersedingEndpoint() async throws {
    let polisher = FakePolisher { _ in 30 }
    let composer = RollingComposer(polisher: polisher)

    await composer.onEndpoint("a")
    await composer.onEndpoint("a b")
    let output = try await composer.commit("a b")

    // "a" was superseded; "a b" was the final transcript, so commit waited for it.
    #expect(output.trace.cancelled == 1)
    #expect(output.trace.finished == 1)
    #expect(output.trace.finalSource == "awaited")
    #expect(output.text == "P(a b)")
    #expect(await polisher.maxRunning == 1)
}

@Test func commitWaitsForInFlightRegenerationOfSameTranscript() async throws {
    let polisher = FakePolisher { _ in 10 }
    let composer = RollingComposer(polisher: polisher)

    await composer.onEndpoint("one two")
    let output = try await composer.commit("one two")

    #expect(output.trace.cancelled == 0)
    #expect(output.trace.finalSource == "awaited")
    #expect(await polisher.calls.count == 1)
}

@Test func commitReusesFinishedRegenerationCoveringFinalTranscript() async throws {
    let polisher = FakePolisher()
    let composer = RollingComposer(polisher: polisher)

    await composer.onEndpoint("hello world")
    await waitUntil { await composer.currentTrace.finished == 1 }
    let output = try await composer.commit("hello world")

    #expect(output.trace.finalSource == "reused")
    #expect(output.text == "P(hello world)")
    #expect(await polisher.calls.count == 1)
}

@Test func commitWithNewerTextCancelsInFlightAndRegeneratesWithLatestDraft() async throws {
    let polisher = FakePolisher { $0 == "a" ? 1 : 50 }
    let composer = RollingComposer(polisher: polisher)

    await composer.onEndpoint("a")
    await waitUntil { await composer.currentTrace.finished == 1 }
    await composer.onEndpoint("a b")
    await waitUntil { await polisher.calls.count == 2 }
    let output = try await composer.commit("a b c")

    let calls = await polisher.calls
    #expect(calls.map(\.transcript) == ["a", "a b", "a b c"])
    // Both later calls get the last finished output as draft.
    #expect(calls[1].draft == FakePolisher.tokens("P(a)"))
    #expect(calls[2].draft == FakePolisher.tokens("P(a)"))
    #expect(output.trace.cancelled == 1)
    #expect(output.trace.finalSource == "regenerated")
    #expect(output.text == "P(a b c)")
    #expect(await polisher.maxRunning == 1)
}

@Test func failedRegenerationFallsBackToFinalRegeneration() async throws {
    let polisher = FakePolisher(failing: ["x"])
    let composer = RollingComposer(polisher: polisher)

    await composer.onEndpoint("x")
    await waitUntil { await composer.currentTrace.failed == 1 }
    let output = try await composer.commit("x y")

    #expect(output.trace.failed == 1)
    #expect(output.trace.finalSource == "regenerated")
    #expect(await polisher.calls.map(\.draft) == [nil, nil])
}

@Test func commitThrowsWhenFinalRegenerationFails() async {
    let polisher = FakePolisher(failing: ["y"])
    let composer = RollingComposer(polisher: polisher)

    await #expect(throws: FakePolisher.Failure.self) {
        _ = try await composer.commit("y")
    }
    #expect(await composer.currentTrace.failed == 1)
}

@Test func endpointsAfterCommitOrCancelAreIgnored() async throws {
    let polisher = FakePolisher()
    let composer = RollingComposer(polisher: polisher)
    await composer.cancel()
    await composer.onEndpoint("late")
    #expect(await composer.currentTrace.started == 0)
}

// MARK: - Assets and cleanup

@Test func bundledPromptIsThePapersFinalV33() throws {
    let prompt = try SpeculativePolishAssets.systemPrompt()
    let digest = Insecure.MD5.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
    #expect(digest == SpeculativePolishAssets.promptMD5)
    #expect(digest == "70669430004ba3d100746c804d6388cc")
}

@Test func v6UserMessageMatchesTrainingFormat() {
    #expect(SpeculativePolishAssets.userMessage(transcript: "我们周一，不对，周二开会", format: .v6)
        == "<mode>dictate</mode><lang>zh</lang>\n<transcript>我们周一，不对，周二开会</transcript>")
    #expect(SpeculativePolishAssets.userMessage(transcript: "um see you Monday", format: .v6)
        == "<mode>dictate</mode><lang>en</lang>\n<transcript>um see you Monday</transcript>")
    #expect(SpeculativePolishAssets.languageTag(transcript: "打开 Xcode 的 build settings") == "zh")
}

@Test func userMessageMatchesTrainingFormat() {
    #expect(SpeculativePolishAssets.userMessage(transcript: "你好 world") == "<TRANSCRIPT>\n你好 world\n</TRANSCRIPT>")
}

@Test func outputCleanupStripsThinkBlockAndWhitespace() {
    #expect(PolishOutputCleanup.clean("<think>\n\n</think>\n\n你好，世界。\n") == "你好，世界。")
    #expect(PolishOutputCleanup.clean("  plain text\n") == "plain text")
    #expect(PolishOutputCleanup.clean("<think>a</think>x<think>b</think>y") == "xy")
    // Line breaks inside the output are content (paragraphs, lists).
    #expect(PolishOutputCleanup.clean("第一段。\n\n第二段。") == "第一段。\n\n第二段。")
}

@Test func contentKeyIgnoresPunctuationAndWhitespace() {
    #expect(RollingComposer.contentKey("交易， 就。") == RollingComposer.contentKey("交易就"))
    #expect(RollingComposer.contentKey("Hello, world.") == "Helloworld")
    #expect(RollingComposer.contentKey("50%") == "50")
}

// MARK: - Speculative compose post-processing

private func inputRequest(_ text: String, glossary: [HotwordCandidate] = []) -> ComposeRequest {
    ComposeRequest(
        text: text,
        mode: .input,
        sourceLanguage: "zh",
        context: ContextSnapshot(appBundle: "test", nearbyText: "", mode: .input),
        glossary: glossary
    )
}

@Test func speculativeComposeShipsPolishedText() async throws {
    let engine = SpeculativeComposeEngine(polishedText: "<think></think>明天上午十点开会。")
    let result = try await engine.compose(inputRequest("嗯明天上午十点开会"))
    #expect(result.polishedText == "明天上午十点开会。")
    #expect(result.engine.hasPrefix("mlx:"))
    #expect(result.warnings.isEmpty)
}

@Test func speculativeComposeFallsBackToRuleFloorWhenUnavailable() async throws {
    let engine = SpeculativeComposeEngine(polishedText: nil, unavailableReason: "deadline")
    let result = try await engine.compose(inputRequest("嗯明天上午十点开会"))
    #expect(result.engine == "rules")
    #expect(result.warnings.contains("speculative_polish_fallback:deadline"))
    #expect(!result.polishedText.isEmpty)
}

@Test func speculativeComposeRejectsPolishThatDropsProtectedLiteral() async throws {
    let engine = SpeculativeComposeEngine(polishedText: "打开那个网址看看。")
    let result = try await engine.compose(inputRequest("打开 https://velora.app/docs 看看"))
    #expect(result.engine == "rules")
    #expect(result.polishedText.contains("https://velora.app/docs"))
    #expect(result.warnings.contains { $0.hasPrefix("compose_polished_guard:") })
}

@Test func streamedTranscriptEngineReturnsTranscriptAndRejectsSilence() async throws {
    let result = try await StreamedTranscriptASREngine(transcript: " 你好世界 ").transcribe(ASRRequest(audioPath: nil, sourceLanguage: "zh"))
    #expect(result.text == "你好世界")
    #expect(result.engine == "xasr")
    await #expect(throws: PipelineError.self) {
        _ = try await StreamedTranscriptASREngine(transcript: "  ").transcribe(ASRRequest(audioPath: nil, sourceLanguage: "zh"))
    }
}

@Test func v6TranslateAndCommandPromptFormatsMatchTrainingContract() {
    #expect(
        SpeculativePolishAssets.translateUserMessage(
            text: "我们周二开会。",
            sourceLanguage: "zh",
            targetLanguage: "en"
        ) == "<mode>translate</mode><lang>zh</lang><target>en</target>\n<text>我们周二开会。</text>"
    )
    #expect(
        SpeculativePolishAssets.translateUserMessage(
            text: "We meet on Tuesday.",
            sourceLanguage: "auto",
            targetLanguage: "zh-CN"
        ) == "<mode>translate</mode><lang>en</lang><target>zh</target>\n<text>We meet on Tuesday.</text>"
    )
    #expect(
        SpeculativePolishAssets.commandUserMessage(
            selection: "We will meet on Monday.",
            instruction: "um make this more formal"
        ) == "<mode>command</mode><lang>en</lang>\n<selection>We will meet on Monday.</selection>\n<instruction>um make this more formal</instruction>"
    )
    #expect(
        SpeculativePolishAssets.commandUserMessage(
            selection: "",
            instruction: "帮我写一封请假邮件"
        ) == "<mode>command</mode><lang>zh</lang>\n<selection></selection>\n<instruction>帮我写一封请假邮件</instruction>"
    )
}

@Test func commandOutputParserExtractsDeliveryAndHandlesFallback() {
    let replaced = CommandOutputParser.parse(
        "<think></think><delivery>replace</delivery>\nWe shall convene on Monday.",
        selectionIsEmpty: false
    )
    #expect(replaced.delivery == .replace)
    #expect(replaced.text == "We shall convene on Monday.")

    let notified = CommandOutputParser.parse(
        "<delivery>notify</delivery>\n这是指投机解码。",
        selectionIsEmpty: false
    )
    #expect(notified.delivery == .notify)
    #expect(notified.text == "这是指投机解码。")

    let untaggedWithSelection = CommandOutputParser.parse("Rewritten text.", selectionIsEmpty: false)
    #expect(untaggedWithSelection.delivery == .replace)
    #expect(untaggedWithSelection.text == "Rewritten text.")

    let untaggedWithoutSelection = CommandOutputParser.parse("Drafted text.", selectionIsEmpty: true)
    #expect(untaggedWithoutSelection.delivery == .insert)
    #expect(untaggedWithoutSelection.text == "Drafted text.")
}

@Test func speculativeComposeSupportsTwoStepTranslateSourcePolish() async throws {
    let engine = SpeculativeComposeEngine(polishedText: "明天上午十点开会。")
    let request = ComposeRequest(
        text: "嗯明天上午十点开会",
        mode: .translate,
        sourceLanguage: "zh",
        targetLanguage: "en",
        context: ContextSnapshot(appBundle: "test", nearbyText: "", mode: .translate)
    )
    let result = try await engine.compose(request)
    #expect(result.polishedText == "明天上午十点开会。")
    #expect(result.targetText == nil)
    #expect(result.warnings.isEmpty)
}

@Test func screenTermExtractorPrioritizesGlossaryAndTechIdentifiers() {
    let glossary = [
        HotwordCandidate(term: "the letter", replacement: "Velora", score: 5, reasons: []),
        HotwordCandidate(term: "gymna", replacement: "Gemini", score: 5, reasons: []),
    ]
    let terms = ScreenTermExtractor.extract(
        windowTitle: "Xcode — MacSystemInputController.swift — Velora",
        nearbyText: "Upgrade to Google AI Pro with sherpa-onnx and Clawdbot in iTerm2",
        glossary: glossary,
        limit: 15
    )
    #expect(terms.prefix(2) == ["Velora", "Gemini"])
    #expect(terms.contains("MacSystemInputController.swift") || terms.contains("MacSystemInputController"))
    #expect(terms.contains("sherpa-onnx"))
    #expect(terms.contains("Clawdbot"))
    #expect(!terms.contains("the"))
    #expect(!terms.contains("with"))
}

@Test func hotwordsBufferFormatsRawPlainTextAndDeduplicates() {
    let buf = ScreenTermExtractor.formatHotwordsBuffer(
        phrases: ["  Gemini ", "Velora", "Gemini", "Google AI Pro\n", "foo:bar", "", "机器学习"],
        maxPhrases: 5
    )
    let lines = buf.split(separator: "\n").map(String.init)
    #expect(lines == ["Gemini", "Velora", "Google AI Pro", "foo bar", "机器学习"])
    #expect(!buf.contains("▁"))
}

@Test func v7PromptFormatMatchesCanonicalSpecContract() {
    let withTerms = SpeculativePolishAssets.userMessage(
        transcript: "测试一下 Gemini",
        format: .v7,
        context: PolishContext(app: .code, terms: ["Gemini", "Velora"])
    )
    #expect(withTerms == "<mode>dictate</mode><lang>zh</lang><app>code</app>\n<terms>Gemini, Velora</terms>\n<transcript>测试一下 Gemini</transcript>")

    let withoutTerms = SpeculativePolishAssets.userMessage(
        transcript: "hello world",
        format: .v7,
        context: PolishContext(app: .chat, terms: [])
    )
    #expect(withoutTerms == "<mode>dictate</mode><lang>en</lang><app>chat</app>\n<transcript>hello world</transcript>")
    #expect(!withoutTerms.contains("<terms>"))

    let translateWithTerms = SpeculativePolishAssets.translateUserMessage(
        text: "测试一下 Gemini",
        sourceLanguage: "zh",
        targetLanguage: "en",
        format: .v7,
        terms: ["Gemini", "Velora"]
    )
    #expect(translateWithTerms == "<mode>translate</mode><lang>zh</lang><target>en</target>\n<terms>Gemini, Velora</terms>\n<text>测试一下 Gemini</text>")

    let translateWithoutTerms = SpeculativePolishAssets.translateUserMessage(
        text: "测试一下",
        sourceLanguage: "zh",
        targetLanguage: "en",
        format: .v7,
        terms: []
    )
    #expect(translateWithoutTerms == "<mode>translate</mode><lang>zh</lang><target>en</target>\n<text>测试一下</text>")
    #expect(!translateWithoutTerms.contains("<terms>"))
}

@Test func streamingTranscriptPreviewCombinesConfirmedAndPartialTail() {
    var transcript = StreamingTranscript()
    #expect(transcript.preview(with: "hello") == "hello")
    _ = transcript.endpoint("hello")
    #expect(transcript.preview(with: "world") == "hello world")
    #expect(transcript.preview(with: "  ") == "hello")
}

@Test func polishProfileResolvesDedicatedDirectoryAndFallsBack() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("velora-profile-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    func makeModel(_ name: String) throws {
        let dir = root.appendingPathComponent("Models/\(name)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"] {
            try Data("{}".utf8).write(to: dir.appendingPathComponent(file))
        }
    }

    try makeModel("polish-mlx")
    try makeModel("polish-mlx-4b")
    try makeModel("polish-mlx-1.7b")
    let env = ["VELORA_SENSEVOICE_ROOT": root.path]

    #expect(SpeculativePolishAssets.isProfileInstalled(.quality, environment: env))
    #expect(SpeculativePolishAssets.isProfileInstalled(.fast, environment: env))
    #expect(SpeculativePolishAssets.resolvedModelDirectory(profile: .quality, environment: env)?.lastPathComponent == "polish-mlx-4b")
    #expect(SpeculativePolishAssets.resolvedModelDirectory(profile: .fast, environment: env)?.lastPathComponent == "polish-mlx-1.7b")

    // Removing fast directory falls back cleanly to shared polish-mlx.
    try FileManager.default.removeItem(at: root.appendingPathComponent("Models/polish-mlx-1.7b"))
    #expect(!SpeculativePolishAssets.isProfileInstalled(.fast, environment: env))
    #expect(SpeculativePolishAssets.resolvedModelDirectory(profile: .fast, environment: env)?.lastPathComponent == "polish-mlx")

    // A dangling symlink for polish-mlx-1.7b must be treated as uninstalled and fall back cleanly.
    try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("Models/polish-mlx-1.7b"),
        withDestinationURL: root.appendingPathComponent("Models/does-not-exist")
    )
    #expect(!SpeculativePolishAssets.isProfileInstalled(.fast, environment: env))
    #expect(SpeculativePolishAssets.resolvedModelDirectory(profile: .fast, environment: env)?.lastPathComponent == "polish-mlx")

    // Tier label inference must reflect the actually loaded model weights rather than stale profile preference.
    #expect(SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: "v7.0-4b-6bit", fallbackProfile: .fast) == "4B")
    #expect(SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: "qwen3-1_7b-v6-mlx-4bit", fallbackProfile: .quality) == "1.7B")
    #expect(SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: "polish-mlx-1.7b", fallbackProfile: .quality) == "1.7B")
    #expect(SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: "custom-model-4bit", fallbackProfile: .fast) == "1.7B")
    #expect(SpeculativePolishProfile.resolvedTierLabel(forLoadedModelName: nil, fallbackProfile: .quality) == "4B")
}

@Test func appCategoryClassifierMapsBundlesBrowsersAndOverrides() {
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.electron.lark") == .chat)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.apple.mail") == .email)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "notion.id") == .doc)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.todesktop.230313mzl4w4u92") == .code)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.raycast.macos") == .search)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.apple.Safari", windowTitle: "Inbox - Gmail") == .email)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.google.Chrome", windowTitle: "velora/pulls - GitHub") == .code)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.google.Chrome", windowTitle: "Q4 Planning - Google Docs") == .doc)
    #expect(VeloraAppCategoryClassifier.classify(bundleIdentifier: "com.google.Chrome", windowTitle: "Random Page") == .general)
    #expect(
        VeloraAppCategoryClassifier.classify(
            bundleIdentifier: "com.electron.lark",
            overrides: ["com.electron.lark": .email]
        ) == .email
    )
}

@Test func textDiffHighlightsBilingualCorrectionsAndSuggestsDictionaryPairs() {
    let segs = VeloraTextDiff.diff(
        raw: "今天测试一下 gymna 的 Google AI pro",
        polished: "今天测试一下 Gemini 的 Google AI Pro"
    )
    #expect(segs.contains { $0.kind == .removed && $0.text == "gymna" })
    #expect(segs.contains { $0.kind == .added && $0.text == "Gemini" })

    let pairs = VeloraTextDiff.suggestedDictionaryPairs(
        raw: "今天测试一下 gymna 的 Google AI pro",
        polished: "今天测试一下 Gemini 的 Google AI Pro"
    )
    #expect(pairs.contains(VeloraTextDiff.CorrectionPair(from: "gymna", to: "Gemini")))
    #expect(pairs.contains(VeloraTextDiff.CorrectionPair(from: "pro", to: "Pro")))
}

@Test func preservationGuardAllowsRepetitionDedupAndSelfRepairButBlocksHallucination() async throws {
    // 1. Exact repetition dedup shrinks length ~50% but is 100% grounded in source.
    let dedupEngine = SpeculativeComposeEngine(polishedText: "Can you tell me something I didn't know?")
    let dedupResult = try await dedupEngine.compose(
        ComposeRequest(
            text: "So can you tell me something I didn't know? Can you tell me something I didn't know?",
            mode: .input,
            sourceLanguage: "en",
            targetLanguage: nil,
            context: ContextSnapshot(appBundle: "com.tinyspeck.slackmacgap", windowTitle: "", selectedText: "", nearbyText: "", mode: .input),
            glossary: []
        )
    )
    #expect(dedupResult.polishedText == "Can you tell me something I didn't know?")
    #expect(dedupResult.warnings.isEmpty)

    // 2. Chinese self-correction ("Oh, 不是...而是...") must not be rolled back.
    let repairEngine = SpeculativeComposeEngine(polishedText: "我们上周忘了发周报。")
    let repairResult = try await repairEngine.compose(
        ComposeRequest(
            text: "我们上周忘了写周报。Oh, 不是，我们上周不是忘了写，而是忘了发周报。",
            mode: .input,
            sourceLanguage: "zh",
            targetLanguage: nil,
            context: ContextSnapshot(appBundle: "com.apple.Notes", windowTitle: "", selectedText: "", nearbyText: "", mode: .input),
            glossary: []
        )
    )
    #expect(repairResult.polishedText == "我们上周忘了发周报。")
    #expect(repairResult.warnings.isEmpty)

    // 3. Genuine ungrounded hallucination must STILL be rejected.
    let hallucinationEngine = SpeculativeComposeEngine(
        polishedText: "Sure! Here are five fun facts about golden retrievers and poodles."
    )
    let hallucinationResult = try await hallucinationEngine.compose(
        ComposeRequest(
            text: "Can you tell me something I didn't know about Swift concurrency",
            mode: .input,
            sourceLanguage: "en",
            targetLanguage: nil,
            context: ContextSnapshot(appBundle: "com.apple.Notes", windowTitle: "", selectedText: "", nearbyText: "", mode: .input),
            glossary: []
        )
    )
    #expect(hallucinationResult.warnings.contains("compose_polished_guard:excessive_rewrite"))

    // 4. Spoken discourse opener ("OK，") dropped during list formatting must NEVER trigger protected_literal_loss.
    let okListEngine = SpeculativeComposeEngine(
        polishedText: "接下来我说三点：\n1. 对华鹰派，我们一般用 China Hawk 来表示。\n2. 黄仁勋在科技公司 CEO 里很有名。\n3. 我们看一下事态后续发展。"
    )
    let okListResult = try await okListEngine.compose(
        ComposeRequest(
            text: "OK，接下来我说三点啊。第一点呢，对华鹰派呢，我们一般用 China Hawk 来表示。第二点呢，黄仁勋在科技公司 CEO 里很有名。第三呢，我们看一下事态后续发展。",
            mode: .input,
            sourceLanguage: "zh",
            targetLanguage: nil,
            context: ContextSnapshot(appBundle: "com.googlecode.iterm2", windowTitle: "", selectedText: "", nearbyText: "", mode: .input),
            glossary: []
        )
    )
    #expect(okListResult.warnings.isEmpty)
    #expect(okListResult.polishedText.contains("1. 对华鹰派"))
}

@Test func audioPauseSegmenterSplitsAtPausesAndFlushesFinalTail() {
    var seg = AudioPauseSegmenter()
    let sr = 16_000
    let speech1 = [Float](repeating: 0.12, count: sr * 2) // 2.0s speech
    let pause = [Float](repeating: 0.0, count: Int(Double(sr) * 0.6)) // 0.6s pause (>0.45s)
    let speech2 = [Float](repeating: 0.12, count: Int(Double(sr) * 1.5)) // 1.5s speech

    var chunks: [[Float]] = []
    chunks += seg.accept(speech1)
    #expect(chunks.isEmpty) // still speaking, no pause yet
    chunks += seg.accept(pause)
    #expect(chunks.count == 1) // emitted chunk 1 at pause!
    #expect(chunks[0].count >= sr * 2)

    chunks += seg.accept(speech2)
    #expect(chunks.count == 1) // chunk 2 still open
    let tail = seg.finish()
    #expect(tail != nil)
    #expect((tail?.count ?? 0) >= sr)
}

@Test func audioPauseSegmenterSkipsPureSilenceOnFinish() {
    var seg = AudioPauseSegmenter()
    let silence = [Float](repeating: 0.001, count: 16_000 * 2)
    #expect(seg.accept(silence).isEmpty)
    #expect(seg.finish() == nil)
}
