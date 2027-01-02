import Foundation

/// No CLI, tools, automatic memory injection, model download or cloud fallback.
@MainActor final class LocalChatAdapter: RuntimeConnection {
  typealias Generate = @MainActor ([[String: String]]) async throws -> AsyncThrowingStream<String, Error>
  private let generate: Generate
  private let history: [[String: String]]
  private var task: Task<Void, Never>?
  let permissions: [PermissionRequest] = []
  let acceptsSteering = false

  init(history: [[String: String]], generate: @escaping Generate) {
    self.history = history
    self.generate = generate
  }

  func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image], session: @escaping (String) -> Void,
    emit: @escaping (RuntimeEvent) -> Void) throws {
    guard images.isEmpty else { throw RuntimeFailure("本地模型仅支持文字。") }
    // Preserve the caller's filtered history and verbatim instructions. Model-specific
    // formatting belongs after history bounding, never in persisted chat content.
    let messages = history + [["role": "user", "content": prompt]]
    task = Task { [generate] in
      do {
        try Task.checkCancellation()
        let stream = try await generate(messages)
        var receivedText = false
        for try await chunk in stream {
          try Task.checkCancellation()
          if !receivedText { receivedText = chunk.contains { !$0.isWhitespace } }
          if !chunk.isEmpty { emit(.text(chunk)) }
        }
        guard !Task.isCancelled else { return }
        emit(receivedText ? .done : .error("本地模型未生成内容，请重试。"))
      } catch {
        if !Task.isCancelled { emit(.error(error.localizedDescription)) }
      }
    }
  }

  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("本地模型不支持中途补充。")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { task?.cancel() }
}
