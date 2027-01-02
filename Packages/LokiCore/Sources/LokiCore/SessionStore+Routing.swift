import Foundation
import SwiftData

extension SessionStore {
  func routeViews(in thread: ChatThread, revisions: [UUID: Int] = [:]) -> [RouteTaskView] {
    thread.messages.compactMap { message in
      guard message.dispatchedTask != nil, !message.hidden else { return nil }
      if let record = delegationTask(forWorker: message.id), record.workerMessageID != message.id { return nil }
      let status = message.run?.status
      let running = status == .running || (message.run == nil && !message.hidden)
      let finished = status.map { $0 != .running } ?? false
      let persisted = delegationTask(forWorker: message.id)?.revision ?? 1
      return RouteTaskView(
        id: message.id, revision: revisions[message.id] ?? persisted, running: running, finished: finished)
    }
  }

  /// Explicit `/loki` commands work on every runtime, including when routing is off.
  @discardableResult
  func applyExplicitCommand(_ text: String, in thread: ChatThread, revisions: [UUID: Int] = [:],
    routeRevision: Int = 1, sourceIDs: [UUID] = []) throws -> String? {
    guard let command = ExplicitCommand.parse(text) else { return nil }
    guard thread.kind == .direct, !thread.archived, thread.agent != nil else {
      throw RuntimeFailure("此会话不可用。")
    }
    if case .status(let id) = command {
      return statusText(for: id, in: thread, revisions: revisions)
    }
    if let id = command.routeDecision()?.actions?.first?.taskID, delegationTask(id: id)?.threadID != thread.id {
      guard let worker = thread.messages.first(where: { $0.id == id }),
        worker.isWorkerTask, ensureDelegation(for: worker)?.workerMessageID == id else {
        throw RuntimeFailure("无法在此对话中识别所请求的任务。")
      }
    }
    return try applyExplicitViaDelegation(command, in: thread, sourceIDs: sourceIDs)
  }

  /// Parse and apply a Router reply only after origin, version and revision checks.
  func applyGatedDecision(_ output: String, origin: ActionOrigin, to reply: Message,
    in thread: ChatThread, revisions: [UUID: Int], routeRevision: Int, requireRevision: Bool
  ) throws -> (stopped: [UUID], steered: [(worker: Message, note: String)]) {
    let decision = try RouterDecision.parseForExecution(output, origin: origin)
    let views = routeViews(in: thread, revisions: revisions)
    let gated = try RouteGate.validate(
      decision, origin: origin, views: views, routeRevision: routeRevision,
      requireRevision: requireRevision)
    return try applyDecision(gated, to: reply, in: thread)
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

  private func statusText(for id: UUID?, in thread: ChatThread, revisions: [UUID: Int]) -> String {
    if let runtime = thread.agent?.runtime, RuntimeCapabilities.usesColleagueMotherboard(runtime) {
      let jobs = colleagueListJobs(in: thread).filter { id == nil || $0.id == id }
      let summaries = jobs.compactMap { colleagueShowJob(id: $0.id, in: thread) }
      return summaries.isEmpty ? "当前没有可报告的后台任务。" : summaries.joined(separator: "\n\n")
    }
    let views = routeViews(in: thread, revisions: revisions)
    let selected = id.map { wanted in views.filter { $0.id == wanted } } ?? views
    if selected.isEmpty { return "当前没有可报告的后台任务。" }
    return selected.map { view in
      let task = thread.messages.first { $0.id == view.id }?.dispatchedTask ?? ""
      let state = delegationTask(forWorker: view.id)?.status.rawValue
        ?? (view.running ? "running" : (view.finished ? "finished" : "queued"))
      return "\(view.id.uuidString) rev=\(view.revision) \(state) \(task)"
    }.joined(separator: "\n")
  }
}
