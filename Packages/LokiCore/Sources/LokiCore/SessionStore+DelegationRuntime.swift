import Foundation
import SwiftData

extension SessionStore {
  public func tickDelegation(now: Date? = nil) {
    if let now { setDelegationNowForTesting(now) }
    expireSteerAcks()
    expireLeases()
    consumeDelegationCallbacks()
  }

  func scheduledWorkerMessages() -> [Message] {
    backfillDelegationTasks()
    let descriptor = FetchDescriptor<Message>(
      predicate: #Predicate { $0.dispatchedTask != nil && $0.run == nil && !$0.hidden },
      sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.sequence)])
    let ready = (try? context.fetch(descriptor)) ?? []
    let now = delegationNow()
    return ready.compactMap { reply -> (Message, Int, Date, Int)? in
      guard let task = ensureDelegation(for: reply) else { return nil }
      guard task.status == .queued, task.workerMessageID == reply.id, workerAdapters[reply.id] == nil else { return nil }
      if isolatedResources.contains(task.resourceKey) { return nil }
      if let wake = task.nextWakeAt, wake > now { return nil }
      if task.budgetRemaining <= 0 { return nil }
      return (reply, effectivePriority(task, now: now), task.queuedAt, reply.sequence)
    }
    .sorted { lhs, rhs in
      if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
      if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
      return lhs.3 < rhs.3
    }
    .map(\.0)
  }

  func effectivePriority(_ task: DelegationTask, now: Date) -> Int {
    let waited = max(0, now.timeIntervalSince(task.queuedAt))
    let steps = min(Int(waited / DelegationSchema.agingInterval),
      Int(DelegationSchema.agingCap / DelegationSchema.agingInterval))
    return min(DelegationSchema.maxPriority, task.priority.rawValue + steps)
  }

  @discardableResult func claimDelegation(_ reply: Message) -> Bool {
    guard let thread = reply.thread, let task = ensureDelegation(for: reply) else { return false }
    let now = delegationNow()
    guard task.status == .queued, task.budgetRemaining > 0 else { return false }
    if isolatedResources.contains(task.resourceKey) { return false }
    if let lease = task.leaseExpiresAt, lease > now, task.fenceToken > 0,
      currentAttempt(for: task)?.status == .running
    { return false }
    if hasConfirmedEffectReplay(task) {
      task.status = .succeeded
      return false
    }
    task.fenceToken += 1
    task.status = .running
    task.leaseExpiresAt = now.addingTimeInterval(DelegationSchema.defaultLeaseDuration)
    task.budgetRemaining -= 1
    task.updatedAt = now
    let attempt = DelegationAttempt(
      taskID: task.id, revision: task.revision, token: task.fenceToken, workerMessageID: reply.id,
      harness: task.launchRuntime ?? thread.agent?.runtime.rawValue ?? "", mayMutate: task.mayMutate,
      leaseExpiresAt: task.leaseExpiresAt ?? now, at: now)
    attempt.status = .running
    context.insert(attempt)
    let run = Run(status: .running)
    if task.launchRuntime == RuntimeKind.pi.rawValue {
      if task.workerSessionID == nil { task.workerSessionID = UUID().uuidString.lowercased() }
      run.cliSessionID = task.workerSessionID
      attempt.nativeSessionID = task.workerSessionID
    }
    reply.run = run
    attempt.runID = run.id
    workerFences[reply.id] = DelegationFence(
      taskID: task.id, revision: task.revision, token: task.fenceToken, workerMessageID: reply.id)
    guard save() else {
      reply.run = nil
      workerFences.removeValue(forKey: reply.id)
      task.status = .queued
      return false
    }
    // Bypass CLI is a black box: persist the risk flag before the process starts.
    attempt.mayMutate = task.mayMutate
    guard save() else {
      stopClaim(reply, task: task, attempt: attempt)
      return false
    }
    return true
  }

  func stopClaim(_ reply: Message, task: DelegationTask, attempt: DelegationAttempt) {
    reply.run = nil
    workerFences.removeValue(forKey: reply.id)
    attempt.status = .cancelled
    attempt.endedAt = delegationNow()
    task.status = .queued
    _ = save()
  }

  func delegationAllowsEvent(_ reply: Message) -> Bool {
    guard reply.isWorkerTask else { return true }
    guard let fence = workerFences[reply.id], let task = delegationTask(id: fence.taskID) else {
      return delegationTask(forWorker: reply.id) == nil && reply.run?.status == .running
    }
    guard task.fenceToken == fence.token, task.status == .running, task.revision == fence.revision,
      pendingSteerAcks[task.id] == nil else { return false }
    if workerAdapters[reply.id] != nil { return true }
    return (task.leaseExpiresAt ?? .distantFuture) >= delegationNow()
  }

  func renewDelegationLease(_ reply: Message) {
    guard let task = delegationTask(forWorker: reply.id), task.status == .running else { return }
    task.leaseExpiresAt = delegationNow().addingTimeInterval(DelegationSchema.defaultLeaseDuration)
  }

  func recordLateWorkerEvidence(_ reply: Message, event: String) {
    // A resumed job may already have a newer attempt. Keep late evidence with its original run.
    let workerID = reply.id
    let query = FetchDescriptor<DelegationAttempt>(predicate: #Predicate { $0.workerMessageID == workerID },
      sortBy: [SortDescriptor(\.token, order: .reverse)])
    guard let attempt = try? context.fetch(query).first else { return }
    let line = event.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !line.isEmpty else { return }
    if attempt.evidence.isEmpty { attempt.evidence = line } else { attempt.evidence += "\n" + line }
    _ = save()
  }

  func commitWorkerResult(_ reply: Message, failed: Bool) {
    guard let task = delegationTask(forWorker: reply.id) else { return }
    let fence = workerFences[reply.id]
    if pendingSteerAcks[task.id] != nil {
      recordLateWorkerEvidence(reply, event: reply.text)
      return
    }
    if let fence, task.fenceToken != fence.token {
      recordLateWorkerEvidence(reply, event: reply.text)
      return
    }
    guard task.status == .running, task.workerMessageID == reply.id else { return }
    task.resultSummary = String((failed ? reply.run?.errorMessage ?? reply.text : reply.text).prefix(1600))
    if let attempt = currentAttempt(for: task) {
      attempt.status = failed ? .failed : .completed
      attempt.endedAt = delegationNow()
      attempt.rawOutput = reply.text
      attempt.nativeSessionID = reply.run?.cliSessionID
    }
    let checkpoint = DelegationCheckpoint(
      taskID: task.id, taskRevision: task.revision, completedSteps: failed ? [] : ["run"],
      artifactRefs: reply.artifacts.map(\.id.uuidString), nextStep: failed ? "retry" : "",
      at: delegationNow())
    context.insert(checkpoint)
    task.status = failed ? .failed : .succeeded
    task.leaseExpiresAt = nil
    task.updatedAt = delegationNow()
    enqueueOutbox(for: reply, task: task, failed: failed)
    if let workerID = task.workerMessageID { workerFences.removeValue(forKey: workerID) }
  }

  func enqueueOutbox(for reply: Message, task: DelegationTask, failed: Bool) {
    let key = "\(task.id.uuidString)|\(task.revision)|\(task.fenceToken)|\(failed ? "fail" : "done")"
    if outboxItem(dedupeKey: key) != nil { return }
    let item = DelegationOutbox(
      dedupeKey: key, taskID: task.id, targetThreadID: task.threadID, targetMessageID: reply.id,
      rawOutputRef: reply.id.uuidString, at: delegationNow())
    context.insert(item)
  }

  func beginOutboxDelivery(_ reply: Message) -> Bool {
    guard let task = delegationTask(forWorker: reply.id) else { return true }
    let items = ((try? context.fetch(FetchDescriptor<DelegationOutbox>())) ?? [])
      .filter { $0.taskID == task.id && $0.targetMessageID == reply.id }
    guard let item = items.last else { return true }
    if item.status == .delivered { return false }
    if item.status == .unknown { return false }
    item.status = .delivering
    item.attemptCount += 1
    item.updatedAt = delegationNow()
    return save()
  }

  func finishOutboxDelivery(_ reply: Message, receipt: String) {
    guard let task = delegationTask(forWorker: reply.id) else { return }
    let items = ((try? context.fetch(FetchDescriptor<DelegationOutbox>())) ?? [])
      .filter { $0.taskID == task.id && $0.targetMessageID == reply.id }
    guard let item = items.last else { return }
    item.status = .delivered
    item.receipt = receipt
    item.updatedAt = delegationNow()
  }

  func recoverUnknownOutbox() {
    let items = ((try? context.fetch(FetchDescriptor<DelegationOutbox>())) ?? [])
    for item in items where item.status == .delivering && item.receipt == nil {
      item.status = .unknown
      item.updatedAt = delegationNow()
    }
    for item in items where item.status == .pending {
      guard let messageID = item.targetMessageID, let reply = workerMessage(messageID),
        let thread = reply.thread
      else { continue }
      announceWorkerResult(reply, in: thread, failed: reply.run?.status == .failed)
    }
    _ = save()
  }

  func noteSteerSent(_ worker: Message) {
    guard let task = delegationTask(forWorker: worker.id) else { return }
    let adapter = workerAdapters[worker.id]
    if let fence = workerFences[worker.id] {
      workerFences[worker.id] = DelegationFence(
        taskID: fence.taskID, revision: task.revision, token: fence.token,
        workerMessageID: fence.workerMessageID)
    }
    if adapter?.providesSteerAcknowledgement == true {
      pendingSteerAcks[task.id] = PendingDelegationSteer(
        taskID: task.id, workerMessageID: worker.id, revision: task.revision,
        token: task.fenceToken,
        deadline: delegationNow().addingTimeInterval(steerAckTimeout))
    }
  }

  func expireSteerAcks() {
    let now = delegationNow()
    for pending in pendingSteerAcks.values where pending.deadline <= now {
      pendingSteerAcks.removeValue(forKey: pending.taskID)
      guard let task = delegationTask(id: pending.taskID) else { continue }
      invalidateLease(task, reason: "steer-ack-timeout")
      if let worker = workerMessage(pending.workerMessageID) {
        markWorkerStopped(worker, cancelTask: false)
      }
      let adapter = workerAdapters[pending.workerMessageID]
      task.status = .isolated
      isolatedResources.insert(task.resourceKey)
      task.freezeReason = "unconfirmed-exit"
      guard save() else { continue }
      if adapter != nil { stopWorkerProcess(pending.workerMessageID) }
      // Only releaseWorker, reached through confirmed process exit, lifts isolation.
      drainWorkers()
    }
  }

  func expireLeases() {
    let now = delegationNow()
    let tasks = ((try? context.fetch(FetchDescriptor<DelegationTask>())) ?? [])
    for task in tasks where task.status == .running {
      guard let expiry = task.leaseExpiresAt, expiry < now else { continue }
      if let workerID = task.workerMessageID, workerAdapters[workerID] != nil { continue }
      recoverInterruptedTask(task, processGone: false)
    }
  }

  public func recoverDelegationAfterInterrupt() {
    backfillDelegationTasks()
    let tasks = ((try? context.fetch(FetchDescriptor<DelegationTask>())) ?? [])
    for task in tasks where task.status == .frozen { isolatedResources.insert(task.resourceKey) }
    for task in tasks where task.status == .running || task.status == .isolated {
      recoverInterruptedTask(task, processGone: false)
    }
    reconcilePersistedEffects()
    recoverUnknownOutbox()
    consumeDelegationCallbacks()
    _ = save()
  }

  func recoverInterruptedTask(_ task: DelegationTask, processGone: Bool) {
    if task.status == .frozen { return }
    if task.status == .cancelled || task.status == .succeeded { return }
    let wasRunning = task.status == .running
    defer {
      if wasRunning, task.status == .isolated || task.status == .frozen,
        let thread = fetchThread(task.threadID), !thread.archived {
        queueColleagueProgress(task, in: thread)
      }
    }
    invalidateLease(task, reason: "interrupt")
    pendingSteerAcks.removeValue(forKey: task.id)
    if !processGone {
      task.status = task.mayMutate ? .frozen : .isolated
      isolatedResources.insert(task.resourceKey)
      task.freezeReason = task.mayMutate ? "uncertain_side_effect" : "unconfirmed-exit"
      return
    }
    if task.mayMutate {
      task.status = .frozen
      task.freezeReason = "uncertain_side_effect"
      return
    }
    if hasConfirmedEffectReplay(task) {
      task.status = .succeeded
      return
    }
    task.status = .queued
    task.queuedAt = delegationNow()
    if let workerID = task.workerMessageID, let worker = workerMessage(workerID) {
      worker.run = nil
      worker.hidden = false
    }
  }

  func reconcilePersistedEffects() {
    let effects = ((try? context.fetch(FetchDescriptor<DelegationEffect>())) ?? [])
    for effect in effects where effect.status == .intent || effect.status == .inFlight {
      if let found = effectLookup?(effect.operationKey) {
        effect.externalID = found
        effect.status = .confirmed
        effect.evidence = "recovered:\(found)"
        effect.updatedAt = delegationNow()
        if let task = delegationTask(id: effect.taskID), task.status == .frozen,
          task.freezeReason == "uncertain_side_effect"
        {
          // Host-managed receipt recovery does not by itself unfreeze a black-box write.
        }
      } else if effectLookup != nil {
        effect.status = .uncertain
        effect.evidence = "unresolved"
        if let task = delegationTask(id: effect.taskID) {
          task.status = .frozen
          task.freezeReason = "uncertain_effect"
        }
      }
    }
  }

  func hasConfirmedEffectReplay(_ task: DelegationTask) -> Bool {
    let effects = ((try? context.fetch(FetchDescriptor<DelegationEffect>())) ?? [])
      .filter { $0.taskID == task.id }
    return !effects.isEmpty && effects.allSatisfy { $0.status == .confirmed }
  }

  func consumeDelegationCallbacks() {
    let items = ((try? context.fetch(FetchDescriptor<DelegationInbox>())) ?? [])
      .filter { $0.kind == .callback && ($0.status == .pending || $0.status == .unmatched) }
      .sorted { ($0.upstreamSequence ?? 0) < ($1.upstreamSequence ?? 0) }
    let tasks = ((try? context.fetch(FetchDescriptor<DelegationTask>())) ?? [])
    for item in items {
      guard let correlation = item.correlationID else {
        item.status = .discarded
        continue
      }
      guard let task = tasks.first(where: { $0.waitCorrelationID == correlation }) else {
        item.status = .unmatched
        continue
      }
      if item.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        item.status = .discarded
        continue
      }
      let revision = item.revision ?? -1
      let sequence = item.upstreamSequence ?? 0
      if revision != (task.waitRevision ?? task.revision) || sequence <= task.lastCallbackSequence {
        item.status = .discarded
        continue
      }
      if task.status != .waiting {
        item.status = .unmatched
        continue
      }
      task.lastCallbackSequence = sequence
      task.status = .queued
      task.waitCorrelationID = nil
      task.queuedAt = delegationNow()
      if let workerID = task.workerMessageID, let worker = workerMessage(workerID) {
        prepareResumedWorker(worker, task: task)
      }
      item.status = .consumed
      item.taskID = task.id
    }
  }

  func markDelegationCancelled(for worker: Message) {
    guard let task = delegationTask(forWorker: worker.id) else { return }
    if let current = task.workerMessageID, current != worker.id { return }
    if task.status == .cancelled { return }
    invalidateLease(task, reason: "cancelled")
    pendingSteerAcks.removeValue(forKey: task.id)
    task.status = .cancelled
    task.updatedAt = delegationNow()
  }

  func latestAttempt(taskID: UUID) -> DelegationAttempt? {
    ((try? context.fetch(FetchDescriptor<DelegationAttempt>())) ?? [])
      .filter { $0.taskID == taskID }
      .max { $0.token < $1.token }
  }

  func outboxItem(dedupeKey: String) -> DelegationOutbox? {
    var descriptor = FetchDescriptor<DelegationOutbox>(predicate: #Predicate { $0.dedupeKey == dedupeKey })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  func noteProcessExit(_ workerID: UUID) {
    guard let task = delegationTask(forWorker: workerID), task.status == .isolated else { return }
    if task.mayMutate {
      task.status = .frozen
      task.freezeReason = "uncertain_side_effect"
    } else {
      isolatedResources.remove(task.resourceKey)
      task.status = .queued
      task.queuedAt = delegationNow()
      if let worker = workerMessage(workerID) { worker.run = nil }
    }
    task.updatedAt = delegationNow()
    _ = save()
  }
}
