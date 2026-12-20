import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor private final class HoldingWorker: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var providesSteerAcknowledgement = false
  var awaitingConfirmedExit = false
  var prompts: [String] = []
  var steers: [String] = []
  var cancelled = false
  var startCount = 0
  private var pending: [(RuntimeEvent) -> Void] = []

  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    startCount += 1
    prompts.append(prompt)
    session(UUID().uuidString)
    pending.append(emit)
  }
  func finish(_ text: String) {
    guard !pending.isEmpty else { return }
    let emit = pending.removeFirst()
    emit(.text(text))
    emit(.done)
  }
  func push(_ event: RuntimeEvent) { pending.last?(event) }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard acceptsSteering else { throw RuntimeFailure("no steer") }
    steers.append(prompt)
    pending.append(emit)
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {
    cancelled = true
    if !awaitingConfirmedExit { pending.removeAll() }
  }
}

@MainActor struct DelegationStage1Tests {
  private func setup(configure: ((HoldingWorker) -> Void)? = nil) throws
    -> (ModelContainer, SessionStore, () -> HoldingWorker?, ChatThread, Agent)
  {
    var latest: HoldingWorker?
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let runtime = HoldingWorker()
      configure?(runtime)
      latest = runtime
      return runtime
    })
    let bot = Agent(name: "Worker", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    return (container, store, { latest }, thread, bot)
  }

  @discardableResult
  private func startTask(_ store: SessionStore, thread: ChatThread, prompt: String) throws -> Message {
    let result = store.applyDelegationCommand(
      DelegationCommand(kind: .start, threadID: thread.id, prompt: prompt, sourceMessageIDs: []))
    #expect(result.accepted)
    return try #require(thread.orderedMessages.last { $0.dispatchedTask == prompt })
  }

  @Test func dispatchPersistsVersionedTaskAttemptAndKeepsSourceIDs() throws {
    let (container, store, _, thread, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let user = Message(role: .user, text: "查日程", sequence: 0)
    thread.messages.append(user)
    #expect(store.save())
    let worker = store.makeWorker("查日程", sources: [user.id], in: thread, agent: thread.agent!)
    #expect(store.save())
    store.drainWorkers()
    let snapshot = try #require(store.delegationSnapshot(for: worker.id))
    #expect(snapshot.id == worker.id)
    #expect(snapshot.revision == 1)
    #expect(snapshot.status == .running)
    #expect(snapshot.sourceMessageIDs == [user.id])
    #expect(snapshot.mayMutate)
    let attempts = try container.mainContext.fetch(FetchDescriptor<DelegationAttempt>())
    #expect(attempts.count == 1)
    #expect(attempts.first?.token == snapshot.fenceToken)
    #expect(attempts.first?.mayMutate == true)
    #expect(thread.agent?.permissionMode == BotPermissionMode.storedDefault)
  }

  @Test func twoTasksCanBeRevisedAndCancelledIndependently() throws {
    var adapters: [HoldingWorker] = []
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let runtime = HoldingWorker()
      runtime.acceptsSteering = true
      adapters.append(runtime)
      return runtime
    })
    let bot = Agent(name: "Worker", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    defer { withExtendedLifetime(container) {} }
    let first = try startTask(store, thread: thread, prompt: "任务甲")
    let second = try startTask(store, thread: thread, prompt: "任务乙")
    #expect(first.run?.status == .running)
    #expect(second.run?.status == .running)
    let snapA = try #require(store.delegationSnapshot(for: first.id))
    let steered = store.applyDelegationCommand(
      DelegationCommand(kind: .steer, taskID: snapA.id, expectedRevision: snapA.revision, note: "只改甲"))
    #expect(steered.accepted)
    #expect(steered.snapshot?.revision == snapA.revision + 1)
    #expect(first.run?.status == .running)
    let snapB = try #require(store.delegationSnapshot(for: second.id))
    let cancelled = store.applyDelegationCommand(
      DelegationCommand(kind: .cancel, taskID: snapB.id, expectedRevision: snapB.revision))
    #expect(cancelled.accepted)
    #expect(cancelled.snapshot?.status == .cancelled)
    #expect(first.run?.status == .running)
    #expect(second.run?.status == .cancelled)
    #expect(store.delegationSnapshot(for: first.id)?.status == .running)
    #expect(adapters.first?.steers == ["只改甲"])
  }

  @Test func staleCancelAfterRevisionBumpIsRejected() throws {
    let (container, store, _, thread, _) = try setup { $0.acceptsSteering = true }
    defer { withExtendedLifetime(container) {} }
    let worker = try startTask(store, thread: thread, prompt: "任务甲")
    var revision = try #require(store.delegationSnapshot(for: worker.id)?.revision)
    for index in 1...7 {
      let result = store.applyDelegationCommand(
        DelegationCommand(
          kind: .steer, taskID: worker.id, expectedRevision: revision, note: "改令\(index)"))
      #expect(result.accepted)
      revision = try #require(result.snapshot?.revision)
    }
    #expect(revision == 8)
    let stale = store.applyDelegationCommand(
      DelegationCommand(kind: .cancel, taskID: worker.id, expectedRevision: 7))
    #expect(!stale.accepted)
    #expect(store.delegationSnapshot(for: worker.id)?.revision == 8)
    #expect(store.delegationSnapshot(for: worker.id)?.status == .running)
    #expect(worker.run?.status == .running)
  }

  @Test func discardedSteerAckTimesOutAndLateAckCannotCommit() throws {
    let (container, store, latest, thread, _) = try setup {
      $0.acceptsSteering = true
      $0.providesSteerAcknowledgement = true
    }
    defer { withExtendedLifetime(container) {} }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    store.setDelegationNowForTesting(start)
    store.steerAckTimeout = 30
    let worker = try startTask(store, thread: thread, prompt: "任务甲")
    let runtime = try #require(latest())
    let before = try #require(store.delegationSnapshot(for: worker.id))
    let steered = store.applyDelegationCommand(
      DelegationCommand(kind: .steer, taskID: worker.id, expectedRevision: before.revision, note: "新方向"))
    #expect(steered.accepted)
    let after = try #require(steered.snapshot)
    store.setDelegationNowForTesting(start.addingTimeInterval(31))
    store.tickDelegation()
    let timedOut = try #require(store.delegationSnapshot(for: worker.id))
    #expect(timedOut.status == .frozen)
    #expect(timedOut.freezeReason == "uncertain_side_effect")
    #expect(timedOut.fenceToken != after.fenceToken)
    #expect(worker.run?.status == .cancelled)
    #expect(
      !store.acknowledgeDelegationSteer(
        taskID: worker.id, revision: after.revision, token: after.fenceToken))
    runtime.finish("LATE_SHOULD_NOT_COMMIT")
    #expect(worker.text.contains("LATE_SHOULD_NOT_COMMIT") == false)
    #expect(store.delegationSnapshot(for: worker.id)?.status == .frozen)
    #expect(!store.canRetryWorker(worker))
  }

  @Test func unconfirmedExitIsolatesTaskAndBlocksTakeover() throws {
    let (container, store, latest, thread, _) = try setup {
      $0.acceptsSteering = true
      $0.providesSteerAcknowledgement = true
    }
    defer { withExtendedLifetime(container) {} }
    let start = Date(timeIntervalSince1970: 1_800_000_100)
    store.setDelegationNowForTesting(start)
    let worker = try startTask(store, thread: thread, prompt: "任务甲")
    let runtime = try #require(latest())
    runtime.awaitingConfirmedExit = true
    let before = try #require(store.delegationSnapshot(for: worker.id))
    #expect(
      store.applyDelegationCommand(
        DelegationCommand(kind: .steer, taskID: worker.id, expectedRevision: before.revision, note: "改")
      ).accepted)
    store.setDelegationNowForTesting(start.addingTimeInterval(31))
    store.tickDelegation()
    #expect(store.delegationSnapshot(for: worker.id)?.status == .isolated)
    let blocked = store.applyDelegationCommand(
      DelegationCommand(kind: .start, threadID: thread.id, prompt: "接管"))
    #expect(blocked.accepted)
    let takeover = try #require(thread.orderedMessages.last { $0.dispatchedTask == "接管" })
    #expect(takeover.run == nil)
    #expect(store.delegationSnapshot(for: takeover.id)?.status == .queued)
  }

  @Test func blackBoxCrashFreezesAndDoesNotReplay() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "workers.store")
    let writes = directory.appending(path: "writes.txt")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var startCount = 0
    do {
      let runtime = HoldingWorker()
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext, makeCodex: { _ in runtime })
      let bot = Agent(name: "BlackBox", runtime: .codex)
      bot.defaultWorkdir = directory.path
      container.mainContext.insert(bot)
      let thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = "/bin/echo"
      thread.workingDirectory = directory.path
      let worker = try startTask(store, thread: thread, prompt: "写入替身")
      startCount = runtime.startCount
      try "1".write(to: writes, atomically: true, encoding: .utf8)
      #expect(worker.run?.status == .running)
      #expect(store.delegationSnapshot(for: worker.id)?.mayMutate == true)
    }
    let runtime = HoldingWorker()
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in runtime })
    try store.seedIfNeeded()
    store.resumePendingWork()
    let tasks = try container.mainContext.fetch(FetchDescriptor<DelegationTask>())
    let task = try #require(tasks.first)
    #expect(task.status == .frozen)
    #expect(task.freezeReason == "uncertain_side_effect")
    #expect(runtime.startCount == 0)
    #expect(startCount == 1)
    #expect(try String(contentsOf: writes, encoding: .utf8) == "1")
    let worker = try #require(
      try container.mainContext.fetch(FetchDescriptor<Message>()).first { $0.dispatchedTask != nil })
    #expect(!store.canRetryWorker(worker))
  }

  @Test func confirmedEffectIsNotReplayedAfterCrash() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "effect.store")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let taskID: UUID
    do {
      let runtime = HoldingWorker()
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext, makeCodex: { _ in runtime })
      let bot = Agent(name: "Effect", runtime: .codex)
      bot.defaultWorkdir = directory.path
      container.mainContext.insert(bot)
      let thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = "/bin/echo"
      let worker = try startTask(store, thread: thread, prompt: "提 PR")
      taskID = worker.id
      #expect(store.persistEffectIntent(taskID: taskID, operationKey: "repo|T2|main|createPR", input: "draft") != nil)
      #expect(store.persistEffectReceipt(operationKey: "repo|T2|main|createPR", externalID: "pr-1"))
    }
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in HoldingWorker() })
    store.effectLookup = { key in key == "repo|T2|main|createPR" ? "pr-1" : nil }
    try store.seedIfNeeded()
    let effect = try #require(
      try container.mainContext.fetch(FetchDescriptor<DelegationEffect>()).first)
    #expect(effect.status == .confirmed)
    #expect(effect.externalID == "pr-1")
    store.resumePendingWork()
    #expect(store.delegationSnapshot(for: taskID)?.status == .frozen)
  }

  @Test func recoveredIntentLooksUpExternalReceipt() throws {
    let (container, store, _, thread, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let worker = try startTask(store, thread: thread, prompt: "托管动作")
    #expect(store.persistEffectIntent(taskID: worker.id, operationKey: "push-key", input: "sha") != nil)
    store.effectLookup = { $0 == "push-key" ? "commit-9" : nil }
    store.reconcilePersistedEffects()
    let effect = try #require(store.delegationEffect("push-key"))
    #expect(effect.status == .confirmed)
    #expect(effect.externalID == "commit-9")
  }

  @Test func lateOrStaleCallbackDoesNotOverwriteNewerState() throws {
    let (container, store, latest, thread, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let worker = try startTask(store, thread: thread, prompt: "等 CI")
    try #require(latest()).finish("partial stays raw")
    #expect(worker.text == "partial stays raw")
    let waiting = store.applyDelegationCommand(
      DelegationCommand(
        kind: .wait, taskID: worker.id, expectedRevision: 1, note: "ci", correlationID: "ci-1"))
    #expect(waiting.accepted)
    #expect(
      store.recordDelegationCallback(
        DelegationCallback(
          source: "ci", scope: thread.id.uuidString, externalEventID: "evt-old",
          correlationID: "ci-1", revision: 0, upstreamSequence: 1)))
    #expect(store.delegationSnapshot(for: worker.id)?.status == .waiting)
    #expect(
      store.recordDelegationCallback(
        DelegationCallback(
          source: "ci", scope: thread.id.uuidString, externalEventID: "evt-ok",
          correlationID: "ci-1", revision: 1, upstreamSequence: 2)))
    #expect(store.delegationSnapshot(for: worker.id)?.status != .waiting)
    let revision = store.delegationSnapshot(for: worker.id)?.revision
    #expect(
      store.recordDelegationCallback(
        DelegationCallback(
          source: "ci", scope: thread.id.uuidString, externalEventID: "evt-ok",
          correlationID: "ci-1", revision: 1, upstreamSequence: 2)))
    #expect(store.delegationSnapshot(for: worker.id)?.revision == revision)
    #expect(
      store.recordDelegationCallback(
        DelegationCallback(
          source: "ci", scope: thread.id.uuidString, externalEventID: "evt-late",
          correlationID: "ci-1", revision: 1, upstreamSequence: 1)))
    #expect(store.delegationSnapshot(for: worker.id)?.revision == revision)
  }

  @Test func schedulerPrefersNamedWorkThenAgesRoutineUp() throws {
    var started: [HoldingWorker] = []
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let runtime = HoldingWorker()
      started.append(runtime)
      return runtime
    })
    let bot = Agent(name: "Worker", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    defer { withExtendedLifetime(container) {} }
    let start = Date(timeIntervalSince1970: 1_800_000_200)
    store.setDelegationNowForTesting(start)
    for index in 0..<4 {
      _ = try startTask(store, thread: thread, prompt: "named-\(index)")
    }
    #expect(started.count == 4)
    let routine = store.makeWorker("routine", sources: [], in: thread, agent: thread.agent!)
    routine.savedTaskID = UUID()
    if let record = store.ensureDelegation(for: routine) {
      record.priority = .routine
      record.queuedAt = start
    }
    #expect(store.save())
    store.drainWorkers()
    #expect(started.count == 4)
    #expect(routine.run == nil)
    store.setDelegationNowForTesting(start.addingTimeInterval(10 * 60))
    started[0].finish("done-0")
    #expect(started.contains { $0.prompts.contains { $0.contains("routine") } } || routine.run?.status == .running)
  }

  @Test func leaseExpiryDoesNotUnfreezeUncertainWrites() throws {
    let (container, store, _, thread, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let start = Date(timeIntervalSince1970: 1_800_000_300)
    store.setDelegationNowForTesting(start)
    let worker = try startTask(store, thread: thread, prompt: "冻结")
    let task = try #require(store.delegationTask(id: worker.id))
    task.status = .frozen
    task.freezeReason = "uncertain_side_effect"
    task.leaseExpiresAt = start.addingTimeInterval(-1)
    #expect(store.save())
    store.setDelegationNowForTesting(start.addingTimeInterval(1_000))
    store.tickDelegation()
    #expect(store.delegationSnapshot(for: worker.id)?.status == .frozen)
  }

  @Test func workerCompletionKeepsRawOutputAcrossSwitch() throws {
    let (container, store, latest, thread, bot) = try setup()
    defer { withExtendedLifetime(container) {} }
    let worker = try startTask(store, thread: thread, prompt: "原文")
    #expect(store.selectHarness(.claude, model: .init(model: "x"), in: thread))
    #expect(store.delegationTask(forWorker: worker.id)?.launchRuntime == "codex")
    try #require(latest()).finish("RAW_AGENT_OUTPUT")
    #expect(worker.text == "RAW_AGENT_OUTPUT")
    #expect(store.delegationSnapshot(for: worker.id)?.status == .succeeded)
    let outbox = try container.mainContext.fetch(FetchDescriptor<DelegationOutbox>())
    #expect(outbox.count == 1)
    #expect(outbox.first?.status == .delivered)
    #expect(bot.permissionMode == BotPermissionMode.bypassPermissions.rawValue)
    #expect(store.selectHarness(.claude, model: .init(model: "x"), in: thread))
  }
}

extension DelegationStage1Tests {
  @Test func commandsInTheComposerStayScopedAndDoNotLaunchAChatTurn() throws {
    let (container, store, latest, thread, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("/loki start inspect release", in: thread))
    let worker = try #require(thread.messages.first { $0.isWorkerTask })
    let runtime = try #require(latest())
    #expect(runtime.startCount == 1)
    #expect(!store.isBusy(thread))
    #expect(store.send("/loki status", in: thread))
    #expect(thread.orderedMessages.last?.text.contains(worker.id.uuidString) == true)
    #expect(!store.send("/loki stop invalid", in: thread))
    let other = Agent(name: "Other", runtime: .codex)
    container.mainContext.insert(other)
    let otherThread = try #require(store.homeThread(for: other))
    #expect(!store.send("/loki stop \(worker.id) 1", in: otherThread))
    #expect(!runtime.cancelled)
    #expect(store.send("/loki stop \(worker.id) 1", in: thread))
    #expect(runtime.cancelled)
    #expect(latest() === runtime)
  }

  @Test func attachedRouterEvidenceIsInvalidatedWhenExecutableChanges() async throws {
    let (container, store, _, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let binary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: binary) }
    try "#!/bin/sh\ncase $1 in --version) echo 2.3.4;; --help) echo --tools;; esac\n"
      .write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let stream = StreamAdapter(runtime: .claude)
    store.observeRouterInventory(stream, runtime: .claude, binary: binary.path, directory: "/tmp")
    #expect(!store.currentRouter(.claude, binary: binary.path).eligible)
    stream.onToolInventory?(true)
    for _ in 0..<200 where !store.routerProbes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.currentRouter(.claude, binary: binary.path).eligible)
    try "changed".write(to: binary, atomically: true, encoding: .utf8)
    #expect(!store.currentRouter(.claude, binary: binary.path).eligible)
  }
}
