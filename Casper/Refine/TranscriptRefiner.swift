import Foundation
import MLX
import MLXLMCommon
import OSLog

/// Cleans up transcripts with a language model, following a persona's prompt.
///
/// Every prompt for a persona starts the same way, so the model reads that start once, and each transcript continues
/// from a copy of that state instead of reading it again. A persona's start takes from tens of megabytes to over a
/// gigabyte, so only the personas dictation can use right now are kept: the chosen one and those pinned to running
/// apps. Casper reads them as soon as the model loads and whenever that set changes, so dictations don't wait for them.
///
/// The refiner releases MLX's buffer cache after reading or dropping prompts and after each transcript, if the user
/// turned that on. The cached starts are still in use, so releasing never frees them.
actor TranscriptRefiner {
  private static let logger = Logger(subsystem: "io.jeph.Casper", category: "Refine")

  enum RefineError: Error {
    case unloaded
    /// The model reached its token limit, so its output would be cut off.
    case incomplete
  }

  /// The start of a persona's prompt, which every transcript's prompt shares, and the model's state after reading it.
  private struct CachedPrompt {
    let tokens: [Int]
    /// Copied for each transcript.
    let cache: [KVCache]
  }

  private struct Loaded {
    let context: ModelContext
    var prompts = PersonaPromptCache<CachedPrompt>()
  }

  /// The `UserDefaults` key for whether transcripts are refined, on unless turned off.
  static let enabledStorageKey = "refinesTranscripts"

  static var isEnabled: Bool {
    UserDefaults.standard.object(forKey: enabledStorageKey) as? Bool ?? true
  }

  private var loaded: Loaded?

  init(context: sending ModelContext) {
    loaded = Loaded(context: context)
  }

  /// Keeps the prompt starts of these personas cached and drops the rest, reading the missing ones in order.
  ///
  /// `request` numbers the call, counting up, since calls made in order can arrive out of order. A call that arrives
  /// after a later one does nothing, and a later call takes over reading from an earlier one. Transcripts can be
  /// refined between reads.
  func keepPrompts(for personas: [RefinePersona], request: Int) async {
    // Dropped before any is read, so a persona's old start and its edited one never take memory at once.
    guard let dropped = loaded?.prompts.keep(personas, request: request) else { return }
    if dropped {
      BufferCache.releaseIfEnabled()
    }
    for persona in personas {
      guard loaded?.prompts.request == request else { return }
      _ = try? cachedPrompt(for: persona)
      await Task.yield()
    }
  }

  /// Returns the cleaned-up transcript, which is empty if the transcript was only filler words.
  func refine(_ transcript: String, persona: RefinePersona) async throws -> String {
    // Runs once `refined` has returned and released its copy of the prompt's state and everything else it allocated.
    defer { BufferCache.releaseIfEnabled() }
    return try await refined(transcript, persona: persona)
  }

  private func refined(_ transcript: String, persona: RefinePersona) async throws -> String {
    guard let context = loaded?.context else { throw RefineError.unloaded }
    let prompt = try cachedPrompt(for: persona)
    let tokens = try Self.promptTokens(for: transcript, persona: persona, tokenizer: context.tokenizer)
    // A chat template could render the start differently for some transcripts, and then the whole prompt is read.
    let continuesPrompt = tokens.starts(with: prompt.tokens)
    let unread = continuesPrompt ? tokens[prompt.tokens.count...] : tokens[...]
    // A cleaned-up transcript is rarely longer than the transcript, so a model still writing past twice its length has
    // started answering it or repeating itself.
    let transcriptTokens = context.tokenizer.encode(text: transcript, addSpecialTokens: false)
    let maxTokens = max(64, 2 * transcriptTokens.count)
    let input = LMInput(tokens: MLXArray(Array(unread)))
    let cache = continuesPrompt ? prompt.cache.map { $0.copy() } : Self.newCache(for: context.model)
    let stream: AsyncStream<Generation>
    let generationTask: Task<Void, Never>
    // Guessing ahead needs a cache that can drop wrong guesses, which caches of models that mix in other layers than
    // attention, like Qwen3.5's, can't, so those models write one token per pass, as all do with guessing turned off.
    if PromptLookupTokenIterator.isEnabled, canTrimPromptCache(cache) {
      let iterator = try PromptLookupTokenIterator(
        input: input,
        transcript: transcriptTokens,
        model: context.model,
        cache: cache,
        sampler: ArgMaxSampler(),
        maxTokens: maxTokens,
        mostGuesses: PromptLookupTokenIterator.storedMostGuesses
      )
      (stream, generationTask) = generateTask(
        promptTokenCount: unread.count,
        modelConfiguration: context.configuration,
        tokenizer: context.tokenizer,
        iterator: iterator
      )
    } else {
      let iterator = try TokenIterator(
        input: input,
        model: context.model,
        cache: cache,
        parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0)
      )
      (stream, generationTask) = generateTask(
        promptTokenCount: unread.count,
        modelConfiguration: context.configuration,
        tokenizer: context.tokenizer,
        iterator: iterator
      )
    }
    let initial = (output: "", stopReason: GenerateStopReason?.none)
    let (output, stopReason) = await stream.reduce(into: initial) { result, generation in
      switch generation {
      case .chunk(let text): result.output += text
      case .info(let info): result.stopReason = info.stopReason
      case .toolCall: break
      }
    }
    // The stream finishes before the task that writes it, which still holds the iterator and the arrays it allocated
    // until it ends, so they'd return to the buffer cache after `refine` releases it.
    await generationTask.value
    guard stopReason == .stop else { throw RefineError.incomplete }
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Frees the memory the model uses, after which the refiner can't be used.
  func unload() {
    loaded = nil
    // Arrays an MLX model held besides its weights return to MLX's cache when it's released, rather than to macOS.
    MLX.Memory.clearCache()
  }

  /// Returns a persona's prompt start, reading it if it isn't cached, and caching it only if the persona is kept.
  private func cachedPrompt(for persona: RefinePersona) throws -> CachedPrompt {
    guard let context = loaded?.context else { throw RefineError.unloaded }
    if let prompt = loaded?.prompts.prompt(for: persona) {
      return prompt
    }
    let start = ContinuousClock.now
    let prompt = try Self.readPrompt(for: persona, context: context)
    loaded?.prompts.store(prompt, for: persona)
    Self.logger.info(
      "Read \(prompt.tokens.count) prompt tokens for \(persona.id, privacy: .public) in \(ContinuousClock.now - start, privacy: .public)"
    )
    BufferCache.releaseIfEnabled()
    return prompt
  }

  /// Has the model read the start of a persona's prompt, up to where transcripts' prompts differ.
  private static func readPrompt(for persona: RefinePersona, context: ModelContext) throws -> CachedPrompt {
    let tokenizer = context.tokenizer
    // Prompts for two different transcripts share everything before the transcript.
    let first = try promptTokens(for: "a", persona: persona, tokenizer: tokenizer)
    let second = try promptTokens(for: "b", persona: persona, tokenizer: tokenizer)
    let shared = zip(first, second).prefix { $0 == $1 }.count
    // A transcript's first characters can merge with the text before them into different tokens, but never with a
    // special token, so the cached start ends at the last special token before the transcript.
    let end = first[..<shared].lastIndex { isSpecial($0, tokenizer: tokenizer) }.map { $0 + 1 } ?? 0
    let tokens = Array(first[..<end])
    let cache = newCache(for: context.model)
    if !tokens.isEmpty {
      _ = context.model(LMInput.Text(tokens: MLXArray(tokens).expandedDimensions(axis: 0)), cache: cache, state: nil)
      eval(cache)
    }
    return CachedPrompt(tokens: tokens, cache: cache)
  }

  /// A new cache for the model, in which each attention layer that only looks at its latest tokens, like most of Gemma
  /// 4's, gets a cache that can take back wrong guesses.
  private static func newCache(for model: any MLXLMCommon.LanguageModel) -> [KVCache] {
    model.newCache(parameters: nil).map(trimmable)
  }

  /// A `SlidingWindowKVCache` over the same window for a `RotatingKVCache` that never keeps its first tokens, as Gemma
  /// 4's don't, and otherwise `cache` itself. A `RotatingKVCache`'s first meta state is how many first tokens it keeps.
  private static func trimmable(_ cache: KVCache) -> KVCache {
    guard cache is RotatingKVCache, cache.metaState.first == "0", let window = cache.maxSize else { return cache }
    return SlidingWindowKVCache(window: window)
  }

  private static func promptTokens(
    for transcript: String,
    persona: RefinePersona,
    tokenizer: any MLXLMCommon.Tokenizer
  ) throws -> [Int] {
    try tokenizer.applyChatTemplate(
      messages: RefinePrompt.messages(for: transcript, persona: persona),
      tools: nil,
      // Models that can reason before answering, such as Qwen3.5, would otherwise do so by default, which makes
      // refining much slower. Templates without a thinking mode ignore it.
      additionalContext: ["enable_thinking": false]
    )
  }

  /// Whether a token is a special token, such as one that starts or ends a message, which decoding can leave out.
  private static func isSpecial(_ token: Int, tokenizer: any MLXLMCommon.Tokenizer) -> Bool {
    tokenizer.decode(tokenIds: [token], skipSpecialTokens: true).isEmpty
      && !tokenizer.decode(tokenIds: [token], skipSpecialTokens: false).isEmpty
  }
}
