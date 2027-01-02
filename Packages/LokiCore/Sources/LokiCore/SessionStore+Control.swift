import Foundation
import SwiftData

extension SessionStore {

  func configureColleague(_ stream: StreamAdapter, thread: ChatThread, run: Run, bot: Agent,
    jobID: UUID?, isWorker: Bool) {
    stream.piDirectory = controlBridgeBaseDirectory.appending(path: "PiSessions")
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
        stream.controlBridge = bridge
        stream.controlToken = token
        environment.merge(bridge.environment(for: token)) { _, credential in credential }
        let path = environment["PATH"] ?? stream.environment["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = bridge.executableURL.deletingLastPathComponent().path + ":" + path
        stream.extraSkills = colleagueSkillPaths ?? [bridge.skillURL.path]
        stream.instructions += "\n" + (colleagueHintOverride ?? LokiColleaguePrompt.minimalHint)
      }
    } catch {
      errorMessage = "loki-ctl: " + error.localizedDescription
    }
    stream.extraEnvironment = environment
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
      return result(colleagueStartJob(goal: goal, priority: level, in: thread))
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
    case .jobWait(let target, let condition, let summary, let next):
      guard let id = target ?? owner.jobID else { return fail("Missing job ID") }
      return result(colleagueWaitJob(id: id, waitFor: condition, summary: summary, nextStep: next, in: thread))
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
      guard let id = createExplicitSubscription(bot: bot, thread: thread, sourceKind: kind,
        locator: locator, impactCriteria: criteria ?? "", targetJobID: jobID) else {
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
    reminderTimers[id] = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard let self else { return }
      self.reminderTimers[id] = nil
      guard !self.shuttingDown, let thread = self.fetchThread(owner.threadID), !thread.archived,
        thread.agent?.id == owner.botID, thread.agent?.runtime == .pi else {
        event.markDiscarded()
        self.save()
        return
      }
      self.enqueueWake("Reminder: " + note, events: [event], in: thread)
    }
    return .init(output: "Reminder scheduled \(id)")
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
      if let workerID = event.sourceMessageID, let worker = workerMessage(workerID) {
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
      guard event.kind == .timerFired || event.kind == .workerFinished,
        threadID == nil || event.threadID == threadID, jobID == nil || event.jobID == jobID else { continue }
      reminderTimers.removeValue(forKey: event.id)?.cancel()
      event.markDiscarded()
    }
    if let threadID, jobID == nil {
      piWakeTimers.removeValue(forKey: threadID)?.cancel()
      pendingPiCompletions[threadID] = nil
    }
  }

  func shutdownControlBridge() {
    discardControlEvents()
    controlBridge?.shutdown()
    controlBridge = nil
    for task in reminderTimers.values { task.cancel() }
    reminderTimers.removeAll()
    for task in piWakeTimers.values { task.cancel() }
    piWakeTimers.removeAll()
    pendingPiCompletions.removeAll()
    if context.hasChanges { save() }
  }
}
