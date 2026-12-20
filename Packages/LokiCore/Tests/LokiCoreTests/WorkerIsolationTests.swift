import Foundation
import SwiftData
import Testing

@testable import LokiCore

/// A connection that records what it was asked to do and can be finished on
/// demand, so a test can hold a worker open while it does something else.
@MainActor private final class Scripted: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var prompts: [String] = []
  var cancelled = false
  private var pending: [(RuntimeEvent) -> Void] = []

  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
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
  func push(_ event: RuntimeEvent) { pending.first?(event) }
  var isHolding: Bool { !pending.isEmpty }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("Scripted does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { cancelled = true; pending.removeAll() }
}

/// A background worker runs outside the conversation. These are the ways it
/// could leak into the conversation if the two were not kept apart.
@MainActor struct WorkerIsolationTests {
  private func setup() throws -> (ModelContainer, SessionStore, ChatThread) {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in Scripted() })
    let bot = Agent(name: "Bot", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    return (container, store, thread)
  }

  /// Completes the conversation's own turn with a reply that hands work off.
  /// The worker the store starts is a second message, in the transcript below.
  @discardableResult
  private func dispatch(_ store: SessionStore, in thread: ChatThread, task: String) -> Message? {
    guard
      let reply = thread.orderedMessages.last(where: {
        $0.role == .assistant && $0.dispatchedTask == nil
      })
    else { return nil }
    reply.text = "On it.\(DispatchMarker.open){\"task\": \"\(task)\"}\(DispatchMarker.close)"
    store.apply(.done, reply: reply, thread: thread)
    #expect(!thread.messages.contains { $0.dispatchedTask == task })
    _ = try? store.applyExplicitCommand("/loki start " + task, in: thread, sourceIDs: reply.sourceMessageIDs ?? [])
    return thread.orderedMessages.last { $0.dispatchedTask != nil }
  }

  /// A worker is not the conversation. While it runs, the reader can still send
  /// a message and have it answered — that is the whole reason workers exist.
  @Test func aRunningWorkerDoesNotMakeTheThreadBusy() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    #expect(worker.run?.status == .running)
    // The worker is running, and the conversation is still free.
    #expect(!store.isBusy(thread))

    // And a message sent now starts a turn instead of queueing behind it.
    #expect(store.send("再说一句", in: thread))
    let running = thread.orderedMessages.filter {
      $0.run?.status == .running && $0.dispatchedTask == nil
    }
    #expect(running.count == 1)
  }

  /// A worker finishing must not make the conversation look finished.
  @Test func aFinishedWorkerDoesNotEndTheConversationTurn() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    #expect(store.send("顺便问一句", in: thread))
    store.apply(.done, reply: worker, thread: thread)

    // The worker is done; the reader's own turn is not.
    #expect(worker.run?.status == .completed)
    #expect(store.isBusy(thread))
  }

  @Test func stoppingAReplyLeavesItsWorkerAndLaterInputAlone() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("Background work", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "Background worker"))
    #expect(store.send("First conversation reply", in: thread))
    let first = try #require(thread.orderedMessages.last)
    #expect(store.send("Next message", in: thread))
    let next = try #require(thread.orderedMessages.last)
    #expect(store.queuedMessageIDs(in: thread).contains(next.id))

    store.cancelReply(in: thread)
    #expect(first.run?.status == .cancelled)
    #expect(worker.run?.status == .running)
    let reply = try #require(thread.orderedMessages.last)
    #expect(reply.run?.status == .running && reply.sourceMessageIDs == [next.id])
  }

  @Test func aWorkerPermissionNoticeNamesTheSpecificTask() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let runtime = Scripted()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in runtime })
    let bot = Agent(name: "Bot", runtime: .codex)
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.workingDirectory = "/tmp"
    thread.binaryPath = "/bin/echo"
    #expect(store.teachTask(name: "Test", prompt: "Describe a square", dailyMinute: nil, in: thread))
    let routine = try #require(thread.savedTasks.first)
    store.runTask(routine.id, in: thread)
    let worker = try #require(store.activeWorkers(in: thread).first)
    runtime.permissions = [PermissionRequest(id: 1, method: "request", detail: "{}")]
    var notices: [BotNotice] = []
    store.onNotice = { notices.append($0) }
    store.announcePendingPermissions()
    #expect(notices.count == 1)
    #expect(notices.first?.destination == BotNoticeDestination(threadID: thread.id, messageID: worker.id))
  }

  @Test func aFinishedWorkerPostsOnceAfterNewerMessages() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let originalUser = try #require(thread.orderedMessages.first { $0.role == .user })
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    store.apply(.text("正在查日程"), reply: worker, thread: thread)
    store.apply(.toolUse(callID: "calendar", name: "Calendar", summary: "Read calendar"),
      reply: worker, thread: thread)
    #expect(store.send("顺便问一句", in: thread))
    let newerReply = try #require(thread.orderedMessages.last)

    let messageCount = thread.messages.count
    store.apply(.text("\n\n日程已查好"), reply: worker, thread: thread)
    store.apply(.done, reply: worker, thread: thread)
    store.apply(.done, reply: worker, thread: thread)

    let delivered = try #require(thread.orderedMessages.last)
    #expect(delivered.id == worker.id)
    #expect(delivered.sequence > newerReply.sequence)
    #expect(delivered.quotedMessage?.id == originalUser.id)
    #expect(delivered.workerCompletionText.trimmingCharacters(in: .newlines) == "日程已查好")
    #expect(delivered.displayReplyText == "日程已查好")
    #expect(thread.messages.count == messageCount)
    #expect(worker.run?.status == .completed)
    #expect(worker.text == "正在查日程\n\n日程已查好")
    #expect(worker.traceRows.count == 1)
    #expect(newerReply.run?.status == .running)
  }

  @Test func aFinishedWorkerStaysInPlaceWhenNoNewerMessagesArrived() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    let messageCount = thread.messages.count
    store.apply(.text("完整日程如下"), reply: worker, thread: thread)
    store.apply(.done, reply: worker, thread: thread)

    #expect(thread.messages.count == messageCount)
    #expect(thread.orderedMessages.last?.id == worker.id)
    #expect(worker.replyToID == nil)
    #expect(worker.text == "完整日程如下")
    #expect(thread.hasUnreadTaskUpdate == true)
    #expect(thread.hasUnreadTaskFailure != true)
  }

  @Test func aFinishedWorkerPromotesLastSpokenStretchBeforeTrailingTool() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("调研并写报告", in: thread))
    let originalUser = try #require(thread.orderedMessages.first { $0.role == .user })
    let worker = try #require(dispatch(store, in: thread, task: "调研报告"))
    store.apply(.text("准备中"), reply: worker, thread: thread)
    store.apply(.toolUse(callID: "web", name: "WebSearch", summary: "search"),
      reply: worker, thread: thread)
    store.apply(.text("完整报告"), reply: worker, thread: thread)
    store.apply(.toolUse(callID: "write", name: "Write", summary: "save report"),
      reply: worker, thread: thread)
    #expect(store.send("先聊别的", in: thread))

    store.apply(.done, reply: worker, thread: thread)

    let delivered = try #require(thread.orderedMessages.last)
    #expect(delivered.id == worker.id)
    #expect(delivered.quotedMessage?.id == originalUser.id)
    #expect(worker.workerCompletionText == "完整报告")
    #expect(worker.displayReplyText == "完整报告")
  }

  @Test func aFailedWorkerPostsFailureNoticeAfterNewerMessages() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let originalUser = try #require(thread.orderedMessages.first { $0.role == .user })
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    #expect(store.send("顺便问一句", in: thread))
    let newerReply = try #require(thread.orderedMessages.last)

    store.apply(.error("Network failed with token sk-1234567890abcdef123456"), reply: worker, thread: thread)

    let delivered = try #require(thread.orderedMessages.last)
    #expect(delivered.id == worker.id)
    #expect(delivered.sequence > newerReply.sequence)
    #expect(delivered.quotedMessage?.id == originalUser.id)
    #expect(delivered.run?.status == .failed)
    #expect(delivered.run?.errorMessage?.contains("[REDACTED]") == true)
    #expect(delivered.run?.errorMessage?.contains("sk-1234567890") != true)
    #expect(thread.hasUnreadTaskUpdate == true)
    #expect(thread.hasUnreadTaskFailure == true)
    #expect(store.canRetryWorker(worker))

    store.retryWorker(worker)
    let retried = try #require(thread.orderedMessages.last { $0.previousWorkerID == worker.id })
    #expect(retried.run?.status == .running)
  }

  @Test func aFailedWorkerStaysInPlaceWhenNoNewerMessagesArrived() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))

    let messageCount = thread.messages.count
    store.apply(.error("Timed out"), reply: worker, thread: thread)

    #expect(thread.messages.count == messageCount)
    #expect(thread.orderedMessages.last?.id == worker.id)
    #expect(worker.replyToID == nil)
    #expect(worker.run?.status == .failed)
    #expect(thread.hasUnreadTaskUpdate == true)
    #expect(thread.hasUnreadTaskFailure == true)
  }

  @Test func markTaskUpdatesReadClearsUnreadFlags() throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    store.apply(.error("Timed out"), reply: worker, thread: thread)
    #expect(thread.hasUnreadTaskUpdate == true)
    #expect(thread.hasUnreadTaskFailure == true)

    store.markTaskUpdatesRead(in: thread)
    #expect(thread.hasUnreadTaskUpdate == false)
    #expect(thread.hasUnreadTaskFailure == false)
  }

  /// A worker's reply is not something the bot said in the conversation, so it
  /// must not move the cursor past what the reader wrote while it ran.
  @Test func aWorkerDoesNotAdvanceTheConversationCursor() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    // The conversation's own reply does advance the cursor: it is what the bot
    // said. What must not advance it is the worker finishing afterwards.
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    let afterConversation = thread.contextCursor
    store.apply(.done, reply: worker, thread: thread)
    #expect(thread.contextCursor == afterConversation)
  }

  /// Stopping the thread stops the background work too: the reader said stop.
  @Test func stoppingTheThreadCancelsWorkers() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))

    store.cancel(thread)
    try await Task.sleep(for: .milliseconds(50))
    #expect(worker.run?.status == .cancelled)
  }

  /// A worker that is still running is not a reason to answer queued words: the
  /// reader is waiting on the conversation's own turn, not on the background one.
  @Test func aWorkerFinishingDoesNotDrainTheQueue() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查一下日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))

    // The reader's next message starts its own turn, which is now running.
    #expect(store.send("顺便问一句", in: thread))
    let reply = try #require(
      thread.orderedMessages.last { $0.run?.status == .running && $0.dispatchedTask == nil })
    store.apply(.done, reply: worker, thread: thread)

    // The worker's finish left the conversation's own reply untouched.
    #expect(reply.run?.status == .running)
  }
}

/// The ways a worker could still reach into the conversation it runs beside.
@MainActor struct WorkerFailureTests {
  private func setup() throws -> (ModelContainer, SessionStore, ChatThread) {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in Scripted() })
    let bot = Agent(name: "Bot", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    return (container, store, thread)
  }

  private func dispatch(_ store: SessionStore, in thread: ChatThread, task: String) -> Message? {
    guard
      let reply = thread.orderedMessages.last(where: {
        $0.role == .assistant && $0.dispatchedTask == nil
      })
    else { return nil }
    reply.text = "On it.\(DispatchMarker.open){\"task\": \"\(task)\"}\(DispatchMarker.close)"
    store.apply(.done, reply: reply, thread: thread)
    #expect(!thread.messages.contains { $0.dispatchedTask == task })
    _ = try? store.applyExplicitCommand("/loki start " + task, in: thread, sourceIDs: reply.sourceMessageIDs ?? [])
    return thread.orderedMessages.last { $0.dispatchedTask != nil }
  }

  /// A worker that fails must not take the conversation's reply down with it:
  /// they are separate processes, and the reader is still waiting.
  @Test func aFailingWorkerDoesNotCancelTheConversationTurn() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    #expect(store.send("顺便问一句", in: thread))
    let conversationReply = try #require(
      thread.orderedMessages.last { $0.run?.status == .running && $0.dispatchedTask == nil })

    store.apply(.error("worker blew up"), reply: worker, thread: thread)

    #expect(worker.run?.status == .failed)
    #expect(conversationReply.run?.status == .running)
    #expect(store.isBusy(thread))
  }

  /// A worker that writes the hand-off marker anyway must not start another
  /// worker: a worker dispatching from inside a worker has no end.
  @Test func aWorkerNeverDispatchesAnotherWorker() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))
    let workersBefore = thread.orderedMessages.filter { $0.dispatchedTask != nil }.count

    worker.text = "Done.\(DispatchMarker.open){\"task\": \"再查一次\"}\(DispatchMarker.close)"
    store.apply(.done, reply: worker, thread: thread)

    let workersAfter = thread.orderedMessages.filter { $0.dispatchedTask != nil }.count
    #expect(workersAfter == workersBefore)
    // Raw agent output is preserved as inert text.
    #expect(worker.text.contains(DispatchMarker.open))
  }

  /// The reader's stop reaches background work too.
  @Test func stoppingEndsWorkers() async throws {
    let (container, store, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("查日程", in: thread))
    let worker = try #require(dispatch(store, in: thread, task: "查日程"))

    store.cancel(thread)
    try await Task.sleep(for: .milliseconds(50))
    #expect(worker.run?.status == .cancelled)
    #expect(!store.isBusy(thread))
  }
}

/// A worker that cannot even start is still a worker: its failure must not
/// reach the conversation it was meant to run beside.
@MainActor struct WorkerStartFailureTests {
  @Test func aWorkerThatCannotStartLeavesTheConversationAlone() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in Scripted() })
    let bot = Agent(name: "Bot", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"

    #expect(store.send("查日程", in: thread))
    let conversationReply = try #require(
      thread.orderedMessages.last { $0.run?.status == .running && $0.dispatchedTask == nil })

    // A worker for a runtime whose CLI is not on this machine.
    let worker = Message(role: .assistant, text: "", sequence: 99)
    worker.dispatchedTask = "查日程"
    let run = Run(status: .running)
    worker.run = run
    thread.messages.append(worker)
    bot.runtime = .agy
    thread.binaryPath = "/nonexistent/agy"
    store.startTurnForTesting("查日程", reply: worker, run: run, in: thread, agent: bot, emit: { _ in })

    #expect(run.status == .failed)
    // The reader's own reply is untouched.
    #expect(conversationReply.run?.status == .running)
  }
}

/// A worker runs in its own CLI session, so the bot's session never sees its
/// result. The prompt is what carries it back — otherwise the next turn answers
/// "I don't know yet" about work that finished minutes ago.
@MainActor struct WorkerResultRecallTests {
  private final class Recorder: RuntimeConnection {
    var permissions: [PermissionRequest] = []
    var acceptsSteering = false
    var prompts: [String] = []
    private var pending: [(RuntimeEvent) -> Void] = []
    func start(
      binary: String, directory: String, sessionID: String?, prompt: String,
      images: [AttachmentStore.Image],
      session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
    ) throws {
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
    func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
      throw RuntimeFailure("no")
    }
    func answer(_ request: PermissionRequest, approve: Bool) {}
    func cancel() { pending.removeAll() }
  }

  @Test func resultsOmittedByTheSharedBudgetStayAvailableForTheNextTurn() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in recorder })
    let bot = Agent(name: "B", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    func completedTask(_ sequence: Int, start: String, end: String) -> Message {
      let task = Message(role: .assistant,
        text: start + String(repeating: "x", count: 18_000) + end, sequence: sequence)
      task.dispatchedTask = "Task \(sequence)"
      task.run = Run(status: .completed)
      return task
    }
    let oldest = completedTask(0, start: "OLDER_RESULT", end: "OLDER_END")
    let newest = completedTask(1, start: "NEWER_RESULT", end: "NEWER_END")
    thread.messages = [oldest, newest]
    #expect(store.send("Which tasks finished?", in: thread))
    let first = try #require(recorder.prompts.last)
    #expect(first.contains("NEWER_END"))
    #expect(!first.contains("OLDER_END"))
    recorder.finish("I saw the newer result.")
    #expect(newest.run?.reportedToSessionID != nil)
    #expect(oldest.run?.reportedToSessionID == nil)

    #expect(store.send("What about the earlier task?", in: thread))
    let second = try #require(recorder.prompts.last)
    #expect(second.contains("OLDER_END"))
    #expect(!second.contains("NEWER_RESULT"))
  }

  /// The next turn's prompt contains the worker's result.
  @Test func aResumedTurnCarriesTheWorkerResult() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in recorder })
    let bot = Agent(name: "B", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"

    // Turn 1 hands work off.
    #expect(store.send("查一下", in: thread))
    let first = try #require(thread.orderedMessages.last { $0.role == .assistant })
    first.text = "On it.\(DispatchMarker.open){\"task\": \"查东西\"}\(DispatchMarker.close)"
    recorder.finish("")
    _ = try store.applyExplicitCommand("/loki start 查东西", in: thread)

    let worker = try #require(thread.orderedMessages.last { $0.dispatchedTask != nil })
    worker.text = "结果是 MAGIC_9876"
    let run = try #require(worker.run)
    store.apply(.done, reply: worker, thread: thread)
    _ = run

    // Turn 2 is a resume, and its prompt still carries the result.
    #expect(store.send("刚才结果是什么", in: thread))
    let prompt = try #require(recorder.prompts.last)
    #expect(prompt.contains("MAGIC_9876"))
  }

  /// It is sent once, not on every turn afterwards.
  @Test func aWorkerResultIsNotRepeatedEveryTurn() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in recorder })
    let bot = Agent(name: "B", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"

    #expect(store.send("查一下", in: thread))
    let first = try #require(thread.orderedMessages.last { $0.role == .assistant })
    first.text = "On it.\(DispatchMarker.open){\"task\": \"查东西\"}\(DispatchMarker.close)"
    recorder.finish("")
    _ = try store.applyExplicitCommand("/loki start 查东西", in: thread)
    let worker = try #require(thread.orderedMessages.last { $0.dispatchedTask != nil })
    // The worker is a real turn on the shared recorder: finish it so it stops
    // counting as running work.
    recorder.finish("结果是 MAGIC_9876")
    #expect(worker.text == "结果是 MAGIC_9876")
    #expect(worker.run?.status == .completed)

    // One turn that consumes the result.
    #expect(store.send("刚才结果是什么", in: thread))
    #expect(recorder.prompts.last?.contains("MAGIC_9876") == true)
    recorder.finish("不知道")
    // The finish is delivered synchronously, but the store's own bookkeeping
    // runs on the next runloop turn.
    try await Task.sleep(for: .milliseconds(50))

    // The turn after that must not repeat it.
    #expect(store.send("还有别的吗", in: thread))
    let last = recorder.prompts.last ?? ""
    #expect(!last.contains("MAGIC_9876"),
      "needsTranscript=\(thread.cliSessionID == nil) prompt=\(last.prefix(300))")
    #expect(thread.cliSessionID != nil, "cliSessionID=\(thread.cliSessionID ?? "nil")")
  }
}

@MainActor struct PersonalAgentRegressionTests {
  @Test func taskResultsAndStopsAreScopedToTheirConversation() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    var adapters: [Scripted] = []
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let adapter = Scripted()
      adapters.append(adapter)
      return adapter
    })
    func dispatch(_ name: String) throws -> (ChatThread, Message, Scripted) {
      let bot = Agent(name: name, runtime: .codex)
      bot.defaultWorkdir = "/tmp"
      container.mainContext.insert(bot)
      let thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = "/bin/echo"
      #expect(store.send("Start \(name)", in: thread))
      adapters.last?.finish("⟦dispatch⟧{\"task\":\"\(name)\"}⟦/dispatch⟧")
      _ = try store.applyExplicitCommand("/loki start " + name, in: thread)
      let task = try #require(thread.orderedMessages.last)
      return (thread, task, try #require(adapters.last))
    }
    let (a, taskA, workerA) = try dispatch("A")
    let (b, taskB, workerB) = try dispatch("B")
    #expect(taskA.sequence == taskB.sequence)
    workerA.push(.text("PARTIAL_A"))
    #expect(store.send("Check progress", in: a))
    let first = try #require(adapters.last)
    #expect(first.prompts.last?.contains("[running] A") == true)
    #expect(first.prompts.last?.contains("PARTIAL_A") == false)
    workerA.finish("_NOW_FINAL")
    workerB.finish("FINAL_B")
    #expect(store.send("Send the result", in: a))
    first.finish("Still checking")
    #expect(adapters.last?.prompts.last?.contains("PARTIAL_A_NOW_FINAL") == true)
    adapters.last?.finish("Finished")
    #expect(store.send("Send the result", in: b))
    #expect(adapters.last?.prompts.last?.contains("FINAL_B") == true)
    adapters.last?.finish("Finished")

    let (c, _, workerC) = try dispatch("C")
    let (_, taskD, workerD) = try dispatch("D")
    store.cancel(c)
    #expect(workerC.cancelled)
    #expect(!workerD.cancelled)
    #expect(taskD.run?.status == .running)
  }

  @Test func aBurstKeepsInputsAndLimitsBackgroundProcesses() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    var adapters: [Scripted] = []
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let adapter = Scripted()
      adapters.append(adapter)
      return adapter
    })
    let bot = Agent(name: "Burst", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    for number in 0..<20 { #expect(store.send("Input \(number)", in: thread)) }
    #expect(adapters.count == 1)
    adapters[0].finish("Ready")
    let prompt = try #require(adapters[1].prompts.last)
    #expect(prompt.components(separatedBy: "\n\n").count == 19)
    let markers = (0..<12).map { "⟦dispatch⟧{\"task\":\"Task \($0)\"}⟦/dispatch⟧" }
    adapters[1].finish(markers.joined())
    #expect(!thread.messages.contains { $0.isWorkerTask })
    for i in 0..<12 { _ = try store.applyExplicitCommand("/loki start Task \(i)", in: thread) }
    let workers = thread.orderedMessages.filter { $0.dispatchedTask != nil }
    #expect(workers.count == 12)
    #expect(workers.filter { $0.run?.status == .running }.count == 4)
    #expect(workers.filter { $0.run == nil }.count == 8)
    #expect(thread.messages.filter { $0.delivery == .handled }.count == 20)
    adapters[2].finish("Done")
    #expect(workers.filter { $0.run?.status == .running }.count == 4)
    #expect(workers.filter { $0.run == nil }.count == 7)
  }

  @Test func sessionResetCapsUnreportedWorkerHistory() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    var adapters: [Scripted] = []
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let adapter = Scripted()
      adapters.append(adapter)
      return adapter
    })
    let bot = Agent(name: "Cap", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"

    for index in 0..<12 {
      let worker = Message(
        role: .assistant, text: "OUT_\(index)_" + String(repeating: "x", count: 8000),
        sequence: index)
      worker.kind = .workerTask
      worker.dispatchedTask = "Task \(index)"
      worker.run = Run(status: .completed)
      thread.messages.append(worker)
    }
    thread.cliSessionID = nil
    #expect(store.send("Check summary", in: thread))
    let prompt = try #require(adapters.last?.prompts.last)
    #expect(!prompt.contains("OUT_0_"))
    #expect(!prompt.contains("OUT_3_"))
    #expect(prompt.contains("OUT_11_"))
    #expect(prompt.count < 40_000)
  }

  @Test(arguments: [false, true])
  func speakUpDoesNotDuplicateWorkerResults(alreadyReported: Bool) throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    var adapters: [Scripted] = []
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let adapter = Scripted()
      adapters.append(adapter)
      return adapter
    })
    let bot = Agent(name: "Proactive", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.proactiveMinutes = 5
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"

    let user = Message(role: .user, text: "Check logs", sequence: 0)
    let worker = Message(role: .assistant, text: "UNIQUE_WORKER_ANSWER", sequence: 1)
    worker.kind = .workerTask
    worker.dispatchedTask = "Check logs"
    worker.run = Run(status: .completed)
    let newer = Message(role: .user, text: "Also hi", sequence: 2)
    thread.messages = [user, worker, newer]
    if alreadyReported {
      _ = store.alignSession(thread, to: bot)
      thread.cliSessionID = "existing-session"
      worker.run?.reportedToSessionID = thread.cliSessionID
    }
    let now = Date.now
    thread.updatedAt = now.addingTimeInterval(-600)

    #expect(store.speakUp(thread, now: now))
    let prompt = try #require(adapters.last?.prompts.last)
    let occurrences = prompt.components(separatedBy: "UNIQUE_WORKER_ANSWER").count - 1
    #expect(occurrences == 1)
    #expect(prompt.contains("Background tasks in this conversation:") == !alreadyReported)
    if !alreadyReported {
      adapters.last?.finish("GROLLIA_SILENT")
      let sessionID = try #require(thread.cliSessionID)
      #expect(worker.run?.reportedToSessionID == sessionID)
    }
  }

  @Test func quotingWorkerCardWorksCleanly() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Q", runtime: .codex)
    container.mainContext.insert(bot)
    let thread = ChatThread(title: "T", agent: bot)
    container.mainContext.insert(thread)

    let worker = Message(role: .assistant, text: "", sequence: 0)
    worker.kind = .workerTask
    worker.dispatchedTask = "Run full diagnostic"
    thread.messages = [worker]

    #expect(worker.quotePreviewText == "Run full diagnostic")
    #expect(SessionContext.composed("Status?", quoting: worker, files: []) == "> Run full diagnostic\n\nStatus?")
  }

  @Test func replyingToACompletedWorkerIncludesTheTaskID() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-router")
    let receipt = root.appending(path: "prompt.txt")
    let script = """
      #!/usr/bin/python3 -u
      import sys,json,time,uuid
      prompt=json.loads(sys.stdin.readline())['message']['content']
      with open(\(String(reflecting: receipt.path)),'w') as f:
          f.write(prompt)
      session=str(uuid.uuid4())
      print(json.dumps({'type':'system','subtype':'init','session_id':session,'tools':[]}),flush=True)
      print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'收到'}),flush=True)
      time.sleep(0.2)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.installRouterEvidence(.init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true), binary: binary.path)
    let bot = Agent(name: "Router", runtime: .claude)
    bot.defaultWorkdir = root.path
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.workingDirectory = root.path
    thread.binaryPath = binary.path

    let worker = Message(role: .assistant, text: "竞品总结已完成", sequence: 0)
    worker.kind = .workerTask
    worker.dispatchedTask = "调研竞品方案"
    worker.run = Run(status: .completed)
    thread.messages = [worker]
    #expect(store.save())

    #expect(store.send("展开讲一下", in: thread, replyingTo: worker.id))
    for _ in 0..<300 where store.isBusy(thread) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!store.isBusy(thread))
    let captured = try String(contentsOf: receipt, encoding: .utf8)
    #expect(captured.contains("> 竞品总结已完成"))
    #expect(captured.contains("[Replying to task \(worker.id): 调研竞品方案]"))
  }

  @Test func runningWorkerSummaryIncludesStepCountAndLastTool() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    var adapters: [Scripted] = []
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      let adapter = Scripted()
      adapters.append(adapter)
      return adapter
    })
    let bot = Agent(name: "Progress", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"

    #expect(store.send("查下 APEC", in: thread))
    adapters.last?.finish("⟦dispatch⟧{\"task\":\"查 APEC\"}⟦/dispatch⟧")
    _ = try store.applyExplicitCommand("/loki start 查 APEC", in: thread)
    let worker = try #require(thread.orderedMessages.last { $0.isWorkerTask })
    store.apply(.text("PARTIAL_PROGRESS"), reply: worker, thread: thread)
    store.apply(.toolUse(callID: "c1", name: "WebSearch", summary: "APEC 2026"),
      reply: worker, thread: thread)
    store.apply(.toolResult(callID: "c1", summary: "ok", outcome: .success, duration: 2.0),
      reply: worker, thread: thread)
    store.apply(.toolUse(callID: "c2", name: "WebFetch", summary: "https://example.com"),
      reply: worker, thread: thread)
    store.apply(.toolResult(callID: "c2", summary: "ok", outcome: .success, duration: 3.0),
      reply: worker, thread: thread)

    #expect(store.send("进展如何", in: thread))
    let prompt = try #require(adapters.last?.prompts.last)
    #expect(prompt.contains("2 steps [read-only]"))
    #expect(prompt.contains("last: WebFetch"))
    #expect(!prompt.contains("PARTIAL_PROGRESS"))

    store.apply(.toolUse(callID: "c3", name: "Bash", summary: "ls"),
      reply: worker, thread: thread)
    store.apply(.toolResult(callID: "c3", summary: "ok", outcome: .success, duration: 1.0),
      reply: worker, thread: thread)
    adapters.last?.finish("还在运行")
    #expect(store.send("现在呢", in: thread))
    let promptWithWrite = try #require(adapters.last?.prompts.last)
    #expect(promptWithWrite.contains("3 steps [ran Bash]"))
    #expect(promptWithWrite.contains("last: Bash"))
  }

  @Test func routerSteerInjectsGuidanceIntoRunningWorkerWithoutRestarting() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-steer-worker")
    let workerReceipt = root.appending(path: "worker-steers.json")
    let turnFile = root.appending(path: "turn.txt")
    let script = """
      #!/usr/bin/python3 -u
      import sys,json,time,uuid
      first = json.loads(sys.stdin.readline())['message']['content']
      session = str(uuid.uuid4())
      print(json.dumps({'type':'system','subtype':'init','session_id':session,'tools':[]}),flush=True)
      if '⟦route⟧' in first:
          turn = open(\(String(reflecting: turnFile.path))).read().strip() if __import__('os').path.exists(\(String(reflecting: turnFile.path))) else '1'
          if turn == '1':
              open(\(String(reflecting: turnFile.path)),'w').write('2')
              print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'⟦route⟧{"protocol_version":2,"route_revision":1,"reply":"我去查","actions":[{"kind":"start","task":"查网络昵称土豆姐"}]}⟦/route⟧'}),flush=True)
              line = sys.stdin.readline()
              if not line:
                  sys.exit(0)
              first = json.loads(line)['message']['content']
          import re
          m = re.search(r'([0-9A-Fa-f-]{36}) \\[running\\]', first)
          tid = m.group(1) if m else ''
          out = json.dumps({'protocol_version':2,'route_revision':int(first.split('Current route_revision: ')[-1].split()[0]),'reply':'收到，已把这条线索加到正在查的任务里','actions':[{'kind':'steer','taskID':tid,'expected_revision':1,'note':'X 上很热门的一个人'}]})
          print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'⟦route⟧'+out+'⟦/route⟧'}),flush=True)
          time.sleep(0.2)
      else:
          print(json.dumps({'type':'assistant','message':{'content':[{'type':'tool_use','id':'t1','name':'WebSearch','input':{'query':'土豆姐'}}]}}),flush=True)
          line2 = sys.stdin.readline()
          steer_msg = json.loads(line2)['message']['content'] if line2 else ''
          open(\(String(reflecting: workerReceipt.path)),'w').write(json.dumps([first, steer_msg]))
          print(json.dumps({'type':'user','message':{'content':[{'tool_use_id':'t1','type':'tool_result','is_error':False,'content':'Lauren Tan'}]}}),flush=True)
          print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'已确认土豆姐是 Lauren Tan'}),flush=True)
          time.sleep(0.2)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.installRouterEvidence(.init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true), binary: binary.path)
    let bot = Agent(name: "Router", runtime: .claude)
    bot.defaultWorkdir = root.path
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.workingDirectory = root.path
    thread.binaryPath = binary.path

    #expect(store.send("查一下土豆姐", in: thread))
    for _ in 0..<300 where store.isBusy(thread) || store.activeWorkers(in: thread).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    let worker = try #require(store.activeWorkers(in: thread).first)
    for _ in 0..<200 where worker.run?.steps.isEmpty != false {
      try await Task.sleep(for: .milliseconds(10))
    }

    #expect(store.send("X 上很热门的一个人", in: thread))
    for _ in 0..<300 where store.isBusy(thread) || !store.activeWorkers(in: thread).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }

    let steers = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: workerReceipt)) as? [String])
    #expect(steers.count == 2)
    #expect(steers[1] == "X 上很热门的一个人")
    #expect(worker.run?.status == .completed)
    #expect(worker.displayReplyText == "已确认土豆姐是 Lauren Tan")
    #expect(thread.orderedMessages.filter(\.isWorkerTask).count == 1)
  }

  @Test func seedIfNeededClearsLegacyPendingConfirmationCards() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Legacy", runtime: .claude)
    container.mainContext.insert(bot)
    let thread = ChatThread(title: "Legacy", agent: bot)
    container.mainContext.insert(thread)
    let stale = Message(role: .assistant, text: "", sequence: 0)
    stale.kind = .workerTask
    stale.dispatchedTask = "Stale replacement"
    stale.requiresWorkerConfirmation = true
    thread.messages.append(stale)
    try container.mainContext.save()

    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()

    #expect(stale.requiresWorkerConfirmation == nil)
    #expect(stale.run?.status == .cancelled)
    #expect(stale.hidden)
    #expect(store.activeWorkers(in: thread).isEmpty)
  }

  @Test func followUpWhileRouterIsStartingQueuesWithoutCancellingTheFirstReply() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-queue")
    let startedFile = root.appending(path: "first-started.txt")
    let releaseFile = root.appending(path: "release.txt")
    let promptReceipt = root.appending(path: "second-prompt.txt")
    let script = """
      #!/usr/bin/python3 -u
      import os,sys,json,time,uuid
      prompt = json.loads(sys.stdin.readline())['message']['content']
      session = str(uuid.uuid4())
      print(json.dumps({'type':'system','subtype':'init','session_id':session,'tools':[]}),flush=True)
      open(\(String(reflecting: startedFile.path)),'w').write(prompt)
      for _ in range(1500):
          if os.path.exists(\(String(reflecting: releaseFile.path))):
              break
          time.sleep(0.02)
      print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'先回第一句'}),flush=True)
      line = sys.stdin.readline()
      if line:
          open(\(String(reflecting: promptReceipt.path)),'w').write(json.loads(line)['message']['content'])
          print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'再回第二句'}),flush=True)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer {
      store.cancelAll()
      withExtendedLifetime(container) {}
    }
    store.installRouterEvidence(.init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true), binary: binary.path)
    let bot = Agent(name: "Router", runtime: .claude)
    bot.defaultWorkdir = root.path
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.workingDirectory = root.path
    thread.binaryPath = binary.path

    #expect(store.send("第一句", in: thread))
    let firstReply = try #require(thread.orderedMessages.last { $0.role == .assistant })
    for _ in 0..<300 where !FileManager.default.fileExists(atPath: startedFile.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(FileManager.default.fileExists(atPath: startedFile.path))

    #expect(store.send("第二句", in: thread))
    #expect(store.queuedMessageIDs(in: thread).count == 1)
    #expect(firstReply.run?.status == .running)
    #expect(!firstReply.hidden)
    try "go".write(to: releaseFile, atomically: true, encoding: .utf8)
    for _ in 0..<500 where store.isBusy(thread) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!store.isBusy(thread))
    #expect(!firstReply.hidden)
    #expect(firstReply.run?.status == .completed)

    let visible = thread.orderedMessages.filter { !$0.hidden }
    try #require(visible.count == 4)
    #expect(visible.map(\.role) == [.user, .assistant, .user, .assistant])
    #expect(visible.map(\.text) == ["第一句", "先回第一句", "第二句", "再回第二句"])
    #expect(visible[0].delivery == .handled)
    #expect(visible[2].delivery == .handled)
    #expect(visible[1].sourceMessageIDs == [visible[0].id])
    #expect(visible[3].sourceMessageIDs == [visible[2].id])

    let capturedPrompt = try String(contentsOf: promptReceipt, encoding: .utf8)
    #expect(capturedPrompt.contains("第二句"))
    #expect(try String(contentsOf: startedFile, encoding: .utf8).contains("第一句"))
  }

  @Test func followUpWhileRouterIsAlreadyThinkingDoesNotSupersede() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-thinking-turn")
    let releaseFile = root.appending(path: "release.txt")
    let script = """
      #!/usr/bin/python3 -u
      import os,sys,json,time,uuid
      session = str(uuid.uuid4())
      line1 = sys.stdin.readline()
      if line1:
          print(json.dumps({'type':'system','subtype':'init','session_id':session,'tools':[]}),flush=True)
          print(json.dumps({'type':'stream_event','event':{'delta':{'thinking':'先想一下'}}}),flush=True)
          for _ in range(1250):
              if os.path.exists(\(String(reflecting: releaseFile.path))):
                  break
              time.sleep(0.02)
          print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'先回第一句'}),flush=True)
      line2 = sys.stdin.readline()
      if line2:
          print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'再回第二句'}),flush=True)
          time.sleep(0.1)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer {
      store.cancelAll()
      withExtendedLifetime(container) {}
    }
    store.installRouterEvidence(.init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true), binary: binary.path)
    let bot = Agent(name: "Router", runtime: .claude)
    bot.defaultWorkdir = root.path
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.workingDirectory = root.path
    thread.binaryPath = binary.path

    #expect(store.send("第一句", in: thread))
    let firstReply = try #require(thread.orderedMessages.last { $0.role == .assistant })
    for _ in 0..<1000
    where store.activity(for: firstReply)?.stage != .thinking && firstReply.run?.status == .running {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.activity(for: firstReply)?.stage == .thinking)

    #expect(store.send("第二句", in: thread))
    try "go".write(to: releaseFile, atomically: true, encoding: .utf8)

    for _ in 0..<1000 {
      let completedCount = thread.orderedMessages.count {
        $0.role == .assistant && !$0.hidden && $0.run?.status == .completed
      }
      if !store.isBusy(thread) && completedCount == 2 { break }
      try await Task.sleep(for: .milliseconds(10))
    }

    #expect(!store.isBusy(thread))
    #expect(!firstReply.hidden)
    #expect(firstReply.run?.status == .completed)
    #expect(firstReply.text == "先回第一句")

    let completedReplies = thread.orderedMessages.filter {
      $0.role == .assistant && !$0.hidden && $0.run?.status == .completed
    }
    #expect(completedReplies.count == 2)
    #expect(completedReplies.last?.text == "再回第二句")
    let users = thread.orderedMessages.filter { $0.role == .user }
    #expect(users.count == 2)
    #expect(users.allSatisfy { $0.delivery == .handled })
  }

  @Test func originPromptStripsLeadingQuoteFromUserMessage() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let bot = Agent(name: "QuoteClean", runtime: .claude)
    container.mainContext.insert(bot)
    let thread = ChatThread(title: "QuoteClean", agent: bot)
    container.mainContext.insert(thread)

    let user = Message(
      role: .user,
      text: "> 中文圈的二手报道（2026-11-09 起）主要转述...\n\n她新写了一个自动化一切的文章吧，给我找找，总结下",
      sequence: 0)
    let worker = Message(role: .assistant, text: "", sequence: 1)
    worker.kind = .workerTask
    worker.dispatchedTask = "Search Lauren Tan automation article"
    worker.sourceMessageIDs = [user.id]
    thread.messages = [user, worker]

    #expect(store.originPrompt(for: worker, in: thread) == "她新写了一个自动化一切的文章吧，给我找找，总结下")
  }
}
