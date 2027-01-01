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

/// One set of weights per process. Each turn starts with a new KV cache.
public actor LocalMLX {
  public static let shared = LocalMLX()
  private let files: LocalMLXFiles
  private var container: ModelContainer?
  private var progress: Double?
  private var downloadID: UUID?
  private var downloadTask: Task<Void, Error>?
  private var activeGeneration: Task<Void, Never>?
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
    guard !generating, container != nil else { return }
    idle?.cancel()
    idle = nil
    pressure?.cancel()
    pressure = nil
    container = nil
    Memory.clearCache()
  }

  private func model() async throws -> ModelContainer {
    if let container { return container }
    try await files.verifyDetached()
    try Task.checkCancellation()
    Memory.cacheLimit = 128 * 1024 * 1024
    let model = try await LLMModelFactory.shared.loadContainer(
      configuration: .init(directory: files.directory))
    container = model
    let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
    monitor.setEventHandler { [weak self] in Task { await self?.unload() } }
    monitor.resume()
    pressure = monitor
    return model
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
        generationFinished()
        continuation.finish()
      } catch {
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
    guard container != nil else { return }
    idle = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(300)) } catch { return }
      await self?.unload()
    }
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

  private func infer(_ history: [[String: String]],
    output: AsyncThrowingStream<String, Error>.Continuation) async throws {
    let model = try await model()
    try Task.checkCancellation()
    var messages = history
    let firstTurn = history.first?["role"] == "system" ? 1 : 0
    while true {
      let input = try await model.prepare(input: UserInput(messages: messages,
        additionalContext: ["enable_thinking": false]))
      try Task.checkCancellation()
      if input.text.tokens.size <= 8192 {
        let (stream, computation) = try await model.perform(nonSendable: input) { context, prepared in
          let iterator = try TokenIterator(input: prepared, model: context.model,
            parameters: GenerateParameters(maxTokens: 2048, temperature: 0.7, topP: 0.8, topK: 20))
          return generateTask(promptTokenCount: prepared.text.tokens.size,
            modelConfiguration: context.configuration, tokenizer: context.tokenizer, iterator: iterator)
        }
        // Stream termination can precede the last Metal kernel. Wait for the
        // generator itself before another turn uses these weights or unloads them.
        await withTaskCancellationHandler {
          for await event in stream {
            if Task.isCancelled { break }
            if case .chunk(let text) = event { output.yield(text) }
          }
          await computation.value
        } onCancel: {
          computation.cancel()
        }
        try Task.checkCancellation()
        return
      }
      guard messages.count > firstTurn + 1 else { throw LocalMLXError.tooLong }
      messages.remove(at: firstTurn)
      if messages[firstTurn]["role"] == "assistant" { messages.remove(at: firstTurn) }
    }
  }
}

private extension LocalMLXFiles {
  @concurrent func verifyDetached() async throws { try verify() }
}
