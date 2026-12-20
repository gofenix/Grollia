import CryptoKit
import Foundation
import SwiftData

extension SessionStore {
  func delegationNow() -> Date { usesDelegationClock ? delegationClock : .now }

  func setDelegationNowForTesting(_ date: Date) {
    usesDelegationClock = true
    delegationClock = date
  }

  public func delegationSnapshot(for id: UUID) -> DelegationTaskSnapshot? {
    (delegationTask(id: id) ?? delegationTask(forWorker: id))?.snapshot
  }

  func persistedRevision(forWorker id: UUID) -> Int {
    delegationTask(forWorker: id)?.revision ?? 1
  }

  public func applyDelegationCommand(_ command: DelegationCommand) -> DelegationCommandResult {
    switch command.kind {
    case .start:
      return startDelegation(command)
    case .steer, .revise:
      return reviseDelegation(command)
    case .cancel:
      return cancelDelegation(command)
    case .pause:
      return pauseDelegation(command)
    case .resume:
      return resumeDelegation(command)
    case .retry:
      return retryDelegation(command)
    case .wait:
      return waitDelegation(command)
    case .confirmUncertain:
      return confirmDelegationUncertainty(command)
    }
  }

  @discardableResult public func persistEffectIntent(
    taskID: UUID, operationKey: String, input: String
  ) -> DelegationEffect? {
    guard let task = delegationTask(id: taskID) ?? delegationTask(forWorker: taskID) else { return nil }
    if let existing = delegationEffect(operationKey) {
      return existing
    }
    let effect = DelegationEffect(
      operationKey: operationKey, taskID: task.id, inputDigest: digest(input),
      authorizationRevision: task.revision, at: delegationNow())
    context.insert(effect)
    guard save() else { return nil }
    return effect
  }

  @discardableResult public func persistEffectReceipt(operationKey: String, externalID: String)
    -> Bool
  {
    guard let effect = delegationEffect(operationKey) else { return false }
    if effect.status == .confirmed, effect.externalID == externalID { return true }
    if effect.status == .confirmed, effect.externalID != externalID { return false }
    effect.externalID = externalID
    effect.status = .confirmed
    effect.updatedAt = delegationNow()
    effect.evidence = "receipt:\(externalID)"
    return save()
  }

  public func recordDelegationCallback(_ callback: DelegationCallback) -> Bool {
    let key = "\(callback.source)|\(callback.scope)|\(callback.externalEventID)"
    if delegationInboxItem(dedupeKey: key) != nil { return true }
    let sequence = nextInboxSequence(scope: callback.scope)
    let item = DelegationInbox(
      kind: .callback, source: callback.source, scope: callback.scope,
      externalEventID: callback.externalEventID, threadID: UUID(uuidString: callback.scope),
      taskID: nil, sequence: sequence, revision: callback.revision,
      correlationID: callback.correlationID, upstreamSequence: callback.upstreamSequence,
      payload: callback.payload, at: delegationNow())
    context.insert(item)
    guard save() else { return false }
    consumeDelegationCallbacks()
    return true
  }

  @discardableResult public func acknowledgeDelegationSteer(
    taskID: UUID, revision: Int, token: Int
  ) -> Bool {
    guard let pending = pendingSteerAcks[taskID] ?? pendingSteerAcks.values.first(where: {
      $0.taskID == taskID || $0.workerMessageID == taskID
    }) else { return false }
    guard pending.revision == revision, pending.token == token else { return false }
    guard let task = delegationTask(id: pending.taskID), task.fenceToken == token,
      task.revision == revision, task.status == .running
    else { return false }
    pendingSteerAcks.removeValue(forKey: pending.taskID)
    return true
  }

  func bindDelegation(to worker: Message, in thread: ChatThread, agent: Agent, previous: Message?) {
    let now = delegationNow()
    if let previous, let existing = delegationTask(forWorker: previous.id) {
      var history = existing.previousWorkerMessageIDs
      if let current = existing.workerMessageID, current != worker.id { history.append(current) }
      existing.previousWorkerMessageIDs = history
      existing.workerMessageID = worker.id
      existing.prompt = worker.dispatchedTask ?? existing.prompt
      existing.sourceMessageIDs = worker.sourceMessageIDs ?? existing.sourceMessageIDs
      existing.updatedAt = now
      if existing.status != .frozen && existing.status != .isolated {
        existing.status = .queued
        existing.queuedAt = now
      }
      worker.savedTaskID = worker.savedTaskID ?? existing.savedTaskID
      return
    }
    if delegationTask(forWorker: worker.id) != nil { return }
    let task = DelegationTask(
      id: worker.id, prompt: worker.dispatchedTask ?? "", botID: agent.id, threadID: thread.id,
      workspace: thread.workingDirectory, sourceMessageIDs: worker.sourceMessageIDs ?? [], at: now)
    task.savedTaskID = worker.savedTaskID
    if worker.savedTaskID != nil { task.priority = .routine }
    switch worker.run?.status {
    case .completed: task.status = .succeeded
    case .failed, .unavailable: task.status = .failed
    case .cancelled: task.status = .cancelled
    case .running: task.status = .running
    case nil: break
    }
    task.launchRuntime = worker.senderRuntime ?? agent.runtime.rawValue
    task.launchBinary = thread.binaryPath
    task.launchModel = agent.model
    task.launchEffort = agent.effort
    task.mayMutate = true
    task.resourceKey = resourceKey(for: thread)
    context.insert(task)
  }

  func ensureDelegation(for worker: Message) -> DelegationTask? {
    if let existing = delegationTask(forWorker: worker.id) { return existing }
    guard let thread = worker.thread, let agent = thread.agent else { return nil }
    bindDelegation(to: worker, in: thread, agent: agent, previous: worker.previousWorkerID.flatMap {
      id in thread.messages.first { $0.id == id }
    })
    return delegationTask(forWorker: worker.id)
  }

  func backfillDelegationTasks() {
    let workers = (try? context.fetch(FetchDescriptor<Message>())) ?? []
    for worker in workers where worker.isWorkerTask {
      _ = ensureDelegation(for: worker)
    }
  }

  func delegationTask(id: UUID) -> DelegationTask? {
    var descriptor = FetchDescriptor<DelegationTask>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  func delegationTask(forWorker workerID: UUID) -> DelegationTask? {
    if let byID = delegationTask(id: workerID), byID.workerMessageID == workerID
      || byID.originWorkerMessageID == workerID || byID.previousWorkerMessageIDs.contains(workerID)
    {
      return byID
    }
    let tasks = (try? context.fetch(FetchDescriptor<DelegationTask>())) ?? []
    return tasks.first {
      $0.workerMessageID == workerID || $0.originWorkerMessageID == workerID
        || $0.previousWorkerMessageIDs.contains(workerID)
    }
  }

  func currentAttempt(for task: DelegationTask) -> DelegationAttempt? {
    let taskID = task.id
    let token = task.fenceToken
    let attempts = (try? context.fetch(FetchDescriptor<DelegationAttempt>())) ?? []
    return attempts.last { $0.taskID == taskID && $0.token == token }
  }

  func delegationEffect(_ key: String) -> DelegationEffect? {
    var descriptor = FetchDescriptor<DelegationEffect>(predicate: #Predicate { $0.operationKey == key })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  func delegationInboxItem(dedupeKey: String) -> DelegationInbox? {
    var descriptor = FetchDescriptor<DelegationInbox>(predicate: #Predicate { $0.dedupeKey == dedupeKey })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  func digest(_ input: String) -> String {
    SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func resourceKey(for thread: ChatThread) -> String {
    "\(thread.id.uuidString)|\(thread.workingDirectory)"
  }

  func recordInboxCommand(_ command: DelegationCommand, task: DelegationTask) {
    let eventID = UUID().uuidString
    let item = DelegationInbox(
      kind: .command, source: "user", scope: task.threadID.uuidString, externalEventID: eventID,
      threadID: task.threadID, taskID: task.id, sequence: nextInboxSequence(scope: task.threadID.uuidString),
      revision: command.expectedRevision, payload: command.kind.rawValue, at: delegationNow())
    item.status = .consumed
    context.insert(item)
  }

  func nextInboxSequence(scope: String) -> Int {
    let items = ((try? context.fetch(FetchDescriptor<DelegationInbox>())) ?? [])
      .filter { $0.scope == scope }
    return (items.map(\.sequence).max() ?? -1) + 1
  }

  func reject(_ reason: String, task: DelegationTask?) -> DelegationCommandResult {
    DelegationCommandResult(accepted: false, reason: reason, snapshot: task?.snapshot)
  }

  func accept(_ task: DelegationTask) -> DelegationCommandResult {
    DelegationCommandResult(accepted: true, reason: nil, snapshot: task.snapshot)
  }

  func cas(_ task: DelegationTask, expected: Int?) -> Bool {
    guard let expected else { return true }
    return task.revision == expected
  }

  private func startDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let threadID = command.threadID,
      let thread = ((try? context.fetch(FetchDescriptor<ChatThread>())) ?? []).first(where: {
        $0.id == threadID
      }),
      let agent = thread.agent, let prompt = command.prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
      !prompt.isEmpty
    else { return reject("无法启动任务。", task: nil) }
    let worker = makeWorker(prompt, sources: command.sourceMessageIDs, in: thread, agent: agent)
    guard let task = ensureDelegation(for: worker) else { return reject("无法保存任务。", task: nil) }
    recordInboxCommand(command, task: task)
    guard save() else { return reject("无法保存任务。", task: task) }
    drainWorkers()
    return accept(task)
  }

  private func reviseDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else {
      return reject("陈旧命令。", task: task)
    }
    guard ![.cancelled, .succeeded, .frozen, .isolated].contains(task.status) else {
      return reject("任务当前不能改令。", task: task)
    }
    let note = (command.note ?? command.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !note.isEmpty else { return reject("改令缺少说明。", task: task) }
    recordInboxCommand(command, task: task)
    task.revision += 1
    task.updatedAt = delegationNow()
    if command.kind == .revise, let prompt = command.prompt { task.prompt = prompt }
    else {
      task.prompt = task.prompt.isEmpty ? note : task.prompt + "\n\nAdditional user guidance: " + note
    }
    if let workerID = task.workerMessageID,
      let worker = workerMessage(workerID), worker.run == nil
    {
      worker.dispatchedTask = task.prompt
      guard save() else { return reject("无法保存改令。", task: task) }
      return accept(task)
    }
    guard save() else { return reject("无法保存改令。", task: task) }
    if let workerID = task.workerMessageID, let worker = workerMessage(workerID),
      worker.run?.status == .running
    {
      steerWorker(worker, note: note, alreadyVersioned: true)
    }
    return accept(task)
  }

  private func cancelDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else {
      return reject("陈旧命令。", task: task)
    }
    if task.status == .cancelled { return accept(task) }
    recordInboxCommand(command, task: task)
    invalidateLease(task, reason: "cancelled")
    task.status = .cancelled
    task.updatedAt = delegationNow()
    pendingSteerAcks.removeValue(forKey: task.id)
    if let workerID = task.workerMessageID, let worker = workerMessage(workerID), canStopWorker(worker)
    {
      markWorkerStopped(worker)
      if worker.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { worker.hidden = true }
      guard save() else { return reject("无法保存取消。", task: task) }
      stopWorkerProcess(workerID)
    } else if !save() {
      return reject("无法保存取消。", task: task)
    }
    return accept(task)
  }

  private func pauseDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else { return reject("陈旧命令。", task: task) }
    recordInboxCommand(command, task: task)
    if task.status == .running {
      invalidateLease(task, reason: "paused")
      if let workerID = task.workerMessageID { stopWorkerProcess(workerID) }
    }
    task.status = .paused
    task.updatedAt = delegationNow()
    guard save() else { return reject("无法保存暂停。", task: task) }
    return accept(task)
  }

  private func resumeDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else { return reject("陈旧命令。", task: task) }
    guard task.status == .paused || task.status == .waiting else {
      return reject("任务当前不能恢复。", task: task)
    }
    task.status = .queued
    task.nextWakeAt = nil
    task.waitCorrelationID = nil
    task.queuedAt = delegationNow()
    task.updatedAt = delegationNow()
    guard save() else { return reject("无法保存恢复。", task: task) }
    drainWorkers()
    return accept(task)
  }

  private func retryDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else { return reject("陈旧命令。", task: task) }
    if task.status == .frozen || task.status == .isolated {
      return reject("写入结果未核对，不能重试。", task: task)
    }
    guard let workerID = task.workerMessageID, let worker = workerMessage(workerID) else {
      return reject("找不到任务输出。", task: task)
    }
    guard canRetryWorker(worker) else { return reject("任务暂时不可重试。", task: task) }
    retryWorker(worker)
    return accept(delegationTask(id: task.id) ?? task)
  }

  private func waitDelegation(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else { return reject("陈旧命令。", task: task) }
    task.status = .waiting
    task.waitCorrelationID = command.correlationID
    task.waitRevision = task.revision
    task.nextWakeAt = nil
    if let workerID = task.workerMessageID {
      workerFences.removeValue(forKey: workerID)
      if workerAdapters[workerID] != nil { stopWorkerProcess(workerID) }
    }
    let checkpoint = DelegationCheckpoint(
      taskID: task.id, taskRevision: task.revision, nextStep: "wait",
      waitCondition: command.note, callbackCorrelationID: command.correlationID, at: delegationNow())
    context.insert(checkpoint)
    task.updatedAt = delegationNow()
    guard save() else { return reject("无法保存等待。", task: task) }
    drainWorkers()
    return accept(task)
  }

  private func confirmDelegationUncertainty(_ command: DelegationCommand) -> DelegationCommandResult {
    guard let id = command.taskID, let task = delegationTask(id: id) ?? delegationTask(forWorker: id)
    else { return reject("找不到任务。", task: nil) }
    guard cas(task, expected: command.expectedRevision) else { return reject("陈旧命令。", task: task) }
    guard task.status == .frozen || task.status == .isolated else {
      return reject("任务并未冻结。", task: task)
    }
    guard task.workerMessageID.flatMap({ workerAdapters[$0] }) == nil else {
      return reject("执行器尚未退出。", task: task)
    }
    switch command.resolution {
    case .noWrite:
      isolatedResources.remove(task.resourceKey)
      task.freezeReason = nil
      task.status = .queued
      task.queuedAt = delegationNow()
      if let workerID = task.workerMessageID, let worker = workerMessage(workerID) {
        worker.run = nil
        worker.hidden = false
      }
    case .wrote:
      isolatedResources.remove(task.resourceKey)
      task.freezeReason = "wrote"
      task.status = .waiting
    case .unknown, .none:
      task.freezeReason = "uncertain_side_effect"
      task.status = .frozen
    }
    task.updatedAt = delegationNow()
    guard save() else { return reject("无法保存核对结果。", task: task) }
    if task.status == .queued { drainWorkers() }
    return accept(task)
  }

  func workerMessage(_ id: UUID) -> Message? {
    var descriptor = FetchDescriptor<Message>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  func invalidateLease(_ task: DelegationTask, reason: String) {
    if let attempt = currentAttempt(for: task) {
      attempt.status = .superseded
      attempt.endedAt = delegationNow()
      if attempt.evidence.isEmpty { attempt.evidence = reason }
    }
    if let workerID = task.workerMessageID { workerFences.removeValue(forKey: workerID) }
    task.fenceToken += 1
    task.leaseExpiresAt = nil
  }
}
