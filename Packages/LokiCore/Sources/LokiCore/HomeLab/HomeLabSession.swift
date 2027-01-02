import Foundation

extension SessionStore {
  public func homeLabThread(_ id: UUID) -> ChatThread? {
    guard let thread = fetchThread(id), thread.kind == .direct, !thread.archived,
      thread.agent != nil
    else { return nil }
    return thread
  }

  /// A busy CLI may persist an input before it starts its reply. Correlate by
  /// message identity so another turn or a background worker cannot answer it.
  public func homeLabSend(_ text: String, in thread: ChatThread,
    whileConnected: @MainActor () -> Bool
  ) async -> Message? {
    let input = UUID(), reply = UUID()
    guard send(text, in: thread, preservingDraft: true, userMessageID: input, assistantMessageID: reply)
    else { return nil }
    while whileConnected() && !Task.isCancelled && !thread.archived {
      if let response = thread.messages.first(where: {
        $0.id == reply || ($0.role == .assistant && !$0.isWorkerTask && $0.sourceMessageIDs?.contains(input) == true)
      }) { return response }
      guard thread.messages.first(where: { $0.id == input })?.delivery == .pending else { return nil }
      try? await Task.sleep(for: .milliseconds(200))
    }
    return nil
  }

  public func homeLabControl(_ command: HomeLabJobControl, in thread: ChatThread) {
    let text = command.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if command.action == .start {
      if !text.isEmpty { _ = colleagueStartJob(goal: text, in: thread) }
      return
    }
    guard let id = command.jobID.flatMap(UUID.init(uuidString:)),
      let job = colleagueListJobs(in: thread).first(where: { $0.id == id })
    else { return }
    switch command.action {
    case .start: break
    case .steer:
      if !text.isEmpty {
        _ = colleagueSteerJob(id: id, note: text, expectedRevision: job.revision, in: thread)
      }
    case .pause:
      _ = colleaguePauseJob(
        id: id, reason: command.text, expectedRevision: job.revision, in: thread)
    case .resume:
      _ = colleagueResumeJob(id: id, note: command.text, expectedRevision: job.revision, in: thread)
    case .cancel: _ = colleagueCancelJob(id: id, expectedRevision: job.revision, in: thread)
    }
  }
}
