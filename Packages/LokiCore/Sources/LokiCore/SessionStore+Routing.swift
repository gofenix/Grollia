import Foundation
import SwiftData

extension SessionStore {
  /// Explicit `/loki` commands work on every runtime, including when routing is off.
  @discardableResult
  func applyExplicitCommand(_ text: String, in thread: ChatThread, sourceIDs: [UUID] = []) throws -> String? {
    guard let command = ExplicitCommand.parse(text) else { return nil }
    guard thread.kind == .direct, !thread.archived, thread.agent != nil else {
      throw RuntimeFailure("此会话不可用。")
    }
    if case .status(let id) = command {
      return statusText(for: id, in: thread)
    }
    if let id = command.targetID, delegationTask(id: id)?.threadID != thread.id {
      guard let worker = thread.messages.first(where: { $0.id == id }),
        worker.isWorkerTask, ensureDelegation(for: worker)?.workerMessageID == id else {
        throw RuntimeFailure("无法在此对话中识别所请求的任务。")
      }
    }
    return try applyExplicitViaDelegation(command, in: thread, sourceIDs: sourceIDs)
  }

  func retainedHandoff(in thread: ChatThread, runtime: RuntimeKind, continuityKey: String)
    -> RetainedSessionHandoff.Decision
  {
    let history = HandoffHistory(
      messages: thread.messages, runtime: runtime, sessionID: thread.cliSessionID
        ?? thread.runtimeSession(for: runtime.rawValue)?.sessionID)
    return RetainedSessionHandoff.decide(
      saved: thread.runtimeSession(for: runtime.rawValue), continuityKey: continuityKey,
      history: history)
  }

  /// Worker text stays the CLI bytes. Routing must not rewrite or invent a wrap-up here.
  func preservedWorkerOutput(_ worker: Message) -> String { worker.text }

  private func applyExplicitViaDelegation(_ command: ExplicitCommand, in thread: ChatThread, sourceIDs: [UUID]) throws
    -> String?
  {
    switch command {
    case .status:
      return nil
    case .start(let task):
      let result = applyDelegationCommand(
        DelegationCommand(kind: .start, threadID: thread.id, prompt: task, sourceMessageIDs: sourceIDs))
      guard result.accepted else { throw RuntimeFailure(result.reason ?? "无法启动任务。") }
      return "已接收后台任务。"
    case .stop(let id, let revision):
      return try submitDelegation(.cancel, id: id, revision: revision)
    case .steer(let id, let note, let revision):
      return try submitDelegation(.steer, id: id, revision: revision, note: note)
    case .revise(let id, let task, let revision):
      return try submitDelegation(.revise, id: id, revision: revision, prompt: task)
    case .retry(let id, let revision):
      return try submitDelegation(.retry, id: id, revision: revision)
    }
  }

  private func submitDelegation(_ kind: DelegationCommandKind, id: UUID, revision: Int?,
    prompt: String? = nil, note: String? = nil) throws -> String?
  {
    guard delegationSnapshot(for: id) != nil else { return nil }
    let expected = revision ?? delegationSnapshot(for: id)?.revision
    let result = applyDelegationCommand(
      DelegationCommand(
        kind: kind, taskID: id, expectedRevision: expected, prompt: prompt, note: note))
    guard result.accepted else {
      throw RuntimeFailure(result.reason ?? "任务版本已过期，已拒绝这条指令。")
    }
    return "已处理显式任务指令。"
  }

  private func statusText(for id: UUID?, in thread: ChatThread) -> String {
    if let runtime = thread.agent?.runtime, RuntimeCapabilities.usesColleagueMotherboard(runtime) {
      let jobs = colleagueListJobs(in: thread).filter { id == nil || $0.id == id }
      let summaries = jobs.compactMap { colleagueShowJob(id: $0.id, in: thread) }
      return summaries.isEmpty ? "当前没有可报告的后台任务。" : summaries.joined(separator: "\n\n")
    }
    let summaries = thread.messages.compactMap { message -> String? in
      guard let task = message.dispatchedTask, !message.hidden, id == nil || message.id == id else { return nil }
      let record = delegationTask(forWorker: message.id)
      if let record, record.workerMessageID != message.id { return nil }
      let revision = record?.revision ?? 1
      let state = record?.status.rawValue ?? (message.run?.status == .running || message.run == nil ? "running" : "finished")
      return "\(message.id.uuidString) rev=\(revision) \(state) \(task)"
    }
    return summaries.isEmpty ? "当前没有可报告的后台任务。" : summaries.joined(separator: "\n")
  }
}
