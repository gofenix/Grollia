import Foundation
import SwiftData

extension SessionStore {
  /// Remembers a finished worker so the bot can speak one short wrap-up in its own voice.
  func queueWorkerWrapUp(_ worker: Message, in thread: ChatThread) {
    guard thread.kind == .direct, !thread.archived,
      let agent = thread.agent,
      RuntimeCapabilities.supportsPersonalAgent(agent.runtime),
      worker.isWorkerTask,
      let status = worker.run?.status,
      status == .completed || status == .failed
    else { return }
    pendingWorkerWrapUps[thread.id] = worker.id
  }

  func flushWorkerWrapUp(in thread: ChatThread) {
    guard let workerID = pendingWorkerWrapUps[thread.id],
      let worker = thread.messages.first(where: { $0.id == workerID }),
      !isBusy(thread),
      !scheduleRunning("wrap", in: thread)
    else { return }
    pendingWorkerWrapUps.removeValue(forKey: thread.id)
    _ = startWorkerWrapUp(worker, in: thread)
  }

  /// A short visible line in the bot's voice after a worker finishes. Own process,
  /// tools off — it must not start another task.
  @discardableResult
  func startWorkerWrapUp(_ worker: Message, in thread: ChatThread) -> Bool {
    guard let agent = thread.agent,
      RuntimeCapabilities.supportsPersonalAgent(agent.runtime),
      !isBusy(thread),
      !scheduleRunning("wrap", in: thread),
      directBinary(agent.runtime, in: thread) != nil
    else { return false }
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
    let user = Message(role: .user, text: prompt, sequence: nextSequence(in: thread))
    user.isProactive = true
    user.hidden = true
    user.delivery = .handled
    user.scheduleRaw = "wrap"
    thread.messages.append(user)
    let reply = newAssistantMessage(in: thread, agent: agent)
    reply.scheduleRaw = "wrap"
    reply.isProactive = true
    reply.sourceMessageIDs = [user.id]
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    thread.updatedAt = .now
    guard save(), let run = reply.run else { return false }
    startTurn(prompt, reply: reply, run: run, in: thread, agent: agent,
      emit: { [weak self] event in self?.apply(event, reply: reply, thread: thread) },
      isolated: true)
    return true
  }

  func finishWorkerWrapUp(_ reply: Message, in thread: ChatThread, failure: String?) {
    let pending = silencePrefixes.removeValue(forKey: reply.id) ?? ""
    clearStage(for: reply.id)
    lastFlush.removeValue(forKey: reply.id)
    routerOutput.removeValue(forKey: reply.id)
    routerStreaming.remove(reply.id)
    let body = reply.text.isEmpty ? pending : reply.text
    if let run = reply.run {
      run.duration = Date.now.timeIntervalSince(clock(for: reply, in: thread))
      finishTools(run, cancelled: false)
      pruneEmptyThinking(run)
      if let failure {
        run.errorMessage = TracePrivacy.redact(failure)
        run.status = .failed
      } else {
        run.errorMessage = nil
        run.status = .completed
      }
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
    if failed { stopWorkerProcess(reply.id) }
    else if (workerAdapters[reply.id] as? StreamAdapter)?.awaitingProcessExit != true {
      releaseWorker(reply.id)
    }
  }

  public func shouldSpeakUp(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard thread.kind == .direct, !thread.archived, let agent = thread.agent,
      agent.enabled, agent.proactiveMinutes > 0, !isBusy(thread)
    else { return false }
    let quiet = TimeInterval(agent.proactiveMinutes * 60)
    guard now.timeIntervalSince(thread.updatedAt) >= quiet else { return false }
    if let last = agent.lastProactiveAt, now.timeIntervalSince(last) < quiet { return false }
    // Nothing to reason about yet: a fresh conversation waits for the reader.
    return thread.orderedMessages.contains { $0.role == .user && !$0.hidden }
  }

  /// Starts a turn the reader did not ask for.
  ///
  /// The system prompt stays hidden. Only the bot's spoken reply appears, marked
  /// proactive so it never reads as something the reader typed.
  @discardableResult public func speakUp(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard shouldSpeakUp(thread, now: now), let agent = thread.agent else { return false }
    guard directBinary(agent.runtime, in: thread) != nil else { return false }
    let context = SessionContext.transcript(
      thread.orderedMessages.filter { message in
        guard !message.hidden, !message.isWorkerResult else { return false }
        if message.isWorkerTask {
          return thread.cliSessionID != nil
            && message.run?.reportedToSessionID == thread.cliSessionID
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
    if alignSession(thread, to: agent) {
      guard save() else { return false }
    }
    let user = Message(role: .user, text: prompt, sequence: nextSequence(in: thread))
    user.isProactive = true
    user.hidden = true
    user.delivery = .handled
    thread.messages.append(user)
    let reply = newAssistantMessage(in: thread, agent: agent)
    reply.isProactive = true
    reply.sourceMessageIDs = [user.id]
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    thread.updatedAt = now
    guard save(), let run = reply.run else { return false }
    startTurn(prompt, reply: reply, run: run, in: thread, agent: agent,
      emit: { [weak self] event in self?.apply(event, reply: reply, thread: thread) })
    return save()
  }

  /// Lets every bot that opted in check whether it has something to say.
  ///
  /// Called on a slow tick. It is deliberately cheap and silent: bots that never
  /// asked for initiative, or whose conversation is not quiet yet, cost one guard.
  public func checkInitiative(now: Date = .now) {
    guard let threads = try? context.fetch(FetchDescriptor<ChatThread>()) else { return }
    var advanced = false
    for thread in threads where enqueueScheduledTasks(in: thread, now: now) { advanced = true }
    if advanced { drainWorkers() }
    var tidied: Set<UUID> = []
    for thread in threads {
      guard let agent = thread.agent, !tidied.contains(agent.id) else { continue }
      if tidyMemory(agent, now: now) { tidied.insert(agent.id) }
    }
    for thread in threads where shouldLookAround(thread, now: now) {
      lookAround(thread, now: now)
    }
    for thread in threads where shouldSpeakUp(thread, now: now) {
      speakUp(thread, now: now)
    }
    announcePendingPermissions()
  }

  public func shouldLookAround(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard thread.kind == .direct, !thread.archived, let agent = thread.agent,
      agent.enabled, agent.lookAroundOn, !isBusy(thread), thread.id == agent.botThreadID,
      !scheduleRunning("look", in: thread)
    else { return false }
    // Don't start a look while the owner is mid-conversation — concurrent
    // streaming was burning the main thread and freezing scroll/input.
    let quietFor: TimeInterval = 20 * 60
    let recentlyTalking = thread.messages.contains {
      $0.role == .user && !$0.hidden && !$0.isProactive && $0.scheduleRaw.isEmpty
        && now.timeIntervalSince($0.createdAt) < quietFor
    }
    if recentlyTalking { return false }
    let talked = thread.messages.contains {
      $0.role == .user && !$0.hidden && !$0.isProactive && $0.scheduleRaw.isEmpty
    }
    let checkout = FileManager.default.fileExists(
      atPath: URL(fileURLWithPath: thread.workingDirectory).appendingPathComponent(".git").path)
    guard talked || checkout else { return false }
    return BotSchedule.lookAroundDue(last: agent.lookAroundLastAt,
      cadence: agent.lookAroundEvery, now: now, weekdaysOnly: agent.lookAroundWeekdays)
  }

  /// One read-only pass over the latest daytime slot. The prompt and the raw
  /// reply stay out of the coding session; suggestions land on the bot.
  @discardableResult public func lookAround(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard shouldLookAround(thread, now: now) else { return false }
    return startLookAround(thread, now: now)
  }

  /// Owner-triggered look. Skips the cadence gate so Settings can run one now.
  @discardableResult public func runLookAroundNow(_ thread: ChatThread, now: Date = .now) -> Bool {
    guard let agent = thread.agent, agent.enabled, !thread.archived else { return false }
    guard !isBusy(thread), thread.id == agent.botThreadID || thread.kind == .direct else {
      return false
    }
    return startLookAround(thread, now: now)
  }

  func startLookAround(_ thread: ChatThread, now: Date) -> Bool {
    guard let agent = thread.agent else { return false }
    if scheduleRunning("look", in: thread) { return false }
    let transcript = String(SessionContext.transcript(thread.orderedMessages.filter {
      !$0.hidden && $0.scheduleRaw.isEmpty && !$0.isWorkerResult
    }).suffix(4000))
    let prompt = BotLook.prompt(
      directory: thread.workingDirectory,
      snapshot: BotWorkSnapshot.describe(thread.workingDirectory),
      focus: agent.lookAroundFocus, transcript: transcript,
      open: agent.lookSuggestions.map(\.title), dismissed: agent.lookDismissed)
    let previous = agent.lookAroundLastAt
    agent.lookAroundLastAt = now
    guard startSideTurn("look", prompt: prompt, in: thread, agent: agent) else {
      agent.lookAroundLastAt = previous
      return false
    }
    return true
  }

  @discardableResult func tidyMemory(_ agent: Agent, now: Date = .now) -> Bool {
    guard agent.enabled, agent.tidyOn else { return false }
    let newest = newestConversation(agent)
    guard BotSchedule.tidyDue(last: agent.tidyLastAt, every: agent.tidyEvery, now: now,
      newestMessage: newest) else { return false }
    return startTidyMemory(agent, now: now, since: agent.tidyLastAt)
  }

  /// Owner-triggered tidy. Skips the nightly/weekly gate and rereads recent
  /// chats (not only "since last stamp"), so a just-enabled bot still has
  /// something to tidy.
  @discardableResult public func runTidyNow(_ agent: Agent, now: Date = .now) -> Bool {
    guard agent.enabled else { return false }
    return startTidyMemory(agent, now: now, since: nil)
  }

  func startTidyMemory(_ agent: Agent, now: Date, since: Date?) -> Bool {
    guard let thread = agent.threads.first(where: { $0.id == agent.botThreadID && !$0.archived })
      ?? agent.threads.first(where: { $0.kind == .direct && !$0.archived })
    else { return false }
    // Same rule as look: never pile a memory pass onto an active chat turn.
    if isBusy(thread) || scheduleRunning("tidy", in: thread) { return false }
    let previous = agent.tidyLastAt
    let prompt = BotTidy.prompt(
      memory: agent.memory, topics: agent.memoryTopics, archive: agent.memoryArchive,
      chats: chatsSince(since, agent: agent), today: dayStamp(now))
    agent.tidyLastAt = now
    agent.tidyError = ""
    guard startSideTurn("tidy", prompt: prompt, in: thread, agent: agent) else {
      agent.tidyLastAt = previous
      noteTidyFailure(agent, errorMessage ?? "未找到可用的 CLI。")
      return false
    }
    return true
  }

  /// The owner's chat, excluding this bot's own look and tidy notes.
  func newestConversation(_ agent: Agent) -> Date? {
    agent.threads.flatMap(\.messages).filter {
      !$0.hidden && $0.scheduleRaw.isEmpty && !$0.isProactive
    }.map(\.createdAt).max()
  }

  func chatsSince(_ since: Date?, agent: Agent) -> String {
    let rows = agent.threads.flatMap(\.messages).filter { message in
      !message.hidden && message.scheduleRaw.isEmpty && !message.isProactive
        && (since.map { message.createdAt > $0 } ?? true)
    }.sorted { $0.createdAt > $1.createdAt }
    var used = 0
    var lines: [String] = []
    for message in rows {
      if used >= 8000 { break }
      let line = "[\(message.role.rawValue)] \(message.text)"
      let clipped = line.count > 8000 - used ? String(line.prefix(8000 - used)) : line
      lines.append(clipped)
      used += clipped.count
    }
    return lines.joined(separator: "\n")
  }

  func dayStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date)
  }

  func scheduleRunning(_ kind: String, in thread: ChatThread) -> Bool {
    thread.messages.contains {
      $0.scheduleRaw == kind && $0.role == .assistant && $0.run?.status == .running
    }
  }

  /// A hidden prompt plus a hidden reply, on their own process. Drain ignores
  /// the prompt because its delivery is already handled.
  func startSideTurn(_ kind: String, prompt: String, in thread: ChatThread,
    agent: Agent) -> Bool
  {
    guard !scheduleRunning(kind, in: thread), directBinary(agent.runtime, in: thread) != nil
    else { return false }
    let user = Message(role: .user, text: prompt, sequence: nextSequence(in: thread))
    user.isProactive = true
    user.hidden = true
    user.delivery = .handled
    user.scheduleRaw = kind
    thread.messages.append(user)
    let reply = newAssistantMessage(in: thread, agent: agent)
    reply.scheduleRaw = kind
    reply.hidden = true
    reply.sourceMessageIDs = [user.id]
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    guard save(), let run = reply.run else { return false }
    startTurn(prompt, reply: reply, run: run, in: thread, agent: agent,
      emit: { [weak self] event in self?.apply(event, reply: reply, thread: thread) },
      isolated: true)
    return true
  }

  /// Parses a finished look or tidy without touching the coding turn.
  func finishSchedule(_ reply: Message, in thread: ChatThread, failure: String?) {
    let pending = silencePrefixes.removeValue(forKey: reply.id) ?? ""
    clearStage(for: reply.id)
    lastFlush.removeValue(forKey: reply.id)
    routerOutput.removeValue(forKey: reply.id)
    routerStreaming.remove(reply.id)
    let body = reply.text.isEmpty ? pending : reply.text
    if let run = reply.run {
      run.duration = Date.now.timeIntervalSince(clock(for: reply, in: thread))
      finishTools(run, cancelled: false)
      pruneEmptyThinking(run)
      if let failure {
        run.errorMessage = TracePrivacy.redact(failure)
        run.status = .failed
      } else {
        run.errorMessage = nil
        run.status = .completed
      }
    }
    reply.thinking = ""
    hideSchedulePrompt(of: reply, in: thread)
    if let failure {
      reply.hidden = true
      reply.text = ""
      if reply.scheduleRaw == "tidy", let agent = thread.agent {
        noteTidyFailure(agent, TracePrivacy.redact(failure))
      }
    } else if reply.scheduleRaw == "tidy" {
      applyTidyReply(body, reply: reply, in: thread)
    } else {
      applyLookReply(body, reply: reply, in: thread)
    }
    // Protocol text and thinking live in segments; drop them so chat/roster
    // only show the human note written above.
    clearScheduleTrace(reply)
    if !reply.hidden { thread.updatedAt = .now }
    if thread.contextCursor < reply.sequence {
      thread.contextCursor = reply.sequence
      thread.syncRuntimeCursor()
    }
    let failed = failure != nil || reply.run?.status == .failed
    guard save() else {
      stopWorkerProcess(reply.id)
      return
    }
    if failed { stopWorkerProcess(reply.id) }
    else if (workerAdapters[reply.id] as? StreamAdapter)?.awaitingProcessExit != true {
      releaseWorker(reply.id)
    }
  }

  func hideSchedulePrompt(of reply: Message, in thread: ChatThread) {
    for id in reply.sourceMessageIDs ?? [] {
      thread.messages.first { $0.id == id }?.hidden = true
    }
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

  func applyLookReply(_ body: String, reply: Message, in thread: ChatThread) {
    guard let agent = thread.agent else {
      reply.hidden = true
      reply.text = ""
      return
    }
    let fresh = BotLook.parse(body)
    let merged = BotLook.merge(agent.lookSuggestions, incoming: fresh,
      dismissed: Set(agent.lookDismissed))
    let kept = Set(merged.map { BotLook.titleKey($0.title) })
    let accepted = fresh.filter { kept.contains(BotLook.titleKey($0.title)) }
    // Older look cards stay out of the transcript — only the newest note shows,
    // otherwise every 4h pass stacks another "巡视" wall in the chat.
    for message in thread.messages
    where message.id != reply.id && message.scheduleRaw == "look" && message.role == .assistant {
      message.hidden = true
    }
    guard !accepted.isEmpty else {
      reply.text = "这会儿没什么新的。"
      reply.hidden = false
      return
    }
    agent.lookSuggestions = merged
    // Speak like a colleague who glanced over, not a ticket printer.
    if accepted.count == 1 {
      let item = accepted[0]
      reply.text = item.why.isEmpty ? item.title : "\(item.title)\n\(item.why)"
    } else {
      reply.text = "瞄了一眼，有 \(accepted.count) 件可能要你看：\n"
        + accepted.map { item in
          item.why.isEmpty ? "· \(item.title)" : "· \(item.title) — \(item.why)"
        }.joined(separator: "\n")
    }
    reply.hidden = false
  }

  func applyTidyReply(_ body: String, reply: Message, in thread: ChatThread) {
    guard let agent = thread.agent else {
      reply.hidden = true
      reply.text = ""
      return
    }
    let today = dayStamp(.now)
    let chats = tidySourceChats(for: reply, in: thread)
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || RoomPolicy.normalized(trimmed) == "grollia_silent" {
      if applyRememberFallback(agent: agent, reply: reply, chats: chats, today: today) { return }
      agent.tidyFailures = 0
      agent.tidyError = ""
      reply.text = "记过的都还在，没动。"
      reply.hidden = false
      return
    }
    guard let draft = BotTidy.parse(body) else {
      if applyRememberFallback(agent: agent, reply: reply, chats: chats, today: today) { return }
      reply.hidden = true
      reply.text = ""
      reply.run?.status = .failed
      noteTidyFailure(agent, "整理结果无法读取。")
      return
    }
    let applied = BotTidy.apply(
      memory: agent.memory, topics: agent.memoryTopics, archive: agent.memoryArchive,
      draft: draft, today: today)
    if applied.changes > 0 {
      commitTidy(agent: agent, reply: reply, memory: applied.memory, topics: applied.topics,
        archive: applied.archive, changes: applied.changes)
      return
    }
    if applyRememberFallback(agent: agent, reply: reply, chats: chats, today: today) { return }
    agent.tidyFailures = 0
    agent.tidyError = ""
    reply.text = "记过的都还在，没动。"
    reply.hidden = false
  }

  func tidySourceChats(for reply: Message, in thread: ChatThread) -> String {
    for id in reply.sourceMessageIDs ?? [] {
      if let prompt = thread.messages.first(where: { $0.id == id })?.text,
        let range = prompt.range(of: "[The owner's lines and your replies")
      {
        return String(prompt[range.lowerBound...])
      }
      if let prompt = thread.messages.first(where: { $0.id == id })?.text {
        return prompt
      }
    }
    return ""
  }

  @discardableResult
  func applyRememberFallback(agent: Agent, reply: Message, chats: String, today: String)
    -> Bool
  {
    guard let seeded = BotTidy.captureExplicitRemembers(
      from: chats, existing: agent.memory, today: today)
    else { return false }
    let before = Set(
      agent.memory.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty })
    let after = Set(
      seeded.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty })
    commitTidy(agent: agent, reply: reply, memory: seeded, topics: agent.memoryTopics,
      archive: agent.memoryArchive, changes: max(after.subtracting(before).count, 1))
    return true
  }

  func commitTidy(agent: Agent, reply: Message, memory: String,
    topics: [String: String], archive: String, changes: Int)
  {
    agent.tidyUndo = BotTidyUndo(
      memory: agent.memory, topics: agent.memoryTopics, archive: agent.memoryArchive,
      noteID: reply.id)
    agent.memory = memory
    agent.memoryTopics = topics
    agent.memoryArchive = archive
    agent.tidyFailures = 0
    agent.tidyError = ""
    reply.text = changes == 1 ? "记了一笔。" : "记了一下，改了 \(changes) 处。"
    reply.hidden = false
  }

  public func dismissLookSuggestion(_ id: UUID, agent: Agent) {
    guard let item = agent.lookSuggestions.first(where: { $0.id == id }) else { return }
    var dismissed = agent.lookDismissed
    let key = BotLook.titleKey(item.title)
    if !key.isEmpty && !dismissed.contains(key) { dismissed.append(key) }
    agent.lookDismissed = dismissed
    agent.lookSuggestions = agent.lookSuggestions.filter { $0.id != id }
    save()
  }

  @discardableResult public func undoTidy(_ agent: Agent) -> Bool {
    guard let undo = agent.tidyUndo else { return false }
    agent.memory = undo.memory
    agent.memoryTopics = undo.topics
    agent.memoryArchive = undo.archive
    if let id = undo.noteID {
      for thread in agent.threads {
        thread.messages.first { $0.id == id }?.hidden = true
      }
    }
    agent.tidyUndo = nil
    return save()
  }

  public func noteTidyFailure(_ agent: Agent, _ error: String) {
    agent.tidyFailures += 1
    if agent.tidyFailures >= BotSchedule.tidyFailureLimit {
      agent.tidyOn = false
      agent.tidyError = "连续 10 次整理失败，已自动关闭。最近一次错误：\(error)"
    } else {
      agent.tidyError = error
    }
    save()
  }

}
