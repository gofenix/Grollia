import Foundation
import SwiftData

extension SessionStore {
  func queueWorkerWrapUp(_ worker: Message, in thread: ChatThread) {
    guard thread.kind == .direct, !thread.archived,
      let agent = thread.agent,
      RuntimeCapabilities.supportsPersonalAgent(agent.runtime),
      worker.isWorkerTask,
      let status = worker.run?.status,
      status == .completed || status == .failed else { return }
    pendingWorkerWrapUps[thread.id] = worker.id
  }
  func flushWorkerWrapUp(in thread: ChatThread) {
    guard let workerID = pendingWorkerWrapUps[thread.id],
      let worker = thread.messages.first(where: { $0.id == workerID }),
      !isBusy(thread),
      !scheduleRunning("wrap", in: thread) else { return }
    pendingWorkerWrapUps.removeValue(forKey: thread.id)
    _ = startWorkerWrapUp(worker, in: thread)
  }
  /// A wrap-up uses its own tool-free process.
  @discardableResult
  func startWorkerWrapUp(_ worker: Message, in thread: ChatThread) -> Bool {
    guard let agent = thread.agent,
      RuntimeCapabilities.supportsPersonalAgent(agent.runtime),
      !isBusy(thread),
      !scheduleRunning("wrap", in: thread),
      directBinary(agent.runtime, in: thread) != nil else { return false }
    let failed = worker.run?.status == .failed
    let task = (worker.dispatchedTask ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let result = worker.displayReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
    let clipped = result.isEmpty
      ? (failed ? (worker.run?.errorMessage ?? "（无正文）") : "（无正文）")
      : String(result.prefix(2500))
    let prompt = """
      你刚在后台\(failed ? "碰壁了" : "忙完一件事")。现在用你自己的口吻跟主人说一声，\
      像同事敲完回一句：一两句就够，点出要点或卡在哪。

      不要复述整段原文，不要再派新任务，不要写 ⟦route⟧ / ⟦dispatch⟧，不要调用工具。\
      不要说「后台任务完成了」这种系统腔。没什么可说就只回复 GROLLIA_SILENT。

      刚才在忙：\(task.isEmpty ? "（无说明）" : task)
      结果摘录：
      \(clipped)
      """
    let (reply, run) = appendProactiveTurn(prompt, schedule: "wrap", in: thread, agent: agent, at: .now)
    guard save() else { return false }
    startTurn(prompt, reply: reply, run: run, in: thread, agent: agent, isolated: true)
    return true
  }
  func finishWorkerWrapUp(_ reply: Message, in thread: ChatThread, failure: String?) {
    let pending = clearTurnState(reply) ?? ""
    let body = reply.text.isEmpty ? pending : reply.text
    if let run = reply.run {
      run.errorMessage = failure.map(TracePrivacy.redact)
      finishRun(run, reply: reply, in: thread, status: failure == nil ? .completed : .failed)
    }
    reply.thinking = ""
    hideSchedulePrompt(of: reply, in: thread)
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if failure != nil || trimmed.isEmpty || RoomPolicy.normalized(trimmed) == "grollia_silent" {
      reply.hidden = true
      reply.text = ""
    } else {
      reply.hidden = false
      reply.isProactive = true
      reply.text = trimmed
      markReplyUnread(reply, in: thread)
      thread.updatedAt = .now
    }
    clearScheduleTrace(reply)
    if thread.contextCursor < reply.sequence {
      thread.contextCursor = reply.sequence
      thread.syncRuntimeCursor()
    }
    let failed = failure != nil || reply.run?.status == .failed
    guard save() else {
      stopWorkerProcess(reply.id)
      return
    }
    finishWorkerProcess(reply.id, failed: failed)
  }

  public func shouldSpeakUp(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard thread.kind == .direct, !thread.archived, let agent = thread.agent,
      agent.enabled, agent.proactiveMinutes > 0, !isBusy(thread) else { return false }
    let quiet = TimeInterval(agent.proactiveMinutes * 60)
    guard now.timeIntervalSince(thread.updatedAt) >= quiet else { return false }
    if let last = agent.lastProactiveAt, now.timeIntervalSince(last) < quiet { return false }
    return thread.orderedMessages.contains { $0.role == .user && !$0.hidden }
  }
  /// Persist the proactive prompt as hidden so only the reply appears.
  @discardableResult public func speakUp(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard shouldSpeakUp(thread, now: now), let agent = thread.agent else { return false }
    guard directBinary(agent.runtime, in: thread) != nil else { return false }
    if alignSession(thread, to: agent) {
      guard save() else { return false }
    }
    let earlier = thread.orderedMessages
    let context = SessionContext.transcript(
      earlier.filter { message in
        guard !message.hidden else { return false }
        if message.isWorkerTask {
          return thread.cliSessionID != nil
            && message.run?.hasReported(to: thread.cliSessionID, runtime: thread.sessionRuntime) == true
        }
        return true
      })
    let prompt = """
      这是一次主动开口：主人安静了一阵，你像同事一样自己看一眼有没有值得说的。

      你的说明：
      \(agent.instructions.isEmpty ? "（无）" : agent.instructions)

      到目前为止的对话：
      \(context)

      若真有用——你答应过跟进的事、发现的风险、值得做的下一步——用一句短话直接说。\
      没什么值得打断的，就只回复 GROLLIA_SILENT。
      """
    agent.lastProactiveAt = now
    let (reply, run) = appendProactiveTurn(prompt, in: thread, agent: agent, at: now)
    guard save() else { return false }
    let workers = workerContext(from: earlier, for: reply, in: thread)
    let input = workers.map { prompt + "\n\n" + $0 } ?? prompt
    startTurn(input, reply: reply, run: run, in: thread, agent: agent)
    return save()
  }
  private func appendProactiveTurn(_ prompt: String, schedule: String = "", in thread: ChatThread,
    agent: Agent, at date: Date) -> (Message, Run) {
    let user = Message(role: .user, text: prompt, sequence: nextSequence(in: thread))
    user.isProactive = true
    user.hidden = true
    user.delivery = .handled
    user.scheduleRaw = schedule
    thread.messages.append(user)
    let reply = newAssistantMessage(in: thread, agent: agent)
    let run = Run(status: .running)
    reply.scheduleRaw = schedule
    reply.isProactive = true
    reply.sourceMessageIDs = [user.id]
    reply.run = run
    thread.messages.append(reply)
    thread.updatedAt = date
    return (reply, run)
  }

  public func checkInitiative(now: Date = .now) {
    guard let threads = try? context.fetch(FetchDescriptor<ChatThread>()) else { return }
    var advanced = false
    for thread in threads where enqueueScheduledTasks(in: thread, now: now) { advanced = true }
    if advanced { drainWorkers() }
    for thread in threads where shouldSpeakUp(thread, now: now) { speakUp(thread, now: now) }
    announcePendingPermissions()
  }
  func scheduleRunning(_ kind: String, in thread: ChatThread) -> Bool {
    thread.messages.contains {
      $0.scheduleRaw == kind && $0.role == .assistant && $0.run?.status == .running
    }
  }
  func hideSchedulePrompt(of reply: Message, in thread: ChatThread) {
    for id in reply.sourceMessageIDs ?? [] { thread.messages.first { $0.id == id }?.hidden = true }
  }
  func clearScheduleTrace(_ reply: Message) {
    guard let run = reply.run else { return }
    let doomed = run.segments
    run.segments.removeAll()
    for segment in doomed { context.delete(segment) }
    let steps = run.steps
    run.steps.removeAll()
    for step in steps { context.delete(step) }
  }
}
