import Foundation
import SwiftData

extension SessionStore {
  func deliverWorkerToTail(_ worker: Message, in thread: ChatThread) {
    let maxSeq = thread.messages.map(\.sequence).max() ?? -1
    if worker.sequence < maxSeq { worker.sequence = maxSeq + 1 }
    worker.createdAt = .now
    let sourceIDs = worker.sourceMessageIDs ?? []
    let sourceSet = Set(sourceIDs)
    let originUser = sourceIDs.compactMap { id in
      thread.messages.first { $0.id == id && $0.role == .user && !$0.hidden }
    }.first
    if let originUser {
      let hasInterveningChat = thread.messages.contains { other in
        !other.hidden && other.id != worker.id && !other.isInFlightWorker
          && other.sequence > originUser.sequence && !sourceSet.contains(other.id)
          && (other.role == .user || other.isWorkerTask)
      }
      worker.replyToID = hasInterveningChat ? originUser.id : nil
    }
    thread.updatedAt = worker.createdAt
  }

  func steerWorker(_ task: Message, note: String, alreadyVersioned: Bool = false) {
    guard let thread = task.thread, !thread.archived, task.run?.status == .running else { return }
    if let record = ensureDelegation(for: task), !alreadyVersioned {
      record.revision += 1
      record.prompt = (record.prompt.isEmpty ? note : record.prompt + "\n\nAdditional user guidance: " + note)
      record.updatedAt = delegationNow()
      _ = save()
    }
    if let adapter = workerAdapters[task.id], adapter.acceptsSteering {
      do {
        if let codex = adapter as? CodexAdapter, let record = delegationTask(forWorker: task.id) {
          let id = record.id, revision = record.revision, token = record.fenceToken
          codex.nextSteerAck = { [weak self] in
            _ = self?.acknowledgeDelegationSteer(taskID: id, revision: revision, token: token)
          }
        }
        noteSteerSent(task)
        try adapter.steer(note, emit: eventHandler(for: task, in: thread))
        setStage(.thinking, for: task.id)
        return
      } catch {
        // Fall through to stop-and-replace if the runtime closed its turn window.
      }
    }
    // Without an acknowledgement the old attempt may already have written externally.
    guard let record = delegationTask(forWorker: task.id) else { return }
    pendingSteerAcks[record.id] = PendingDelegationSteer(
      taskID: record.id, workerMessageID: task.id, revision: record.revision,
      token: record.fenceToken, deadline: delegationNow())
    expireSteerAcks()
  }

  func makeWorker(_ task: String, sources: [UUID], in thread: ChatThread,
    agent: Agent, previous: Message? = nil) -> Message {
    let worker = newAssistantMessage(in: thread, agent: agent)
    worker.kind = .workerTask
    worker.dispatchedTask = task
    worker.sourceMessageIDs = sources
    worker.previousWorkerID = previous?.id
    worker.savedTaskID = previous?.savedTaskID
    thread.messages.append(worker)
    indexLiveReply(worker, in: thread)
    thread.updatedAt = .now
    bindDelegation(to: worker, in: thread, agent: agent, previous: previous)
    return worker
  }
  func drainWorkers() {
    guard !startingWorkers, !shuttingDown, workerAdapters.count < workerLimit else { return }
    startingWorkers = true
    defer { startingWorkers = false }
    tickDelegation()
    let ready = scheduledWorkerMessages()
    for reply in ready {
      guard workerAdapters.count < workerLimit else { break }
      guard let thread = reply.thread, !thread.archived, let agent = thread.agent, agent.runtime != .local,
        let task = reply.dispatchedTask else { continue }
      if let previousID = reply.previousWorkerID, workerAdapters[previousID] != nil { continue }
      guard claimDelegation(reply) else { continue }
      guard let run = reply.run else { continue }
      let messages = (reply.sourceMessageIDs ?? []).compactMap { id in
        thread.messages.first { $0.id == id }
      }
      let attachments = messages.flatMap { $0.attachments + ($0.quotedMessage?.attachments ?? []) }
      var input = SessionContext.composed(task, quoting: nil,
        files: AttachmentStore.handoff(attachments, to: thread.workingDirectory, turn: reply.id))
      if reply.previousWorkerID != nil, let record = delegationTask(forWorker: reply.id) {
        input = "Continue this job from its saved progress. Check prior effects before repeating work.\n" + input
        if let summary = record.resultSummary { input += "\nLast checkpoint: " + summary }
      }
      if let output = try? artifactStore?.prepare(for: reply.id) {
        input += """


          If this task requests a web page or app, deliver it to the Loki Library.
          Under `\(output.path)`, create `Pages/<short-title>/index.html` for a page,
          or `Apps/<short-title>/index.html` for an interactive web app. Use relative
          URLs and save all required files in that deliverable's folder. The Library
          preview is offline, with JavaScript available for apps. If a web deliverable
          was not requested, continue normally without creating one.
          """
      }
      input = knowledgeAttachTurn(input, agent: agent, thread: thread, run: run, query: task,
        resident: false, skills: true, sessionID: run.cliSessionID ?? run.id.uuidString)
      startTurn(input, reply: reply, run: run, in: thread, agent: agent, images: AttachmentStore.images(of: attachments))
    }
  }
  func announceWorkerResult(_ reply: Message, in thread: ChatThread, failed: Bool) {
    commitWorkerResult(reply, failed: failed)
    // Pre-delegation transcripts can still have a worker without a durable job.
    if thread.kind == .direct, let agent = thread.agent, RuntimeCapabilities.usesColleagueMotherboard(agent.runtime),
      let task = delegationTask(forWorker: reply.id) {
      guard task.workerMessageID == reply.id,
        [.failed, .succeeded].contains(task.status) else { return }
      reply.hidden = true
      queueColleagueCompletion(reply, in: thread)
      return
    }
    guard beginOutboxDelivery(reply) else { return }
    thread.hasUnreadTaskUpdate = true
    if failed { thread.hasUnreadTaskFailure = true }
    deliverWorkerToTail(reply, in: thread)
    if let agent = thread.agent {
      postNotice(failed ? .taskFailed : .taskDone, agent: agent, key: reply.id.uuidString,
        destination: BotNoticeDestination(threadID: thread.id, messageID: reply.id),
        title: agent.name, body: failed ? "无法完成" : "任务完成")
    }
    finishOutboxDelivery(reply, receipt: reply.id.uuidString)
  }
  func finishWorkerProcess(_ id: UUID, failed: Bool) {
    if failed { stopWorkerProcess(id) }
    else if workerAdapters[id]?.awaitingConfirmedExit != true { releaseWorker(id) }
  }
  func releaseWorker(_ id: UUID) {
    artifactStore?.discardStage(for: id)
    workerAdapters.removeValue(forKey: id)
    workerStarted.removeValue(forKey: id)
    noteProcessExit(id)
    drainWorkers()
  }
  public func workerPermission(for task: Message) -> PermissionRequest? {
    (concurrentTurns[task.id] ?? workerAdapters[task.id])?.permissions.first
  }
  public func answerWorkerPermission(_ request: PermissionRequest, for task: Message, approve: Bool) {
    (concurrentTurns[task.id] ?? workerAdapters[task.id])?.answer(request, approve: approve)
  }
  public func canStopWorker(_ task: Message) -> Bool {
    task.dispatchedTask != nil && (task.run == nil || task.run?.status == .running)
  }
  func markWorkerStopped(_ task: Message, cancelTask: Bool = true) {
    flushStreamUI()
    clearTurnState(task)
    let run = task.run ?? Run(status: .cancelled)
    task.run = run
    run.status = .cancelled
    if let thread = task.thread { indexLiveReply(task, in: thread) }
    if let start = workerStarted[task.id] { run.duration = Date.now.timeIntervalSince(start) }
    finishTools(run, cancelled: true)
    pruneEmptyThinking(run)
    if cancelTask { markDelegationCancelled(for: task) }
  }
  func stopWorkerProcess(_ id: UUID) {
    let adapter = workerAdapters[id]
    adapter?.cancel()
    if adapter?.awaitingConfirmedExit != true { releaseWorker(id) }
  }
  public func stopWorker(_ task: Message) {
    guard canStopWorker(task) else { return }
    let id = task.id
    markWorkerStopped(task)
    if task.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { task.hidden = true }
    if save() { stopWorkerProcess(id) }
  }
  public func canRetryWorker(_ task: Message) -> Bool {
    guard task.isWorkerTask, let thread = task.thread, !thread.archived, thread.agent?.runtime != .local,
      let run = task.run, run.status != .running, !hasActiveReplacement(for: task, in: thread) else { return false }
    if let record = delegationTask(forWorker: task.id),
      record.status == .frozen || record.status == .isolated
    { return false }
    return true
  }
  public func retryWorker(_ task: Message) {
    guard canRetryWorker(task), let thread = task.thread, let agent = thread.agent,
      let description = task.dispatchedTask else { return }
    _ = makeWorker(description, sources: task.sourceMessageIDs ?? [], in: thread, agent: agent, previous: task)
    if save() { drainWorkers() }
  }
  func enqueueScheduledTasks(in thread: ChatThread, now: Date) -> Bool {
    guard thread.agent?.runtime != .local, thread.savedTasksData != nil, thread.kind == .direct, !thread.archived,
      let agent = thread.agent, agent.enabled else { return false }
    var tasks = thread.savedTasks
    let calendar = Calendar.current
    var changed = false
    for index in tasks.indices {
      guard let due = tasks[index].nextRun, due <= now else { continue }
      let task = tasks[index]
      tasks[index].schedule(after: now, calendar: calendar)
      changed = true
      if calendar.isDate(due, inSameDayAs: now), !hasActiveTask(task.id, in: thread) {
        let worker = makeWorker(task.prompt, sources: [], in: thread, agent: agent)
        worker.savedTaskID = task.id
        if let record = ensureDelegation(for: worker) {
          record.savedTaskID = task.id
          record.priority = .routine
        }
      }
    }
    guard changed else { return false }
    thread.savedTasks = tasks
    return save()
  }
}
