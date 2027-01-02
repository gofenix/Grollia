import Foundation
import SwiftData
import Testing

@testable import LokiCore

/// A connection that holds its turn open until the test releases it, so the
/// window a reader types into is real.
@MainActor private final class Holding: RuntimeConnection {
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
  /// Finishes the turn that is currently open.
  func finish(_ text: String) {
    guard !pending.isEmpty else { return }
    let emit = pending.removeFirst()
    emit(.text(text))
    emit(.done)
  }
  var isHolding: Bool { !pending.isEmpty }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("Holding does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { pending.removeAll() }
}

@MainActor struct QueueTests {
  private func setup() throws -> (ModelContainer, SessionStore, Holding, ChatThread) {
    let container = try Persistence.makeContainer(inMemory: true)
    let holding = Holding()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in holding })
    let bot = Agent(name: "Colleague", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    return (container, store, holding, thread)
  }

  /// The point of the whole queue: a chat never refuses what the reader typed.
  @Test func aMessageSentWhileBusyIsTakenAtOnce() throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    #expect(store.isBusy(thread))

    #expect(store.send("second", in: thread))
    // It is the reader's message in the transcript immediately, not later.
    let users = thread.orderedMessages.filter { $0.role == .user }.map(\.text)
    #expect(users == ["first", "second"])
    // Only the first turn has started; the second waits for it. The prompt also
    // carries the app's hand-off protocol after the reader's words.
    #expect(holding.prompts.count == 1)
    #expect(holding.prompts.first?.hasPrefix("first") == true)
  }

  @Test(arguments: [false, true]) func reopeningOnlyResumesInputsThatNeverStarted(
    gracefulShutdown: Bool
  ) throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "reopen.store")
    do {
      let container = try Persistence.makeContainer(at: url)
      let runtime = Holding()
      let store = SessionStore(context: container.mainContext, makeCodex: { _ in runtime })
      let bot = Agent(name: "Colleague", runtime: .codex)
      container.mainContext.insert(bot)
      let thread = try #require(store.homeThread(for: bot))
      thread.workingDirectory = directory.path
      thread.binaryPath = "/bin/echo"
      #expect(store.send("ALREADY_STARTED", in: thread))
      #expect(store.send("ONLY_QUEUED", in: thread))
      #expect(runtime.prompts.count == 1)
      if gracefulShutdown { store.cancelAll() }
    }

    let container = try Persistence.makeContainer(at: url)
    let runtime = Holding()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in runtime })
    defer { store.cancelAll() }
    try store.seedIfNeeded()
    let threads = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
    let thread = try #require(threads.first { $0.title == "Colleague" })
    let inputs = thread.orderedMessages.filter { $0.role == .user }
    #expect(inputs.map(\.delivery) == [.failed, .pending])
    let interrupted = try #require(thread.orderedMessages.first { $0.role == .assistant })
    #expect(interrupted.run?.status == .cancelled)
    store.resumePendingWork()
    let prompt = try #require(runtime.prompts.first)
    #expect(prompt.contains("ONLY_QUEUED"))
    #expect(!prompt.contains("ALREADY_STARTED"))
    runtime.finish("Handled the queued input.")
    store.retryReply(interrupted, in: thread)
    #expect(runtime.prompts.last?.contains("ALREADY_STARTED") == true)
  }

  /// A colleague reads everything you said before answering.
  @Test func homeLabWaitsForItsOwnQueuedReply() async throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("desktop", in: thread))
    thread.draft = "unsent"
    let result = Task { @MainActor in
      await store.homeLabSend("mobile", in: thread, whileConnected: { true })?.id
    }
    for _ in 0..<100 where !thread.messages.contains(where: { $0.text == "mobile" }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    holding.finish("desktop response")
    let id = try #require(await result.value)
    let reply = try #require(thread.messages.first { $0.id == id })
    #expect(reply.id != thread.orderedMessages.first { $0.role == .assistant }?.id)
    #expect(thread.draft == "unsent")
    holding.finish("mobile response")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(reply.text == "mobile response")
  }

  @Test func queuedMessagesAreAnsweredTogetherAfterTheTurn() async throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    #expect(store.send("second", in: thread))
    #expect(store.send("third", in: thread))

    holding.finish("done one")
    for _ in 0..<200 where !holding.isHolding { try await Task.sleep(for: .milliseconds(10)) }
    #expect(holding.prompts.count == 2)
    // One turn for both queued messages, in the order they were typed.
    #expect(holding.prompts.last?.contains("second") == true)
    #expect(holding.prompts.last?.contains("third") == true)

    holding.finish("done two")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!store.isBusy(thread))
    let replies = thread.orderedMessages.filter { $0.role == .assistant }
    #expect(replies.count == 2)
    // The reader's words come first, then the answer: never the other way round.
    #expect(thread.orderedMessages.last?.role == .assistant)
  }

  @Test func anInputSentDuringAReplyKeepsItsAttachmentAndQuote() throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    thread.workingDirectory = directory.path
    #expect(store.send("Original context", in: thread))
    let original = try #require(thread.orderedMessages.first)
    let file = AttachmentStore.Pending(filename: "notes.txt", mimeType: "text/plain", data: Data("notes".utf8))
    #expect(store.send("Use these notes", in: thread, attachments: [file], replyingTo: original.id))
    let queued = try #require(thread.orderedMessages.last)
    defer { queued.attachments.forEach(AttachmentStore.remove) }
    #expect(queued.replyToID == original.id && queued.attachments.count == 1)
    holding.finish("Ready")
    let prompt = try #require(holding.prompts.last)
    #expect(prompt.contains("> Original context"))
    #expect(prompt.contains("notes.txt"))
    #expect(queued.delivery == .pending)
  }

  @Test func recallRestoresTheEntireDraftWithoutTouchingTheActiveTurn() throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("Current", in: thread))
    let current = try #require(thread.orderedMessages.first)
    let file = AttachmentStore.Pending(filename: "recall.txt", mimeType: "text/plain",
      data: Data("retained".utf8))
    #expect(store.send("Later", in: thread, attachments: [file], replyingTo: current.id))
    let queued = try #require(thread.orderedMessages.last)
    let id = queued.id
    let storedFile = try #require(queued.attachments.first?.url)
    #expect(store.queuedMessageIDs(in: thread) == Set([id]))
    #expect(!store.recallQueuedMessage(current.id, in: thread))

    let draft = store.composerDraft(in: thread)
    thread.draft = "Do not overwrite"
    #expect(!store.recallQueuedMessage(id, in: thread))
    #expect(thread.draft == "Do not overwrite")
    thread.draft = ""

    #expect(store.recallQueuedMessage(id, in: thread))
    #expect(store.composerDraft(in: thread) === draft)
    #expect(store.queuedMessageIDs(in: thread).isEmpty)
    #expect(!thread.messages.contains { $0.id == id })
    #expect(thread.draft == "Later")
    #expect(draft.replyToID == current.id)
    #expect(draft.attachments.first?.data == file.data)
    #expect(!FileManager.default.fileExists(atPath: storedFile.path))
    #expect(holding.prompts.count == 1 && holding.isHolding)
  }

  /// A stopped turn must not answer what was queued behind it.
  @Test func cancellingDropsTheQueueAndTheProcess() async throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    #expect(store.send("second", in: thread))
    store.cancel(thread)
    try await Task.sleep(for: .milliseconds(80))
    #expect(!store.isBusy(thread))
    #expect(holding.prompts.count == 1)
  }

  /// A reply keeps the place it started in.
  ///
  /// A chat reads as a timeline: the answer sits where it began, and anything
  /// typed after it lands below. Moving the answer to the end would rewrite the
  /// order things happened in.
  @Test func aReplyKeepsItsPlaceWhileMoreArrives() throws {
    let (container, store, _, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    #expect(store.send("second", in: thread))
    let ordered = thread.orderedMessages
    #expect(ordered.map(\.role) == [.user, .assistant, .user])
    #expect(ordered[1].run?.status == .running)
    // And the answer still comes after the question it answers.
    #expect(ordered[0].text == "first")
    #expect(ordered[2].text == "second")
  }

  /// Every message keeps the order it was typed in, and the reply that answers
  /// the whole burst sits after all of them.
  @Test func aQueuedAnswerFollowsTheBurstItAnswers() async throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    #expect(store.send("second", in: thread))
    #expect(store.send("third", in: thread))
    holding.finish("done one")
    for _ in 0..<200 where !holding.isHolding { try await Task.sleep(for: .milliseconds(10)) }
    holding.finish("done two")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    let ordered = thread.orderedMessages
    #expect(ordered.map(\.role) == [.user, .assistant, .user, .user, .assistant])
    #expect(ordered[2].text == "second")
    #expect(ordered[3].text == "third")
  }

  /// A stopped turn must not leave a process behind.
  @Test func stoppingEndsTheProcess() async throws {
    let (container, store, holding, thread) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    store.cancel(thread)
    try await Task.sleep(for: .milliseconds(50))
    #expect(!store.isBusy(thread))
    // A new message after stopping starts a fresh turn, not a resumed one.
    #expect(store.send("second", in: thread))
    #expect(holding.prompts.count == 2)
  }
}
