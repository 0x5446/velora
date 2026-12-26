#if os(macOS)
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers
import Velora

/// In-process polisher: the paper's v5.3 Qwen3-1.7B on MLX with one resident
/// KV cache and per-request draft verification (`PredictedOutputTokenIterator`).
///
/// Each call builds the chat prompt (v3.3 system prompt + transcript, thinking
/// off), reuses the cached prefix it shares with the previous prompt, decodes
/// greedily to EOS, then trims the cache back to the prompt end so the next
/// call can reuse it. Calls are serialized by the model container.
public final class MLXDraftPolisher: DraftPolisher, LocalV6Translator, LocalV6CommandRunner, @unchecked Sendable {
    public struct Configuration: Sendable {
        public var modelDirectory: URL
        public var systemPrompt: String
        public var format: SpeculativePolishAssets.PromptFormat = .v53
        public var maxTokens = 1_024
        /// Verification pass size: starts at `baseDraftTokens`, doubles while
        /// passes are fully accepted, capped at `maxDraftTokens` (S1 tuning).
        public var maxDraftTokens = 127
        public var baseDraftTokens = 15
        public var enablePromptLookup = true
        public var gpuCacheLimitBytes = MLXDraftPolisher.Configuration.recommendedGPUCacheLimitBytes

        /// Scales the MLX GPU buffer cache limit to the Mac's unified memory so
        /// 16–24 GB Macs do not over-retain freed buffers and trigger swap-out.
        public static var recommendedGPUCacheLimitBytes: Int {
            let physicalGB = ProcessInfo.processInfo.physicalMemory / (1 << 30)
            if physicalGB <= 24 { return 512 << 20 }
            return 1 << 30
        }

        public init(modelDirectory: URL, systemPrompt: String) {
            self.modelDirectory = modelDirectory
            self.systemPrompt = systemPrompt
        }

        /// Model from `SpeculativePolishAssets.resolvedModelDirectory`, prompt
        /// from the bundled v3.3 resource (or v6 one-line system prompt when
        /// `velora_format.txt` says `v6`). Nil when no model is installed.
        public static func resolvedDefault(
            profile: SpeculativePolishProfile? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Configuration? {
            guard let directory = SpeculativePolishAssets.resolvedModelDirectory(
                profile: profile,
                environment: environment
            ) else {
                return nil
            }
            let format = SpeculativePolishAssets.promptFormat(modelDirectory: directory)
            if format == .v72 {
                var config = Configuration(modelDirectory: directory, systemPrompt: SpeculativePolishAssets.v72DictateSystemPrompt)
                config.format = .v72
                config.baseDraftTokens = 127
                config.maxDraftTokens = 255
                return config
            }
            if format == .v7 {
                var config = Configuration(modelDirectory: directory, systemPrompt: SpeculativePolishAssets.v7DictateSystemPrompt)
                config.format = .v7
                config.baseDraftTokens = 127
                config.maxDraftTokens = 255
                return config
            }
            if format == .v6 {
                var config = Configuration(modelDirectory: directory, systemPrompt: SpeculativePolishAssets.v6DictateSystemPrompt)
                config.format = .v6
                // v6 uses a ~280-token prompt (10x shorter than v5.3's ~2,870),
                // so verifying a large draft prefix in 1-2 passes beats ramping from 15.
                config.baseDraftTokens = 127
                config.maxDraftTokens = 255
                return config
            }
            guard let prompt = try? SpeculativePolishAssets.systemPrompt() else { return nil }
            return Configuration(modelDirectory: directory, systemPrompt: prompt)
        }
    }

    public let configuration: Configuration
    public var supportsV6Modes: Bool { configuration.format == .v6 || configuration.format.isV7Family }
    private let lock = NSLock()
    private var loadTask: Task<ModelContainer, Error>?
    private let decodeState = DecodeState()

    public init(configuration: Configuration) {
        self.configuration = configuration
        MLX.Memory.cacheLimit = configuration.gpuCacheLimitBytes
    }

    /// Releases cached Metal buffers back to macOS (e.g. before hot-swapping
    /// between 4B and 1.7B polish models).
    public static func clearGPUCache() {
        MLX.Memory.clearCache()
    }

    /// Loads the model and runs one short regeneration, which compiles the
    /// kernels and leaves the system prompt prefilled in the cache.
    public func prewarm() async throws {
        _ = try await MLXExecutionGate.$currentPriority.withValue(.background) {
            try await polish(transcript: "你好", draft: nil)
        }
    }

    /// Lightweight 1-token forward touch run on recording start after long idle
    /// to page compressed/swapped Metal weight buffers back from SSD while the
    /// user is still speaking, without disturbing any resident KV `DecodeState`.
    public func wakeTouch() async throws -> Int {
        let existingTask = lock.withLock { loadTask }
        guard let existingTask else { return 0 }
        let container = try await existingTask.value
        let t0 = ContinuousClock.now
        try await MLXExecutionGate.shared.withExclusiveAccess(priority: .background) {
            try await container.perform { context in
                let parameters = GenerateParameters(maxTokens: 1, temperature: 0)
                let scratchCache = try context.model.newCache(parameters: parameters)
                let input = LMInput(tokens: MLXArray([Int32(1)]))
                var iterator = try TokenIterator(
                    input: input,
                    model: context.model,
                    cache: scratchCache,
                    parameters: parameters
                )
                _ = iterator.next()
            }
        }
        let d = t0.duration(to: ContinuousClock.now)
        return max(0, Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000))
    }

    /// Returns a lightweight `DraftPolisher` handle that shares the exact same
    /// loaded `ModelContainer` weights but owns an isolated KV `DecodeState`.
    /// Used by A/B comparison mode so Track A and Track B never evict each other's
    /// prefilled prompt/draft KV cache during speech or on release.
    public func makeIsolatedPolisher() -> any DraftPolisher {
        IsolatedPolisher(parent: self, state: DecodeState())
    }

    public func polish(transcript: String, draft: [Int]?) async throws -> PolishResult {
        try await polish(transcript: transcript, draft: draft, context: PolishContext())
    }

    public func polish(transcript: String, draft: [Int]?, context: PolishContext) async throws -> PolishResult {
        try await polish(transcript: transcript, draft: draft, context: context, state: decodeState)
    }

    private func polish(
        transcript: String,
        draft: [Int]?,
        context: PolishContext,
        state: DecodeState
    ) async throws -> PolishResult {
        try await runGeneration(
            systemPrompt: configuration.systemPrompt,
            userMessage: SpeculativePolishAssets.userMessage(
                transcript: transcript,
                format: configuration.format,
                context: context
            ),
            draft: draft ?? [],
            usePromptLookup: configuration.enablePromptLookup,
            state: state
        )
    }

    /// Step 2 of two-step translate (v6/v7 model): translates polished source text.
    public func translate(text: String, sourceLanguage: String, targetLanguage: String) async throws -> PolishResult {
        try await translateStream(text: text, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, onPartial: nil)
    }

    /// Streaming Step 2 translate: invokes `onPartial` with decoded cumulative text
    /// as tokens arrive so the review card updates live from the first token.
    public func translateStream(
        text: String,
        sourceLanguage: String,
        targetLanguage: String,
        terms: [String] = [],
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> PolishResult {
        guard supportsV6Modes else {
            throw PipelineError.unsupportedMode("v6_model_required_for_mlx_translate")
        }
        let systemPrompt = configuration.format.isV7Family
            ? SpeculativePolishAssets.v7TranslateSystemPrompt
            : SpeculativePolishAssets.v6TranslateSystemPrompt
        return try await runGeneration(
            systemPrompt: systemPrompt,
            userMessage: SpeculativePolishAssets.translateUserMessage(
                text: text,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                format: configuration.format,
                terms: terms
            ),
            draft: [],
            usePromptLookup: false,
            priority: .interactive,
            onPartial: onPartial
        )
    }

    /// v6/v7 command mode: applies a spoken instruction to the selected text (or
    /// drafts/answers when `selection` is empty) and parses `<delivery>`.
    public func runCommand(selection: String, instruction: String, language: String? = nil) async throws -> CommandResult {
        guard supportsV6Modes else {
            throw PipelineError.unsupportedMode("v6_model_required_for_mlx_command")
        }
        let systemPrompt = configuration.format.isV7Family
            ? SpeculativePolishAssets.v7CommandSystemPrompt
            : SpeculativePolishAssets.v6CommandSystemPrompt
        let hasSelection = !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let raw = try await runGeneration(
            systemPrompt: systemPrompt,
            userMessage: SpeculativePolishAssets.commandUserMessage(
                selection: selection,
                instruction: instruction,
                language: language
            ),
            draft: [],
            usePromptLookup: configuration.enablePromptLookup && hasSelection,
            priority: .interactive
        )
        let parsed = CommandOutputParser.parse(
            raw.text,
            selectionIsEmpty: !hasSelection
        )
        return CommandResult(
            delivery: parsed.delivery,
            text: parsed.text,
            rawOutput: raw.text,
            stats: raw.stats
        )
    }

    // MARK: - Private

    private func runGeneration(
        systemPrompt: String,
        userMessage: String,
        draft: [Int],
        usePromptLookup: Bool,
        state: DecodeState? = nil,
        priority: MLXExecutionGate.Priority? = nil,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> PolishResult {
        let container = try await loadedContainer()
        try Task.checkCancellation()
        let request = Request(
            systemPrompt: systemPrompt,
            userMessage: userMessage,
            draft: draft,
            usePromptLookup: usePromptLookup,
            maxTokens: configuration.maxTokens,
            maxDraftTokens: configuration.maxDraftTokens,
            baseDraftTokens: configuration.baseDraftTokens,
            onPartial: onPartial
        )
        let activeState = state ?? decodeState
        return try await MLXExecutionGate.shared.withExclusiveAccess(priority: priority) {
            try await container.perform { context in
                try Self.generate(request, context: context, state: activeState)
            }
        }
    }

    private final class IsolatedPolisher: DraftPolisher, @unchecked Sendable {
        private let parent: MLXDraftPolisher
        private let state: DecodeState

        init(parent: MLXDraftPolisher, state: DecodeState) {
            self.parent = parent
            self.state = state
        }

        func polish(transcript: String, draft: [Int]?) async throws -> PolishResult {
            try await parent.polish(transcript: transcript, draft: draft, context: PolishContext(), state: state)
        }

        func polish(transcript: String, draft: [Int]?, context: PolishContext) async throws -> PolishResult {
            try await parent.polish(transcript: transcript, draft: draft, context: context, state: state)
        }
    }

    private struct Request: Sendable {
        var systemPrompt: String
        var userMessage: String
        var draft: [Int]
        var usePromptLookup: Bool
        var maxTokens: Int
        var maxDraftTokens: Int
        var baseDraftTokens: Int
        var onPartial: (@Sendable (String) -> Void)?
    }

    /// The resident cache and the prompt it holds. Only touched inside
    /// `ModelContainer.perform`, which runs one closure at a time.
    private final class DecodeState: @unchecked Sendable {
        var cache: [KVCache]?
        var cachedPrompt: [Int] = []
        var eos: Set<Int>?
    }

    private func loadedContainer() async throws -> ModelContainer {
        let directory = configuration.modelDirectory
        let task = lock.withLock {
            if let loadTask { return loadTask }
            let task = Task {
                try await LLMModelFactory.shared.loadContainer(from: directory, using: TransformersTokenizerLoader())
            }
            loadTask = task
            return task
        }
        do {
            return try await task.value
        } catch {
            lock.withLock { loadTask = nil }
            throw error
        }
    }

    private static func generate(_ request: Request, context: ModelContext, state: DecodeState) throws -> PolishResult {
        try Task.checkCancellation()
        let start = DispatchTime.now()
        let tokenizer = context.tokenizer
        let parameters = GenerateParameters(maxTokens: request.maxTokens, temperature: 0)
        let eos = state.eos ?? endOfSequenceTokens(context)
        state.eos = eos

        let prompt = try tokenizer.applyChatTemplate(
            messages: [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": request.userMessage],
            ],
            tools: nil,
            additionalContext: ["enable_thinking": false]
        )
        let cache = try state.cache ?? context.model.newCache(parameters: parameters)
        state.cache = cache
        // Keep at least one prompt token to feed, even for an identical prompt.
        let keep = min(commonPrefixLength(state.cachedPrompt, prompt), prompt.count - 1)
        rewind(cache, to: keep)
        state.cachedPrompt = Array(prompt[..<keep])

        var prefilled = false
        defer {
            if prefilled {
                // Drop generated tokens (and any accepted lookahead) so the
                // cache ends at the prompt: the next prompt extends it.
                rewind(cache, to: prompt.count)
                state.cachedPrompt = prompt
            } else {
                state.cache = nil
                state.cachedPrompt = []
            }
        }

        let input = LMInput(tokens: MLXArray(prompt[keep...].map(Int32.init)))
        var output: [Int] = []
        var stats = PolishStats(promptTokens: prompt.count, reusedPrefixTokens: keep, draftTokens: request.draft.count)
        func elapsedMS() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        func drain<I: TokenIteratorProtocol>(_ iterator: inout I) throws {
            var lastEmittedCount = 0
            while let token = iterator.next() {
                if stats.firstTokenMS == 0 { stats.firstTokenMS = elapsedMS() }
                if eos.contains(token) { break }
                output.append(token)
                if let onPartial = request.onPartial,
                   output.count == 1 || output.count - lastEmittedCount >= 2 {
                    let partial = PolishOutputCleanup.clean(tokenizer.decode(tokenIds: output))
                    if !partial.isEmpty {
                        onPartial(partial)
                        lastEmittedCount = output.count
                    }
                }
                try Task.checkCancellation()
            }
        }

        if request.draft.isEmpty && !request.usePromptLookup {
            var iterator = try TokenIterator(input: input, model: context.model, cache: cache, parameters: parameters)
            prefilled = true
            try drain(&iterator)
            stats.targetCalls = output.count + 1
        } else {
            var iterator = try PredictedOutputTokenIterator(
                input: input,
                model: context.model,
                cache: cache,
                prediction: request.draft,
                parameters: parameters,
                maxDraftTokens: request.maxDraftTokens,
                baseDraftTokens: request.baseDraftTokens,
                lookupContext: prompt
            )
            prefilled = true
            try drain(&iterator)
            let telemetry = iterator.speculativeDecodingTelemetry
            stats.acceptedDraftTokens = telemetry?.acceptedDraftTokenCount ?? 0
            stats.targetCalls = telemetry?.targetModelCallCount ?? 0
        }
        stats.outputTokens = output.count
        let text = PolishOutputCleanup.clean(tokenizer.decode(tokenIds: output))
        stats.wallMS = elapsedMS()
        return PolishResult(text: text, tokens: output, stats: stats)
    }

    private static func endOfSequenceTokens(_ context: ModelContext) -> Set<Int> {
        var eos = context.configuration.eosTokenIds
        if let id = context.tokenizer.eosTokenId { eos.insert(id) }
        for token in ["<|im_end|>", "<|endoftext|>"] {
            if let id = context.tokenizer.convertTokenToId(token) { eos.insert(id) }
        }
        return eos
    }

    private static func commonPrefixLength(_ a: [Int], _ b: [Int]) -> Int {
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        return i
    }

    /// Rewinds `cache` to its first `keep` tokens.
    private static func rewind(_ cache: [KVCache], to keep: Int) {
        let have = cache.first?.offset ?? 0
        if have > keep { _ = trimPromptCache(cache, numTokens: have - keep) }
    }
}

/// swift-transformers tokenizer behind MLXLMCommon's protocol (what the
/// `#huggingFaceTokenizerLoader` macro expands to, without the macro plugin).
struct TransformersTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(try await AutoTokenizer.from(modelFolder: directory))
    }

    private struct TokenizerBridge: MLXLMCommon.Tokenizer {
        let upstream: any Tokenizers.Tokenizer

        init(_ upstream: any Tokenizers.Tokenizer) {
            self.upstream = upstream
        }

        func encode(text: String, addSpecialTokens: Bool) -> [Int] {
            upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
        }

        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
            upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
        }

        func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
        func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
        var bosToken: String? { upstream.bosToken }
        var eosToken: String? { upstream.eosToken }
        var unknownToken: String? { upstream.unknownToken }

        func applyChatTemplate(
            messages: [[String: any Sendable]],
            tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] {
            do {
                return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
            } catch Tokenizers.TokenizerError.missingChatTemplate {
                throw MLXLMCommon.TokenizerError.missingChatTemplate
            }
        }
    }
}
#endif
