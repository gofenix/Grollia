import Foundation

extension SessionStore {
  public func homeLabThread(_ id: UUID) -> ChatThread? {
    guard let thread = fetchThread(id), thread.kind == .direct, !thread.archived,
      thread.agent != nil
    else { return nil }
    return thread
  }

  public func homeLabSend(_ text: String, in thread: ChatThread) -> Message? {
    let before = thread.orderedMessages.last?.sequence ?? -1
    guard send(text, in: thread, preservingDraft: true) else { return nil }
    return thread.orderedMessages.last { $0.role == .assistant && $0.sequence > before }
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
