import Foundation
import MLX
import MLXLLM
import MLXLMCommon

public struct LocalMLXStatus: Sendable {
  public let installed: Bool
  public let loaded: Bool
  public let progress: Double?
  public let busy: Bool
}

enum LocalMLXError: LocalizedError {
  case busy, missing, invalid(String), tooLong, empty
  var errorDescription: String? {
    switch self {
    case .busy: "本地模型正在使用中，请稍后重试。"
    case .missing: "请在设置中下载 Qwen3 4B 本地模型。"
    case .invalid(let name): "本地模型文件 \(name) 校验失败，请重新下载。"
    case .tooLong: "输入过长，请缩短后重试。"
    case .empty: "请输入文字。"
    }
  }
}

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

/// One set of weights and one exact token prefix per process.
public actor LocalMLX {
  public static let shared = LocalMLX()
  private let files: LocalMLXFiles
  private var container: ModelContainer?
  private var progress: Double?
  private var downloadID: UUID?
  private var downloadTask: Task<Void, Error>?
  private var activeGeneration: Task<Void, Never>?
  private var loadingTask: Task<ModelContainer, Error>?
  private var cachedModelID: String?
  private var cachedTokens: [Int] = []
  private var cachedKVCache: [KVCache] = []
  private var hasWarmedShaders = false
  private var warmingShaders = false
  private var generating: Bool { activeGeneration != nil }
  private var idle: Task<Void, Never>?
  private var pressure: (any DispatchSourceMemoryPressure)?

  init(files: LocalMLXFiles = .init()) {
    self.files = files
  }

  public func status() async -> LocalMLXStatus {
    LocalMLXStatus(installed: files.installed, loaded: container != nil, progress: progress,
      busy: generating || downloadTask != nil)
  }

  public func download() async throws {
    guard downloadTask == nil, !generating else { throw LocalMLXError.busy }
    let id = UUID()
    downloadID = id
    progress = 0
    let task = Task { [files] in
      try await files.install { fraction in
        Task { await self.updateProgress(fraction, id: id) }
      }
    }
    downloadTask = task
    defer { progress = nil; downloadTask = nil; downloadID = nil }
    try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    await unload()
  }

  private func updateProgress(_ value: Double, id: UUID) {
    if id == downloadID { progress = max(progress ?? 0, value) }
  }

  public func cancelDownload() async { downloadTask?.cancel() }

  public func remove() async throws {
    guard downloadTask == nil, !generating else { throw LocalMLXError.busy }
    await unload()
    try files.remove()
  }

  public func unload() async {
    guard !generating else { return }
    loadingTask?.cancel()
    loadingTask = nil
    clearPromptCache()
    hasWarmedShaders = false
    guard container != nil else { return }
    idle?.cancel()
    idle = nil
    pressure?.cancel()
    pressure = nil
    container = nil
    Memory.clearCache()
  }

  private func clearPromptCache() {
    cachedModelID = nil
    cachedTokens = []
    cachedKVCache = []
  }

  private static func parameters(maxTokens: Int) -> GenerateParameters {
    GenerateParameters(maxTokens: maxTokens, temperature: 0.7, topP: 0.8, topK: 20)
  }

  /// Exercise both prompt and single-token decode kernels without touching chat state.
  public func prewarm() async {
    guard !Task.isCancelled, !hasWarmedShaders, !warmingShaders, loadingTask == nil,
      downloadTask == nil, !generating, files.installed else { return }
    do {
      let loaded = try await model()
      guard container === loaded, !generating, downloadTask == nil else { return }
      warmingShaders = true
      defer {
        warmingShaders = false
        if container === loaded, !generating { scheduleIdleUnload() }
      }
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
      if container === loaded { hasWarmedShaders = true }
    } catch {
      // Best effort: actual generate() will surface any real error.
    }
  }

  private func scheduleIdleUnload() {
    idle?.cancel()
    guard container != nil else { return }
    idle = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(300)) } catch { return }
      await self?.unload()
    }
  }

  private func model() async throws -> ModelContainer {
    if let container { return container }
    if let loading = loadingTask {
      return try await loading.value
    }
    let files = self.files
    let task = Task<ModelContainer, Error> {
      try await files.verifyFastDetached()
      try Task.checkCancellation()
      Memory.cacheLimit = 128 * 1024 * 1024
      return try await LLMModelFactory.shared.loadContainer(
        configuration: .init(directory: files.directory))
    }
    loadingTask = task
    do {
      let model = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
      guard loadingTask == task else { throw CancellationError() }
      loadingTask = nil
      container = model
      if pressure == nil {
        let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
        monitor.setEventHandler { [weak self] in Task { await self?.unload() } }
        monitor.resume()
        pressure = monitor
      }
      return model
    } catch {
      if loadingTask == task { loadingTask = nil }
      throw error
    }
  }

  public func generate(messages: [[String: String]]) async throws -> AsyncThrowingStream<String, Error> {
    try Task.checkCancellation()
    // A stopped turn may still be unwinding when the next queued turn arrives.
    while let activeGeneration {
      await activeGeneration.value
      try Task.checkCancellation()
    }
    guard downloadTask == nil else { throw LocalMLXError.busy }
    guard files.installed else { throw LocalMLXError.missing }
    let history = try Self.bounded(messages)
    idle?.cancel()
    let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
    let worker = Task {
      do {
        try await infer(history, output: continuation)
        try Task.checkCancellation()
        generationFinished()
        continuation.finish()
      } catch {
        clearPromptCache()
        generationFinished()
        continuation.finish(throwing: error)
      }
    }
    activeGeneration = worker
    continuation.onTermination = { if case .cancelled = $0 { worker.cancel() } }
    return stream
  }

  private func generationFinished() {
    activeGeneration = nil
    scheduleIdleUnload()
  }

  /// Preserve the instructions and latest request. Only discard older turns.
  static func bounded(_ messages: [[String: String]]) throws -> [[String: String]] {
    guard let last = messages.last, last["role"] == "user", let prompt = last["content"],
      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalMLXError.empty }
    let system = messages.prefix(1).filter { $0["role"] == "system" }
    var budget = 24_000 - prompt.utf8.count - (system.first?["content"]?.utf8.count ?? 0)
    guard budget >= 0 else { throw LocalMLXError.tooLong }
    var recent = [last]
    for item in messages.dropFirst(system.count).dropLast().reversed().prefix(24) {
      budget -= item["content"]?.utf8.count ?? 0
      if budget < 0 { break }
      recent.append(item)
    }
    if recent.last?["role"] == "assistant" { recent.removeLast() }
    return system + recent.reversed()
  }

  /// Qwen3 adds this empty block when generating with thinking disabled, but
  /// strips it from historical replies unless reasoning_content is explicit.
  static func templateMessages(_ history: [[String: String]]) -> [[String: String]] {
    history.map { message in
      guard message["role"] == "assistant", let content = message["content"],
        !content.contains("</think>") else { return message }
      var formatted = message
      formatted["reasoning_content"] = ""
      formatted["content"] = "<think>\n\n</think>\n\n" + content
      return formatted
    }
  }

  private func infer(_ history: [[String: String]],
    output: AsyncThrowingStream<String, Error>.Continuation) async throws {
    let model = try await model()
    try Task.checkCancellation()
    var messages = Self.templateMessages(history)
    let firstTurn = history.first?["role"] == "system" ? 1 : 0
    while true {
      let input = try await model.prepare(input: UserInput(messages: messages,
        additionalContext: ["enable_thinking": false]))
      try Task.checkCancellation()
      if input.text.tokens.size <= 8192 {
        let tokens = input.text.tokens.asArray(Int32.self).map(Int.init)
        guard !tokens.isEmpty else { throw LocalMLXError.empty }
        try await decode(tokens, model: model, output: output)
        return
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

  private func decode(_ prompt: [Int], model: ModelContainer,
    output: AsyncThrowingStream<String, Error>.Continuation) async throws {
    let modelID = await model.configuration.name
    if cachedModelID != modelID { clearPromptCache() }
    let plan = LocalMLXPrefixCachePlan(cachedTokens: cachedTokens, promptTokens: prompt,
      cacheOffset: cachedKVCache.first?.offset, canTrim: canTrimPromptCache(cachedKVCache))
    let keep = plan.apply(to: cachedKVCache)
    let previous = CacheTransfer(layers: keep == nil ? [] : cachedKVCache)
    clearPromptCache()
    let (completed, allTokens) = try await model.perform { context in
      try Task.checkCancellation()
      let parameters = Self.parameters(maxTokens: 2048)
      let cache = previous.layers.isEmpty ? context.model.newCache(parameters: parameters) : previous.layers
      let input = LMInput(tokens: MLXArray(Array(prompt.dropFirst(keep ?? 0))))
      let tokens = try Self.streamTokens(prompt, input: input, context: context,
        cache: cache, parameters: parameters, output: output)
      return (CacheTransfer(layers: cache), tokens)
    }
    try Task.checkCancellation()
    guard let offset = completed.layers.first?.offset, offset >= prompt.count,
      offset <= allTokens.count, completed.layers.allSatisfy({ $0.offset == offset }) else { return }
    cachedModelID = modelID
    cachedTokens = Array(allTokens.prefix(offset))
    cachedKVCache = completed.layers
  }

  private static func streamTokens(_ prompt: [Int], input: LMInput, context: ModelContext,
    cache: [KVCache], parameters: GenerateParameters,
    output: AsyncThrowingStream<String, Error>.Continuation) throws -> [Int] {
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
        case .terminated = output.yield(text) { throw CancellationError() }
    }
    try Task.checkCancellation()
    return allTokens
  }
}

private extension LocalMLXFiles {
  @concurrent func verifyFastDetached() async throws { try verifyFast() }
}
