import Foundation
import LokiCore
import Synchronization

/// Only the stdin reader submits requests. Each operation drains its predecessor
/// before accessing MLX. Cancellation itself never waits behind a GPU operation.
public final class WorkerServer {
  private let asr = LocalMLXASREngine()
  private let engine = LocalMLXEngine()
  private let output: WorkerOutput
  private var current: (id: String, task: Task<Void, Never>)?

  public init(output: FileHandle) { self.output = WorkerOutput(output) }

  private func submitAudio(_ request: ASRRequest) {
    let previous = current?.task
    if request.op == .unload { previous?.cancel() }
    let task = Task.detached { [asr, output] in
      await previous?.value
      do {
        try Task.checkCancellation()
        switch request.op {
        case .load:
          guard let path = request.directory, path.hasPrefix("/") else { throw LocalMLXError.invalid("directory") }
          try await asr.load(.init(directory: URL(filePath: path)))
          output.write(.init(id: request.id, event: .ready, memoryBytes: await asr.memoryBytes))
        case .transcribe:
          guard let pcm = request.pcm16 else { throw LocalMLXError.invalid("pcm16") }
          let text = try await asr.transcribe(pcm, rate: request.sampleRate ?? 16000)
          try Task.checkCancellation()
          output.write(.init(id: request.id, event: .done, memoryBytes: await asr.memoryBytes, text: text))
        case .unload:
          await asr.unload()
          output.write(.init(id: request.id, event: .done, memoryBytes: 0))
        }
      } catch {
        output.write(.init(id: request.id, event: .error, memoryBytes: await asr.memoryBytes,
          message: error.localizedDescription))
      }
    }
    current = (request.id, task)
  }

  public func submit(_ line: String) {
    let data = Data(line.utf8)
    guard let request = try? JSONDecoder().decode(MLXRequest.self, from: data) else {
      if let audio = try? JSONDecoder().decode(ASRRequest.self, from: data) {
        submitAudio(audio)
        return
      }
      output.write(.init(id: "", event: .error, message: "Invalid request"))
      return
    }
    // A health check must not replace the cancellable job or queue behind it.
    if request.op == .ping {
      output.ping(id: request.id)
      return
    }
    let previous = current
    let cancel = request.op == .cancel && request.requestID == previous?.id
    if cancel || request.op == .unload || request.op == .shutdown { previous?.task.cancel() }
    let task = Task.detached { [engine, asr, output] in
      await previous?.task.value
      @Sendable func emit(_ event: MLXResponse.Event, memoryBytes: Int? = nil, text: String? = nil,
        metrics: MLXResponse.Metrics? = nil, message: String? = nil) {
        output.write(.init(id: request.id, event: event, memoryBytes: memoryBytes, text: text,
          metrics: metrics, message: message))
      }
      do {
        switch request.op {
        case .prewarm, .infer:
          try Task.checkCancellation()
          guard request.modelID == MLXRequest.model, let directory = request.directory,
            directory.hasPrefix("/") else { throw LocalMLXError.missing }
          try await engine.load(.init(directory: URL(filePath: directory)))
          try Task.checkCancellation()
          if request.op == .prewarm {
            try await engine.prewarm()
            emit(.ready, memoryBytes: await engine.memoryBytes)
          } else {
            guard let messages = request.messages, !messages.isEmpty else { throw LocalMLXError.empty }
            emit(.ready, memoryBytes: await engine.memoryBytes)
            let metrics = try await engine.infer(messages,
              maxTokens: min(2048, max(1, request.maxTokens ?? 2048)),
              temperature: max(0, request.temperature ?? 0.7)) { text in
                try Task.checkCancellation()
                emit(.token, text: text)
              }
            try Task.checkCancellation()
            emit(.done, memoryBytes: await engine.memoryBytes, metrics: metrics)
          }
        case .cancel:
          // Also handles a cancel crossing a just-sent done event.
          if cancel { await engine.clearPromptCache() }
          emit(.done, memoryBytes: await engine.memoryBytes)
        case .ping:
          break // Handled synchronously above.
        case .unload, .shutdown:
          await engine.unload()
          await asr.unload()
          emit(.done, memoryBytes: 0)
          if request.op == .shutdown { exit(EXIT_SUCCESS) }
        }
      } catch {
        await engine.clearPromptCache()
        emit(.error, memoryBytes: await engine.memoryBytes, message: error.localizedDescription)
      }
    }
    current = (request.id, task)
  }
}

/// Serialize synchronous health checks with streamed output. The memory figure
/// is the last snapshot from MLX, so ping never initializes or waits on Metal.
private final class WorkerOutput: Sendable {
  private let output: FileHandle
  private let memory = Mutex(0)

  init(_ output: FileHandle) { self.output = output }

  func ping(id: String) {
    memory.withLock { bytes in
      send(.init(id: id, event: .ready, memoryBytes: bytes))
    }
  }

  func write(_ response: MLXResponse) {
    memory.withLock { bytes in
      if let snapshot = response.memoryBytes { bytes = snapshot }
      send(response)
    }
  }

  private func send(_ response: MLXResponse) {
    do {
      var frame = try JSONEncoder().encode(response)
      frame.append(10)
      try output.write(contentsOf: frame)
    } catch {
      _exit(EXIT_FAILURE)
    }
  }
}
