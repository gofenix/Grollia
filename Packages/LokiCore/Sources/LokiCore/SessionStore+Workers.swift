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

  func steerWorker(_ task: Message, note: String) {
    guard let thread = task.thread, !thread.archived, task.run?.status == .running else { return }
    if let adapter = workerAdapters[task.id], adapter.acceptsSteering {
      do {
        try adapter.steer(note) { [weak self] event in
          self?.apply(event, reply: task, thread: thread)
        }
        setStage(.thinking, for: task.id)
        return
      } catch {
        // Fall through to stop-and-replace if the runtime closed its turn window.
      }
    }
    guard let agent = thread.agent else { return }
    let updatedTask = (task.dispatchedTask ?? "").isEmpty
      ? note
      : (task.dispatchedTask ?? "") + "\n\nAdditional user guidance: " + note
    markWorkerStopped(task)
    task.hidden = true
    _ = makeWorker(updatedTask, sources: task.sourceMessageIDs ?? [], in: thread, agent: agent, previous: task)
    if save() {
      stopWorkerProcess(task.id)
      drainWorkers()
    }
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
    return worker
  }
  func drainWorkers() {
    guard !startingWorkers, !shuttingDown, workerAdapters.count < workerLimit else { return }
    startingWorkers = true
    defer { startingWorkers = false }
    let descriptor = FetchDescriptor<Message>(
      predicate: #Predicate { $0.dispatchedTask != nil && $0.run == nil },
      sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.sequence)])
    guard let ready = try? context.fetch(descriptor) else { return }
    for reply in ready {
      guard workerAdapters.count < workerLimit else { break }
      guard let thread = reply.thread, !thread.archived, let agent = thread.agent,
        let task = reply.dispatchedTask else { continue }
      if let previousID = reply.previousWorkerID, workerAdapters[previousID] != nil { continue }
      let run = Run(status: .running)
      reply.run = run
      guard save() else { return }
      let messages = (reply.sourceMessageIDs ?? []).compactMap { id in
        thread.messages.first { $0.id == id }
      }
      let attachments = messages.flatMap { $0.attachments + ($0.quotedMessage?.attachments ?? []) }
      var input = SessionContext.composed(task, quoting: nil,
        files: AttachmentStore.handoff(attachments, to: thread.workingDirectory, turn: reply.id))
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
      startTurn(input, reply: reply, run: run, in: thread, agent: agent, images: AttachmentStore.images(of: attachments))
    }
  }
  func announceWorkerResult(_ reply: Message, in thread: ChatThread, failed: Bool) {
    thread.hasUnreadTaskUpdate = true
    if failed { thread.hasUnreadTaskFailure = true }
    deliverWorkerToTail(reply, in: thread)
    queueWorkerWrapUp(reply, in: thread)
    if let agent = thread.agent {
      postNotice(failed ? .taskFailed : .taskDone, agent: agent, key: reply.id.uuidString,
        destination: BotNoticeDestination(threadID: thread.id, messageID: reply.id),
        title: agent.name, body: failed ? "无法完成" : "任务完成")
    }
  }
  func finishWorkerProcess(_ id: UUID, failed: Bool) {
    if failed { stopWorkerProcess(id) }
    else if (workerAdapters[id] as? StreamAdapter)?.awaitingProcessExit != true { releaseWorker(id) }
  }
  func releaseWorker(_ id: UUID) {
    artifactStore?.discardStage(for: id)
    workerAdapters.removeValue(forKey: id)
    workerStarted.removeValue(forKey: id)
    drainWorkers()
  }
  public func workerPermission(for task: Message) -> PermissionRequest? {
    workerAdapters[task.id]?.permissions.first
  }
  public func answerWorkerPermission(_ request: PermissionRequest, for task: Message, approve: Bool) {
    workerAdapters[task.id]?.answer(request, approve: approve)
  }
  public func canStopWorker(_ task: Message) -> Bool {
    task.dispatchedTask != nil && (task.run == nil || task.run?.status == .running)
  }
  func markWorkerStopped(_ task: Message) {
    flushStreamUI()
    clearTurnState(task)
    let run = task.run ?? Run(status: .cancelled)
    task.run = run
    run.status = .cancelled
    if let thread = task.thread { indexLiveReply(task, in: thread) }
    if let start = workerStarted[task.id] { run.duration = Date.now.timeIntervalSince(start) }
    finishTools(run, cancelled: true)
    pruneEmptyThinking(run)
  }
  func stopWorkerProcess(_ id: UUID) {
    let adapter = workerAdapters[id]
    adapter?.cancel()
    if (adapter as? StreamAdapter)?.awaitingProcessExit != true { releaseWorker(id) }
  }
  public func stopWorker(_ task: Message) {
    guard canStopWorker(task) else { return }
    let id = task.id
    markWorkerStopped(task)
    if task.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { task.hidden = true }
    if save() { stopWorkerProcess(id) }
  }
  public func canRetryWorker(_ task: Message) -> Bool {
    guard task.isWorkerTask, let thread = task.thread, !thread.archived,
      let run = task.run, run.status != .running, !hasActiveReplacement(for: task, in: thread) else { return false }
    return true
  }
  public func retryWorker(_ task: Message) {
    guard canRetryWorker(task), let thread = task.thread, let agent = thread.agent,
      let description = task.dispatchedTask else { return }
    _ = makeWorker(description, sources: task.sourceMessageIDs ?? [], in: thread, agent: agent, previous: task)
    if save() { drainWorkers() }
  }
  func enqueueScheduledTasks(in thread: ChatThread, now: Date) -> Bool {
    guard thread.savedTasksData != nil, thread.kind == .direct, !thread.archived,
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
        makeWorker(task.prompt, sources: [], in: thread, agent: agent).savedTaskID = task.id
      }
    }
    guard changed else { return false }
    thread.savedTasks = tasks
    return save()
  }
}
