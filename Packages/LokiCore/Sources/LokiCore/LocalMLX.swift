import Darwin
import Foundation

public struct LocalMLXStatus: Sendable {
  public let installed: Bool
  public let loaded: Bool
  public let progress: Double?
  public let busy: Bool
}

package enum LocalMLXError: LocalizedError {
  case busy, missing, invalid(String), tooLong, empty, unavailable, disconnected, worker(String)
  package var errorDescription: String? {
    switch self {
    case .busy: "本地模型正在使用中，请稍后重试。"
    case .missing: "请在设置中下载 Qwen3 4B 本地模型。"
    case .invalid(let name): "本地模型文件 \(name) 校验失败，请重新下载。"
    case .tooLong: "输入过长，请缩短后重试。"
    case .unavailable: "找不到本地模型辅助程序，请重新安装 Loki。"
    case .disconnected: "本地模型进程意外退出，请重试。"
    case .worker(let reason): reason
    case .empty: "请输入文字。"
    }
  }
}

public actor LocalMLX {
  public static let shared = LocalMLX()
  private let files: LocalMLXFiles
  private var progress: Double?
  private var downloadID: UUID?
  private var downloadTask: Task<Void, Error>?
  private var activeGeneration: Task<Void, Never>?
  private var warming: Task<Void, Never>?
  private var warmed = false
  private var loaded = false
  public private(set) var memoryBytes = 0
  private var process: MLXWorkerProcess?
  private let executable: @Sendable () throws -> URL
  private let idleTimeout: Duration
  private var pending: Pending?
  private var stopping: Task<Void, Never>?
  private var removing = false
  private var generating: Bool { activeGeneration != nil }
  private var idle: Task<Void, Never>?
  private var pressure: (any DispatchSourceMemoryPressure)?

  init(files: LocalMLXFiles = .init(), idleTimeout: Duration = .seconds(300),
    executable: @escaping @Sendable () throws -> URL = MLXWorkerProcess.locate) {
    self.files = files
    self.idleTimeout = idleTimeout
    self.executable = executable
  }

  public func status() async -> LocalMLXStatus {
    if let process, !process.isRunning { disconnect(process) }
    return LocalMLXStatus(installed: files.installed, loaded: loaded, progress: progress,
      busy: generating || downloadTask != nil)
  }

  public func download() async throws {
    guard downloadTask == nil, !generating, stopping == nil, !removing else { throw LocalMLXError.busy }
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
    guard downloadTask == nil, !generating, stopping == nil, !removing else { throw LocalMLXError.busy }
    removing = true
    defer { removing = false }
    await unload()
    try files.remove()
  }

  public func unload() async {
    if let stopping { return await stopping.value }
    warming?.cancel()
    activeGeneration?.cancel()
    guard let process else { return }
    disconnect(process, error: CancellationError())
    let task = Task {
      await process.shutdown()
      stopping = nil
    }
    stopping = task
    await task.value
  }

  public func prewarm() async {
    guard !Task.isCancelled, !warmed, warming == nil, stopping == nil,
      downloadTask == nil, !removing, !generating, files.installed else { return }
    idle?.cancel()
    let task = Task {
      defer {
        warming = nil
        if !generating { scheduleIdleUnload() }
      }
      // Best effort. A real turn reports any model or worker error.
      try? await request(.prewarm)
    }
    warming = task
    await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
  }

  private func scheduleIdleUnload() {
    idle?.cancel()
    guard process != nil else { return }
    idle = Task { [weak self, idleTimeout] in
      do { try await Task.sleep(for: idleTimeout) } catch { return }
      await self?.unloadIfIdle()
    }
  }

  private func unloadIfIdle() async {
    guard !Task.isCancelled, !generating else { return }
    await unload()
  }

  private struct Pending {
    let id: String
    let output: AsyncThrowingStream<String, Error>.Continuation?
    let completion: CheckedContinuation<Void, Error>
  }

  private func connect() throws -> MLXWorkerProcess {
    if let process {
      if process.isRunning { return process }
      disconnect(process)
    }
    let worker = try MLXWorkerProcess(executable: executable())
    process = worker
    Task { [weak self, weak worker, events = worker.events] in
      for await response in events {
        guard let self, let worker else { return }
        await self.receive(response, from: worker)
      }
      if let worker { await self?.disconnect(worker) }
    }
    let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
    monitor.setEventHandler { [weak self] in Task { await self?.unloadIfIdle() } }
    monitor.resume()
    pressure = monitor
    return worker
  }

  private func disconnect(_ worker: MLXWorkerProcess, error: Error = LocalMLXError.disconnected) {
    guard process === worker else { return }
    process = nil
    pressure?.cancel()
    pressure = nil
    idle?.cancel()
    idle = nil
    loaded = false
    warmed = false
    memoryBytes = 0
    pending?.completion.resume(throwing: error)
    pending = nil
  }

  private func request(_ operation: MLXRequest.Operation, messages: [[String: String]]? = nil,
    output: AsyncThrowingStream<String, Error>.Continuation? = nil) async throws {
    try Task.checkCancellation()
    let worker = try connect()
    let request = MLXRequest(op: operation, modelID: MLXRequest.model, directory: files.directory.path,
      messages: messages, maxTokens: messages == nil ? nil : 2048, temperature: messages == nil ? nil : 0.7)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        pending = Pending(id: request.id, output: output, completion: continuation)
        worker.send(request)
      }
    } onCancel: {
      Task { await self.cancel(request.id, on: worker) }
    }
  }

  private func cancel(_ id: String, on worker: MLXWorkerProcess) {
    guard process === worker, pending?.id == id else { return }
    worker.send(MLXRequest(op: .cancel, requestID: id))
    // Wait for the original terminal event before accepting a new turn.
    // Bound that wait if Metal is wedged.
    Task {
      try? await Task.sleep(for: .seconds(3))
      guard pending?.id == id else { return }
      await unload()
    }
  }

  private func receive(_ response: MLXResponse, from worker: MLXWorkerProcess) {
    guard process === worker, let pending, pending.id == response.id else { return }
    if let bytes = response.memoryBytes { memoryBytes = bytes }
    switch response.event {
    case .ready:
      loaded = true
      if pending.output != nil { return }
      warmed = true
    case .token:
      if let text = response.text { pending.output?.yield(text) }
      return
    case .done:
      break
    case .error:
      self.pending = nil
      pending.completion.resume(throwing: LocalMLXError.worker(response.message ?? "本地模型生成失败，请重试。"))
      return
    }
    self.pending = nil
    pending.completion.resume()
  }

  public func generate(messages: [[String: String]]) async throws -> AsyncThrowingStream<String, Error> {
    try Task.checkCancellation()
    // A stopped turn may still be unwinding when the next queued turn arrives.
    while let task = stopping ?? activeGeneration {
      await task.value
      try Task.checkCancellation()
    }
    guard downloadTask == nil, !removing else { throw LocalMLXError.busy }
    guard files.installed else { throw LocalMLXError.missing }
    let history = try Self.bounded(messages)
    idle?.cancel()
    let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
    let worker = Task {
      do {
        await warming?.value
        try Task.checkCancellation()
        try await request(.infer, messages: history, output: continuation)
        try Task.checkCancellation()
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
  package static func templateMessages(_ history: [[String: String]]) -> [[String: String]] {
    history.map { message in
      guard message["role"] == "assistant", let content = message["content"],
        !content.contains("</think>") else { return message }
      var formatted = message
      formatted["reasoning_content"] = ""
      formatted["content"] = "<think>\n\n</think>\n\n" + content
      return formatted
    }
  }
}

// One UTF-8 JSON object per LF. Only the engine imports MLX.
package struct MLXRequest: Codable, Sendable {
  package enum Operation: String, Codable { case prewarm, infer, cancel, unload, ping, shutdown }
  package static let model = RuntimeCapabilities.localModel.id
  package var id = UUID().uuidString
  package let op: Operation
  package var modelID: String?
  package var directory: String?
  package var messages: [[String: String]]?
  package var maxTokens: Int?
  package var temperature: Float?
  package var requestID: String?
}

package struct MLXResponse: Codable, Sendable {
  package enum Event: String, Codable { case ready, token, done, error }
  package struct Metrics: Codable, Sendable {
    package let promptTokens, reusedTokens, generatedTokens, layers: Int
    package init(promptTokens: Int, reusedTokens: Int, generatedTokens: Int, layers: Int) {
      self.promptTokens = promptTokens
      self.reusedTokens = reusedTokens
      self.generatedTokens = generatedTokens
      self.layers = layers
    }
  }
  package let id: String
  package let event: Event
  package let memoryBytes: Int?
  package let text: String?
  package let metrics: Metrics?
  package let message: String?

  package init(id: String, event: Event, memoryBytes: Int? = nil, text: String? = nil,
    metrics: Metrics? = nil, message: String? = nil) {
    self.id = id
    self.event = event
    self.memoryBytes = memoryBytes
    self.text = text
    self.metrics = metrics
    self.message = message
  }
}

final class MLXWorkerProcess: Sendable {
  private let child = Process()
  private let input: FileHandle
  private let writer = DispatchQueue(label: "Loki.MLX.stdin")
  let events: AsyncStream<MLXResponse>
  var isRunning: Bool { child.isRunning }

  static func locate() throws -> URL {
    let bundle = Bundle.main.bundleURL
    let helper = "LokiMLXWorker"
    var candidates = [bundle.appending(path: "Contents/Helpers/").appending(path: helper)]
    // An installed app must never execute a binary from a user's working directory.
    if bundle.pathExtension != "app" {
      let binary = URL(filePath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      let root = URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
      candidates += [binary.deletingLastPathComponent(), bundle.deletingLastPathComponent(),
        root.appending(path: ".build/debug"), root.appending(path: ".build/release")]
        .map { $0.appending(path: helper) }
    }
    guard let url = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
    else { throw LocalMLXError.unavailable }
    return url
  }

  init(executable: URL) throws {
    let incoming = Pipe(), outgoing = Pipe()
    input = incoming.fileHandleForWriting
    let output = outgoing.fileHandleForReading
    guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
      fcntl(input.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw LocalMLXError.unavailable }
    child.executableURL = executable
    child.standardInput = incoming
    child.standardOutput = outgoing
    child.standardError = FileHandle.standardError
    let (stream, continuation) = AsyncStream<MLXResponse>.makeStream()
    events = stream
    try child.run()
    DispatchQueue(label: "Loki.MLX.stdout").async { [child] in
      defer { continuation.finish() }
      let decoder = JSONDecoder()
      var buffer = Data()
      var chunk = [UInt8](repeating: 0, count: 16384)
      while true {
        let n = chunk.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { return }
        buffer.append(contentsOf: chunk.prefix(n))
        while let end = buffer.firstIndex(of: 10) {
          guard let event = try? decoder.decode(MLXResponse.self, from: buffer[..<end]) else {
            if child.isRunning { child.terminate() }
            return
          }
          continuation.yield(event)
          buffer.removeSubrange(...end)
        }
        guard buffer.count <= 1024 * 1024 else {
          if child.isRunning { child.terminate() }
          return
        }
      }
    }
  }

  func send(_ request: MLXRequest) {
    writer.async { [child, input] in
      do {
        var data = try JSONEncoder().encode(request)
        data.append(10)
        try input.write(contentsOf: data)
      } catch {
        if child.isRunning { child.terminate() }
      }
    }
  }

  func shutdown() async {
    send(MLXRequest(op: .unload))
    send(MLXRequest(op: .shutdown))
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [child] in
      if child.isRunning { child.terminate() }
    }
    await withCheckedContinuation { completion in
      DispatchQueue.global().async { [child] in
        child.waitUntilExit()
        completion.resume()
      }
    }
  }

  deinit { try? input.close() }
}
