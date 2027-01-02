import Foundation
import SwiftData

extension ChatThread {
  var usesColleagueMotherboard: Bool {
    guard let agent else { return false }
    return RuntimeCapabilities.usesColleagueMotherboard(agent.runtime)
  }
}

@MainActor final class ColleagueConnection {
  weak var bridge: LokiControlBridge?
  let token: String
  let environment: [String: String]
  let hint: String

  init(bridge: LokiControlBridge, token: String, environment: [String: String], hint: String) {
    self.bridge = bridge
    self.token = token
    self.environment = environment
    self.hint = hint
  }

  func update(bot: Agent, thread: ChatThread, run: Run) {
    bridge?.updateContext(for: token, context: .init(botID: bot.id, threadID: thread.id, runID: run.id))
  }

  func revoke() { bridge?.revoke(token) }
}

@MainActor protocol ColleagueRuntime: RuntimeConnection {
  var colleague: ColleagueConnection? { get set }
}

extension SessionStore {
  func configureColleague(_ adapter: any RuntimeConnection, runtime: RuntimeKind,
    thread: ChatThread, run: Run, bot: Agent, jobID: UUID?, isWorker: Bool) {
    guard RuntimeCapabilities.usesColleagueMotherboard(runtime),
      let connection = adapter as? any ColleagueRuntime else { return }
    let stream = adapter as? StreamAdapter
    var environment = colleagueEnvironmentProvider?(thread, run, jobID, isWorker) ?? [:]

    do {
      if controlBridge == nil {
        controlBridge = try LokiControlBridge(baseDirectory: controlBridgeBaseDirectory) { [weak self] owner, action in
          guard let self else { return .init(exitCode: 1, error: "Session closed") }
          return await self.handleControl(action, owner: owner)
        }
      }
      if let bridge = controlBridge {
        let token = bridge.register(.init(botID: bot.id, threadID: thread.id, runID: run.id,
          jobID: jobID, isWorker: isWorker))
        environment.merge(bridge.environment(for: token)) { _, credential in credential }
        let base = stream?.environment ?? (adapter as? AntigravityAdapter)?.environment ?? ProcessInfo.processInfo.environment
        let path = environment["PATH"] ?? base["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = bridge.executableURL.deletingLastPathComponent().path + ":" + path
        var hint = colleagueHintOverride ?? (isWorker ? LokiColleaguePrompt.workerHint : LokiColleaguePrompt.minimalHint)
        if runtime == .pi {
          stream?.piDirectory = controlBridgeBaseDirectory.appending(path: "PiSessions")
          stream?.extraSkills = colleagueSkillPaths ?? [bridge.skillURL.path]
        } else {
          hint += "\nSee \(bridge.skillURL.path) for loki-ctl usage."
        }
        connection.colleague = ColleagueConnection(bridge: bridge, token: token, environment: environment, hint: hint)
        if runtime == .pi { stream?.instructions += "\n" + hint }
        stream?.extraEnvironment = environment
      }
    } catch {
      errorMessage = "loki-ctl: " + error.localizedDescription
    }
  }

  @MainActor func handleControl(_ action: BotControlAction, owner: BotControlContext) async -> BotControlResponse {
    func fail(_ reason: String) -> BotControlResponse { .init(exitCode: 1, error: reason) }
    guard !shuttingDown, let thread = fetchThread(owner.threadID), !thread.archived,
      let bot = thread.agent, bot.id == owner.botID else { return fail("Thread unavailable") }

    func describe(_ job: DelegationTaskSnapshot) -> String {
      "\(job.id) rev=\(job.revision) status=\(job.status.rawValue) goal=\(job.prompt.prefix(300))"
        + (job.resultSummary.map { " summary=\($0.prefix(300))" } ?? "")
    }
    func result(_ command: DelegationCommandResult) -> BotControlResponse {
      guard command.accepted, let job = command.snapshot else { return fail(command.reason ?? "Job rejected") }
      markWorkspaceDirty(catalog: false, threadID: thread.id, messageID: job.workerMessageID)
      bumpWorkspaceLiveTick()
      return .init(output: describe(job))
    }

    switch action {
    case .desktop(let desktop):
      if case .annotate = desktop, skydiveThreadID == nil { return fail("No active desktop canvas") }
      if let skydiveThreadID {
        guard owner.threadID == skydiveThreadID else { return fail("Desktop belongs to another thread") }
        if case .resume = desktop { return fail("Resume from the floating panel") }
      }
      return await desktopArbiter.control(desktop, observe: desktopObserveHandler)
    case .jobStart(let goal, let priority):
      let level: DelegationPriority?
      switch priority?.lowercased() {
      case nil: level = nil
      case "named", "high": level = .named
      case "commitment", "normal": level = .commitment
      case "routine", "low": level = .routine
      default: return fail("Expected priority routine, commitment or named")
      }
      let sources = owner.runID.flatMap { id in
        thread.messages.first { $0.run?.id == id && !$0.isWorkerTask && !$0.isProactive }?.sourceMessageIDs
      } ?? []
      return result(colleagueStartJob(goal: goal, priority: level, in: thread, sourceMessageIDs: sources))
    case .jobList:
      let jobs = colleagueListJobs(in: thread)
      return .init(output: jobs.isEmpty ? "No jobs" : jobs.map(describe).joined(separator: "\n"))
    case .jobShow(let id):
      guard let detail = colleagueShowJob(id: id, in: thread) else { return fail("Job not found: \(id)") }
      return .init(output: detail)
    case .jobSteer(let id, let note, let revision):
      return result(colleagueSteerJob(id: id, note: note, expectedRevision: revision, in: thread))
    case .jobPause(let id, let reason, let revision):
      return result(colleaguePauseJob(id: id, reason: reason, expectedRevision: revision, in: thread))
    case .jobResume(let id, let note, let revision):
      return result(colleagueResumeJob(id: id, note: note, expectedRevision: revision, in: thread))
    case .jobCancel(let id, let revision):
      return result(colleagueCancelJob(id: id, expectedRevision: revision, in: thread))
    case .jobProgress(let summary):
      guard owner.isWorker, let id = owner.jobID, let task = delegationTask(id: id),
        task.threadID == thread.id, let worker = task.workerMessageID.flatMap(workerMessage),
        worker.run?.id == owner.runID, delegationAllowsEvent(worker),
        !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fail("No active job") }
      let update = String(summary.prefix(1600))
      if task.resultSummary != update {
        task.resultSummary = update
        task.updatedAt = delegationNow()
        queueColleagueProgress(task, in: thread)
        guard save() else { return fail("Cannot save progress") }
      }
      return result(accept(task))
    case .jobWait(let target, let condition, let summary, let next):
      guard let id = target ?? owner.jobID else { return fail("Missing job ID") }
      let transition = colleagueWaitJob(id: id, waitFor: condition, summary: summary, nextStep: next, in: thread)
      if transition.accepted, owner.jobID == id, let task = delegationTask(id: id) {
        queueColleagueProgress(task, in: thread)
        guard save() else { return fail("Cannot save waiting event") }
      }
      return result(transition)
    case .jobEscalate(let target, let question):
      guard let id = target ?? owner.jobID else { return fail("Missing job ID") }
      guard colleagueEscalateJob(id: id, question: question, in: thread) else { return fail("Cannot escalate job \(id)") }
      markWorkspaceDirty(catalog: false, threadID: thread.id, messageID: delegationTask(id: id)?.workerMessageID)
      bumpWorkspaceLiveTick()
      return .init(output: "Escalated \(id)")
    case .silent(let note):
      guard let runID = owner.runID, let reply = thread.messages.first(where: { $0.run?.id == runID }),
        colleagueMarkSilent(replyID: reply.id, in: thread, note: note) else { return fail("No active reply") }
      return .init(output: "Silent")
    case .watch(let source, let locator, let jobID, let criteria):
      if let jobID, delegationTask(id: jobID)?.threadID != thread.id { return fail("Job not found") }
      let kind: SubscriptionSourceKind = switch source.lowercased() {
      case "git", "localgit": .localGit
      case "github", "githubreleases": .githubReleases
      default: .synthetic
      }
      guard let id = createSubscription(bot: bot, thread: thread, sourceKind: kind,
        locator: locator, origin: jobID == nil && RuntimeCapabilities.usesColleagueMotherboard(bot.runtime) ? .piWatch : .explicit,
        impactCriteria: criteria ?? "", intervalSeconds: 0, dailyMinute: nil, now: .now, targetJobID: jobID) else {
        return fail("Cannot subscribe to \(locator)")
      }
      return .init(output: "Watching \(kind.rawValue) subscription=\(id)")
    case .remind(let seconds, let note, let jobID):
      if let jobID, delegationTask(id: jobID)?.threadID != thread.id { return fail("Job not found") }
      do { return try scheduleReminder(seconds, note: note, jobID: jobID, owner: owner) }
      catch { return fail(error.localizedDescription) }
    }
  }

  private func scheduleReminder(_ seconds: Int, note: String, jobID: UUID?, owner: BotControlContext)
    throws -> BotControlResponse {
    guard seconds <= Int.max / 1_000_000_000 else { return .init(exitCode: 1, error: "Reminder delay too large") }
    let id = UUID()
    let payload = try JSONEncoder().encode(["note": note, "afterSeconds": String(seconds)])
    let event = BotEvent(id: id, botID: owner.botID, threadID: owner.threadID, kind: .timerFired,
      dedupeKey: BotEvent.dedupeKey(kind: .timerFired, sourceID: id),
      payloadJSON: String(decoding: payload, as: UTF8.self), jobID: jobID)
    guard try event.insertIfNew(in: context), save() else { return .init(exitCode: 1, error: "Cannot save reminder") }
    armReminder(event)
    return .init(output: "Reminder scheduled \(id)")
  }

  // Persist deadlines in BotEvent, never a process-local countdown. A relaunch
  // can restore an overdue reminder without rescheduling the full delay.
  private func armReminder(_ event: BotEvent) {
    let id = event.id
    guard reminderTimers[id] == nil, event.status == .pending,
      let payload = try? JSONDecoder().decode([String: String].self, from: Data(event.payloadJSON.utf8)),
      let seconds = payload["afterSeconds"].flatMap(Int.init), seconds >= 0,
      let note = payload["note"] else { return }
    let remaining = max(0, event.createdAt.addingTimeInterval(Double(seconds)).timeIntervalSinceNow)
    reminderTimers[id] = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
      guard let self else { return }
      self.reminderTimers[id] = nil
      guard !self.shuttingDown, event.status == .pending else { return }
      guard let thread = self.fetchThread(event.threadID), !thread.archived,
        thread.agent?.id == event.botID else {
        event.markDiscarded()
        self.save()
        return
      }
      guard thread.usesColleagueMotherboard, thread.agent?.enabled == true else { return }
      self.enqueueWake("Reminder: " + note, events: [event], in: thread)
    }
  }

  func restoreColleagueEvents() {
    guard !shuttingDown, context.container.schema.entities.contains(where: { $0.name == "BotEvent" }) else { return }
    let query = FetchDescriptor<BotEvent>(predicate: #Predicate { $0.statusRaw == "pending" })
    for event in (try? context.fetch(query)) ?? [] {
      guard let thread = fetchThread(event.threadID), !thread.archived, thread.agent?.id == event.botID,
        thread.usesColleagueMotherboard, thread.agent?.enabled == true else { continue }
      switch event.kind {
      case .timerFired: armReminder(event)
      case .workerProgress, .workerFinished:
        if let worker = event.sourceMessageID { scheduleColleagueWake(worker, in: thread) }
      default: break
      }
    }
  }

  func enqueueWake(_ text: String, events: [BotEvent], in thread: ChatThread) {
    let input = Message(role: .user, text: text, sequence: nextSequence(in: thread))
    input.hidden = true
    input.isProactive = true
    input.delivery = .pending
    thread.messages.append(input)
    for event in events {
      event.wakeInputID = input.id
      event.markInFlight()
      if event.kind == .workerFinished, let workerID = event.sourceMessageID, let worker = workerMessage(workerID) {
        finishOutboxDelivery(worker, receipt: input.id.uuidString)
      }
    }
    if save() { drain(thread) }
  }

  func finishWake(inputID: UUID, delivered: Bool) {
    guard context.container.schema.entities.contains(where: { $0.name == "BotEvent" }) else { return }
    let query = FetchDescriptor<BotEvent>(predicate: #Predicate { $0.wakeInputID == inputID })
    for event in (try? context.fetch(query)) ?? [] {
      if delivered { event.markConsumed() } else { event.markDiscarded() }
    }
  }

  func discardControlEvents(threadID: UUID? = nil, jobID: UUID? = nil) {
    guard context.container.schema.entities.contains(where: { $0.name == "BotEvent" }) else { return }
    let query = FetchDescriptor<BotEvent>(predicate: #Predicate {
      $0.statusRaw == "pending" || $0.statusRaw == "inFlight"
    })
    for event in (try? context.fetch(query)) ?? [] {
      guard event.kind == .timerFired || event.kind == .workerFinished || event.kind == .workerProgress,
        threadID == nil || event.threadID == threadID, jobID == nil || event.jobID == jobID else { continue }
      reminderTimers.removeValue(forKey: event.id)?.cancel()
      event.markDiscarded()
    }
    if let threadID, jobID == nil {
      colleagueWakeTimers.removeValue(forKey: threadID)?.cancel()
      pendingColleagueCompletions[threadID] = nil
    }
  }

  func shutdownControlBridge() {
    // Shutdown stops drivers only. Archive and cancellation explicitly discard events.
    controlBridge?.shutdown()
    controlBridge = nil
    for task in reminderTimers.values { task.cancel() }
    reminderTimers.removeAll()
    for task in colleagueWakeTimers.values { task.cancel() }
    colleagueWakeTimers.removeAll()
    pendingColleagueCompletions.removeAll()
    if context.hasChanges { save() }
  }
}
