import Foundation
import LokiCore
import MLX
import MLXLLM
import MLXLMCommon

enum LocalMLXPrefixCachePlan: Equatable {
  case fresh
  case reuse(keep: Int, trim: Int)

  init(cachedTokens: [Int], promptTokens: [Int], cacheOffset: Int?, canTrim: Bool) {
    guard !promptTokens.isEmpty, !cachedTokens.isEmpty, cacheOffset == cachedTokens.count else {
      self = .fresh
      return
    }
    var common = 0
    while common < min(cachedTokens.count, promptTokens.count),
      cachedTokens[common] == promptTokens[common] { common += 1 }
    // TokenIterator needs a nonempty suffix to compute the first logits.
    let keep = min(common, promptTokens.count - 1)
    let trim = cachedTokens.count - keep
    self = trim == 0 || canTrim ? .reuse(keep: keep, trim: trim) : .fresh
  }

  /// A failed or partial trim invalidates the whole cache.
  func apply(to cache: [KVCache]) -> Int? {
    guard case .reuse(let keep, let trim) = self, !cache.isEmpty,
      cache.allSatisfy({ $0.offset == keep + trim }) else { return nil }
    if trim > 0 {
      // MLXLMCommon 2.31.3's trimPromptCache only calls cache.first?.trim.
      guard canTrimPromptCache(cache), trimPromptCache(cache, numTokens: trim) == trim else { return nil }
      for layer in cache.dropFirst() where layer.offset != keep {
        guard layer.offset == keep + trim, layer.trim(trim) == trim else { return nil }
      }
    }
    return cache.allSatisfy { $0.offset == keep } ? keep : nil
  }
}

/// The server serializes model operations, including cancellation cleanup.
actor LocalMLXEngine {
  private var container: ModelContainer?
  private var directory: URL?
  private var cachedModelID: String?
  private var cachedTokens: [Int] = []
  private var cachedKVCache: [KVCache] = []
  private var hasWarmedShaders = false

  var memoryBytes: Int {
    guard container != nil else { return 0 }
    return Memory.activeMemory + Memory.cacheMemory
  }

  func unload() {
    clearPromptCache()
    hasWarmedShaders = false
    directory = nil
    guard container != nil else { return }
    container = nil
    Memory.clearCache()
  }

  func load(_ files: LocalMLXFiles) async throws {
    if directory == files.directory, container != nil { return }
    unload()
    try files.verifyFast()
    try Task.checkCancellation()
    Memory.cacheLimit = 128 * 1024 * 1024
    container = try await LLMModelFactory.shared.loadContainer(
      configuration: .init(directory: files.directory))
    directory = files.directory
  }

  func clearPromptCache() {
    cachedModelID = nil
    cachedTokens = []
    cachedKVCache = []
  }

  private static func parameters(maxTokens: Int, temperature: Float = 0.7) -> GenerateParameters {
    GenerateParameters(maxTokens: maxTokens, temperature: temperature, topP: 0.8, topK: 20)
  }

  /// Exercise both prompt and single-token decode kernels without touching chat state.
  func prewarm() async throws {
    guard let loaded = container, !hasWarmedShaders else { return }
    try await loaded.perform { context in
      try Task.checkCancellation()
      let parameters = Self.parameters(maxTokens: 1)
      let cache = context.model.newCache(parameters: parameters)
      defer { MLX.Stream().synchronize() }
      var iterator = try TokenIterator(input: LMInput(tokens: MLXArray([0, 1])),
        model: context.model, cache: cache, parameters: parameters)
      try Task.checkCancellation()
      _ = iterator.next()
    }
    try Task.checkCancellation()
    hasWarmedShaders = true
  }

  func infer(_ history: [[String: String]], maxTokens: Int, temperature: Float,
    output: @escaping @Sendable (String) throws -> Void) async throws -> MLXResponse.Metrics {
    guard let model = container else { throw LocalMLXError.missing }
    try Task.checkCancellation()
    var messages = LocalMLX.templateMessages(history)
    let firstTurn = history.first?["role"] == "system" ? 1 : 0
    while true {
      let input = try await model.prepare(input: UserInput(messages: messages,
        additionalContext: ["enable_thinking": false]))
      try Task.checkCancellation()
      if input.text.tokens.size <= 8192 {
        let tokens = input.text.tokens.asArray(Int32.self).map(Int.init)
        guard !tokens.isEmpty else { throw LocalMLXError.empty }
        return try await decode(tokens, model: model, maxTokens: maxTokens,
          temperature: temperature, output: output)
      }
      guard messages.count > firstTurn + 1 else { throw LocalMLXError.tooLong }
      messages.remove(at: firstTurn)
      if messages[firstTurn]["role"] == "assistant" { messages.remove(at: firstTurn) }
    }
  }

  // KVCache isn't Sendable. The actor relinquishes its only references before
  // perform, and reacquires them only after the iterator and Metal stream drain.
  private struct CacheTransfer: @unchecked Sendable {
    let layers: [KVCache]
  }

  private func decode(_ prompt: [Int], model: ModelContainer, maxTokens: Int,
    temperature: Float, output: @escaping @Sendable (String) throws -> Void) async throws -> MLXResponse.Metrics {
    let modelID = await model.configuration.name
    if cachedModelID != modelID { clearPromptCache() }
    let plan = LocalMLXPrefixCachePlan(cachedTokens: cachedTokens, promptTokens: prompt,
      cacheOffset: cachedKVCache.first?.offset, canTrim: canTrimPromptCache(cachedKVCache))
    let keep = plan.apply(to: cachedKVCache)
    let previous = CacheTransfer(layers: keep == nil ? [] : cachedKVCache)
    clearPromptCache()
    let (completed, allTokens) = try await model.perform { context in
      try Task.checkCancellation()
      let parameters = Self.parameters(maxTokens: maxTokens, temperature: temperature)
      let cache = previous.layers.isEmpty ? context.model.newCache(parameters: parameters) : previous.layers
      let input = LMInput(tokens: MLXArray(Array(prompt.dropFirst(keep ?? 0))))
      let tokens = try Self.streamTokens(prompt, input: input, context: context,
        cache: cache, parameters: parameters, output: output)
      return (CacheTransfer(layers: cache), tokens)
    }
    try Task.checkCancellation()
    let metrics = MLXResponse.Metrics(promptTokens: prompt.count, reusedTokens: keep ?? 0,
      generatedTokens: allTokens.count - prompt.count, layers: completed.layers.count)
    guard let offset = completed.layers.first?.offset, offset >= prompt.count,
      offset <= allTokens.count, completed.layers.allSatisfy({ $0.offset == offset }) else { return metrics }
    cachedModelID = modelID
    cachedTokens = Array(allTokens.prefix(offset))
    cachedKVCache = completed.layers
    return metrics
  }

  private static func streamTokens(_ prompt: [Int], input: LMInput, context: ModelContext,
    cache: [KVCache], parameters: GenerateParameters,
    output: @Sendable (String) throws -> Void) throws -> [Int] {
    // Match MLXLMCommon's text stream, but retain raw IDs including the terminal
    // token. next() feeds the returned ID into KV before sampling its successor.
    defer { MLX.Stream().synchronize() }
    var iterator = try TokenIterator(input: input, model: context.model, cache: cache, parameters: parameters)
    let tokenizer = context.tokenizer
    var stops = context.configuration.eosTokenIds
    if let eos = tokenizer.eosTokenId { stops.insert(eos) }
    for token in context.configuration.extraEOSTokens {
      if let id = tokenizer.convertTokenToId(token) { stops.insert(id) }
    }
    var detokenizer = NaiveStreamingDetokenizer(tokenizer: tokenizer)
    let processor = ToolCallProcessor(format: context.configuration.toolCallFormat ?? .json)
    var allTokens = prompt
    while !Task.isCancelled, let token = iterator.next() {
      try Task.checkCancellation()
      allTokens.append(token)
      if token == tokenizer.unknownTokenId || stops.contains(token) { break }
      detokenizer.append(token: token)
      if let chunk = detokenizer.next(), let text = processor.processChunk(chunk),
        !text.isEmpty { try output(text) }
    }
    try Task.checkCancellation()
    return allTokens
  }
}
