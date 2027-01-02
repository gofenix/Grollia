import Darwin
import Foundation

package struct ASRRequest: Codable, Sendable {
  package enum Operation: String, Codable {
    case load = "asr_load", transcribe = "asr_transcribe", unload = "asr_unload"
  }
  package var id = UUID().uuidString
  package let op: Operation
  package var directory: String?
  package var pcm16: Data?
  package var sampleRate: Int?
}

public actor LocalMLXASR: LocalPCMTranscriber {
  public var isAvailable: Bool { get async { await status().installed } }
  public static let shared = LocalMLXASR()
  private let files: LocalMLXASRFiles
  private let executable: @Sendable () throws -> URL
  private let idleTimeout: Duration
  private var idle: Task<Void, Never>?
  private var pressure: (any DispatchSourceMemoryPressure)?
  private var process: ASRProcess?
  private var stopping: Task<Void, Never>?
  private var downloadTask: Task<Void, Error>?
  private var downloadID: UUID?
  private var progress: Double?
  private var busy = false
  private var loaded = false

  init(files: LocalMLXASRFiles = .init(), idleTimeout: Duration = .seconds(300),
    executable: @escaping @Sendable () throws -> URL = MLXWorkerProcess.locate) {
    self.files = files
    self.idleTimeout = idleTimeout
    self.executable = executable
  }

  public func status() async -> LocalMLXStatus {
    LocalMLXStatus(installed: files.installed, loaded: loaded && process?.isRunning == true,
      progress: progress, busy: busy || stopping != nil)
  }

  public func download() async throws {
    guard !busy, stopping == nil else { throw LocalMLXError.busy }
    busy = true
    defer { busy = false; downloadTask = nil; downloadID = nil; progress = nil }
    let id = UUID()
    downloadID = id
    progress = 0
    let task = Task { [files] in
      try await files.install { fraction in
        Task { await self.update(fraction, id: id) }
      }
    }
    downloadTask = task
    try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    await unload()
  }

  private func update(_ fraction: Double, id: UUID) {
    if id == downloadID { progress = max(progress ?? 0, fraction) }
  }

  public func cancelDownload() { downloadTask?.cancel() }

  public func remove() async throws {
    guard !busy, stopping == nil else { throw LocalMLXError.busy }
    busy = true
    defer { busy = false }
    await unload()
    try files.remove()
  }

  public func unload() async {
    if let stopping { return await stopping.value }
    guard let process else { return }
    self.process = nil
    loaded = false
    idle?.cancel()
    idle = nil
    pressure?.cancel()
    pressure = nil
    let task = Task { await process.shutdown() }
    stopping = task
    await task.value
    stopping = nil
  }

  private func unloadIfIdle() async {
    guard !busy, !Task.isCancelled else { return }
    await unload()
  }

  private func connect() throws -> ASRProcess {
    if let process, process.isRunning { return process }
    loaded = false
    let worker = try ASRProcess(executable: executable())
    process = worker
    pressure?.cancel()
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
    source.setEventHandler { [weak self] in Task { await self?.unloadIfIdle() } }
    source.resume()
    pressure = source
    return worker
  }

  private func cancel(_ worker: ASRProcess) async {
    if process === worker { await unload() }
  }

  public func transcribe(pcm16: Data, sampleRate: Int = 16000) async throws -> String {
    try Task.checkCancellation()
    guard !busy, stopping == nil else { throw LocalMLXError.busy }
    guard !pcm16.isEmpty, pcm16.count.isMultiple(of: 2), [16000, 24000, 48000].contains(sampleRate)
    else { throw LocalMLXError.worker("需要 16、24 或 48 kHz 单声道 PCM16 音频。") }
    guard files.installed else { throw LocalMLXError.worker("请先下载 Qwen3-ASR-0.6B 语音模型。") }
    idle?.cancel()
    let worker = try connect()
    busy = true
    defer { busy = false }
    do {
      let text = try await withTaskCancellationHandler {
        if !loaded {
          _ = try await worker.request(.init(op: .load, directory: files.directory.path))
          guard process === worker else { throw CancellationError() }
          loaded = true
        }
        try Task.checkCancellation()
        let result = try await worker.request(.init(op: .transcribe, pcm16: pcm16, sampleRate: sampleRate))
        try Task.checkCancellation()
        guard process === worker else { throw CancellationError() }
        return result.text ?? ""
      } onCancel: {
        Task { await self.cancel(worker) }
      }
      idle = Task { [weak self, idleTimeout] in
        do { try await Task.sleep(for: idleTimeout) } catch { return }
        await self?.unloadIfIdle()
      }
      return text
    } catch {
      await unload()
      try Task.checkCancellation()
      throw error
    }
  }
}

/// Dedicated pipe pair. Blocking reads and writes stay off the cooperative pool.
/// Exactly one response per request, including load and unload.
private final class ASRProcess: Sendable {
  private let child = Process()
  private let input: FileHandle
  private let output: FileHandle
  private let queue = DispatchQueue(label: "Loki.ASR.pipe")
  var isRunning: Bool { child.isRunning }

  init(executable: URL) throws {
    let incoming = Pipe(), outgoing = Pipe()
    input = incoming.fileHandleForWriting
    output = outgoing.fileHandleForReading
    guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
      fcntl(input.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw LocalMLXError.unavailable }
    child.executableURL = executable
    child.standardInput = incoming
    child.standardOutput = outgoing
    child.standardError = FileHandle.standardError
    try child.run()
  }

  func request(_ request: ASRRequest) async throws -> MLXResponse {
    try await withCheckedThrowingContinuation { completion in
      queue.async { [input, output] in
        do {
          var frame = try JSONEncoder().encode(request)
          frame.append(10)
          try input.write(contentsOf: frame)
          var data = Data()
          while data.last != 10 {
            let part = output.availableData
            guard !part.isEmpty, data.count + part.count <= 1024 * 1024 else { throw LocalMLXError.disconnected }
            data.append(part)
          }
          let response = try JSONDecoder().decode(MLXResponse.self, from: data)
          guard response.id == request.id else { throw LocalMLXError.disconnected }
          if response.event == .error { throw LocalMLXError.worker(response.message ?? "语音识别失败。") }
          guard response.event == (request.op == .load ? .ready : .done) else { throw LocalMLXError.disconnected }
          completion.resume(returning: response)
        } catch { completion.resume(throwing: error) }
      }
    }
  }

  func shutdown() async {
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [child] in
      if child.isRunning { child.terminate() }
    }
    if isRunning { _ = try? await request(.init(op: .unload)) }
    try? input.close()
    await withCheckedContinuation { completion in
      DispatchQueue.global().async { [child] in
        child.waitUntilExit()
        completion.resume()
      }
    }
  }

  deinit { try? input.close() }
}
