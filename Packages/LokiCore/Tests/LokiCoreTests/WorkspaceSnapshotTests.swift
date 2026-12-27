import Foundation
import Observation
import SwiftData
import Synchronization
import Testing

@testable import LokiCore

// Keep send tests independent of installed CLIs and callbacks after SwiftData teardown.
@MainActor private final class SnapshotConnection: RuntimeConnection {
  let permissions: [PermissionRequest] = []
  let acceptsSteering = false
  func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image], session: @escaping (String) -> Void,
    emit: @escaping (RuntimeEvent) -> Void) throws {
    emit(.done)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {}
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}

@MainActor struct WorkspaceSnapshotTests {
  @Test func catalogKeepsStableIDsAndRefreshesAfterSave() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
    store.refreshWorkspaceAfterExternalChange()
    let catalog = store.workspaceCatalog()
    #expect(catalog.agents.contains { $0.id == bot.id && $0.name == "Ada" })
    let home = try #require(bot.botThreadID)
    #expect(catalog.threads.contains { $0.id == home && $0.agentID == bot.id })
    #expect(catalog.cursor.revision > 0)

    #expect(store.renameBot(bot, to: "Lin"))
    store.refreshWorkspaceAfterExternalChange()
    let refreshed = store.workspaceCatalog()
    #expect(refreshed.agents.contains { $0.id == bot.id && $0.name == "Lin" })
    #expect(refreshed.cursor > catalog.cursor)
  }

  @Test func commandIDsAreDedupedAcrossReplay() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in SnapshotConnection() })
    let bot = try #require(store.createBot(name: "Ada", runtime: .codex, workdir: "/tmp"))
    let threadID = try #require(bot.botThreadID)
    let command = WorkspaceCommand(
      body: .send(threadID: threadID, prompt: "只发一次", attachments: [], replyTo: nil,
        preservingDraft: false))
    let first = store.applyWorkspaceCommand(command)
    #expect(first.succeeded)
    #expect(!first.duplicate)
    let conversation = try #require(store.workspaceConversation(threadID))
    let userCount = conversation.messages.filter { $0.role == .user }.count
    #expect(userCount == 1)

    let replay = store.applyWorkspaceCommand(command)
    #expect(replay.duplicate)
    #expect(replay.succeeded)
    let again = try #require(store.workspaceConversation(threadID))
    #expect(again.messages.filter { $0.role == .user }.count == 1)
  }

  @Test func draftsSurviveRestartAndDoNotResurrectAfterSend() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "loki-workspace-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "store.db")

    let threadID: UUID
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext, makeCodex: { _ in SnapshotConnection() })
      let bot = try #require(store.createBot(name: "Ada", runtime: .codex, workdir: "/tmp"))
      threadID = try #require(bot.botThreadID)
      let draft = store.workspaceComposerDraft(in: threadID)
      draft.text = "重启后还在"
      draft.replyToID = nil
      store.persistWorkspaceDraft(in: threadID)
      let thread = try #require(store.fetchThread(threadID))
      store.syncComposerDraft(in: thread)
      #expect(store.save())
      store.workspaceRuntime.flushPendingJournalIfNeeded(blocking: true)
    }

    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext, makeCodex: { _ in SnapshotConnection() })
      defer { store.workspaceRuntime.flushPendingJournalIfNeeded(blocking: true) }
      let restored = store.workspaceComposerDraft(in: threadID)
      #expect(restored.text == "重启后还在")
      #expect(store.workspaceDraft(threadID)?.text == "重启后还在")

      let command = WorkspaceCommand(
        body: .send(threadID: threadID, prompt: "重启后还在", attachments: [], replyTo: nil,
          preservingDraft: false))
      #expect(store.applyWorkspaceCommand(command).succeeded)
      #expect(store.applyWorkspaceCommand(command).duplicate)
      let conversation = try #require(store.workspaceConversation(threadID))
      #expect(conversation.messages.filter { $0.role == .user && $0.text == "重启后还在" }.count == 1)
    }
  }

  @Test func cursorGapRequiresSnapshotReload() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
    store.refreshWorkspaceAfterExternalChange()
    let start = store.workspaceCursor
    for index in 0..<(WorkspaceRuntime.revisionLimit + 3) {
      #expect(store.renameBot(bot, to: "Ada\(index)"))
      store.refreshWorkspaceAfterExternalChange()
    }
    let stale = store.workspaceDeltas(since: start)
    #expect(stale.gap)
    let client = WorkspaceClient(store: store)
    client.recoverFromGap()
    #expect(client.catalog.agents.contains { $0.name.hasPrefix("Ada") })
    #expect(client.cursor == store.workspaceCursor)
  }

  @Test func handoffDTORoundTripsCatalogAndConversation() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
    let threadID = try #require(bot.botThreadID)
    let data = try store.encodeWorkspaceHandoff(threadIDs: [threadID])
    let decoded = try store.applyWorkspaceHandoff(data)
    #expect(decoded.catalog.agents.contains { $0.id == bot.id })
    #expect(decoded.conversations.contains { $0.thread.id == threadID })
    #expect(decoded.cursor == store.workspaceCursor)
  }

  @Test func reactionAndSettingsCommandsRefreshSnapshots() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in SnapshotConnection() })
    let bot = try #require(store.createBot(name: "Ada", runtime: .codex, workdir: "/tmp"))
    let threadID = try #require(bot.botThreadID)
    let send = store.applyWorkspaceCommand(
      .init(body: .send(threadID: threadID, prompt: "你好", attachments: [], replyTo: nil,
        preservingDraft: false)))
    #expect(send.succeeded)
    let message = try #require(store.workspaceConversation(threadID)?.messages.first { $0.role == .user })
    #expect(store.applyWorkspaceCommand(.init(body: .setReaction(messageID: message.id, reaction: "👍")))
      .succeeded)
    #expect(store.workspaceConversation(threadID)?.messages.first { $0.id == message.id }?.reaction == "👍")
    #expect(store.applyWorkspaceCommand(
      .init(body: .updateBot(agentID: bot.id, settings: .init(about: "盯发布")))).succeeded)
    #expect(store.workspaceAgent(bot.id)?.about == "盯发布")
  }

  @Test func debouncedDraftFlushesOnSaveAndSurvivesRestart() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "loki-debounced-draft-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "store.db")

    let threadID: UUID
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
      threadID = try #require(bot.botThreadID)
      let client = store.workspaceClient
      let draft = client.composerDraft(in: threadID)
      draft.updateFromEditor("防抖草稿", cursorUTF16: 4)
      client.persistDraft(in: threadID, debounced: true)
      #expect(store.workspaceDraft(threadID)?.text == "防抖草稿")
      client.syncAllDrafts()
      store.workspaceRuntime.flushPendingJournalIfNeeded(blocking: true)
    }

    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      #expect(store.workspaceComposerDraft(in: threadID).text == "防抖草稿")
    }
  }

  @Test func unwatchAndMessageCacheInvalidationStayConsistent() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in SnapshotConnection() })
    let bot = try #require(store.createBot(name: "Ada", runtime: .codex, workdir: "/tmp"))
    let threadID = try #require(bot.botThreadID)
    let client = store.workspaceClient
    _ = client.conversation(threadID)
    #expect(client.apply(.send(
      threadID: threadID, prompt: "原始消息", attachments: [], replyTo: nil,
      preservingDraft: false)).succeeded)
    let msgID = try #require(client.messages(in: threadID).first { $0.role == .user }?.id)
    #expect(client.apply(.setReaction(messageID: msgID, reaction: "🔥")).succeeded)
    #expect(client.messages(in: threadID).first { $0.id == msgID }?.reaction == "🔥")

    client.unwatch(threadID)
    let model = try #require(store.fetchMessage(msgID))
    model.reaction = "🎉"
    #expect(store.save())
    store.publishWorkspaceSnapshotIfDirty()
    _ = client.pull()

    let reloaded = try #require(client.conversation(threadID))
    #expect(reloaded.messages.first { $0.id == msgID }?.reaction == "🎉")
  }

  private func addThread(_ store: SessionStore, name: String) throws -> ChatThread {
    let bot = try #require(store.createBot(name: name, runtime: .claude, workdir: "/tmp"))
    let id = try #require(bot.botThreadID)
    return try #require(store.fetchThread(id))
  }

  @Test func streamingOnlyInvalidatesTheObservedThread() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let a = try addThread(store, name: "A")
    let b = try addThread(store, name: "B")
    let reply = Message(role: .assistant, text: "", sequence: 0)
    reply.run = Run(status: .running)
    a.messages.append(reply)
    try container.mainContext.save()
    store.activeReplyByID[reply.id] = reply
    store.coalescesStreamUI = true
    let client = store.workspaceClient
    let aID = a.id, bID = b.id
    let catalog = Mutex(0), other = Mutex(0), current = Mutex(0)
    withObservationTracking {
      _ = client.catalog
    } onChange: { catalog.withLock { $0 += 1 } }
    withObservationTracking {
      _ = client.conversation(bID)
    } onChange: { other.withLock { $0 += 1 } }
    for index in 1...50 {
      withObservationTracking {
        _ = client.conversation(aID)
      } onChange: { current.withLock { $0 += 1 } }
      store.apply(.text("字"), reply: reply, thread: a)
      store.flushStreamUI()
      if index.isMultiple(of: 10) {
        #expect(store.save(streamingCheckpoint: (aID, reply.id)))
        #expect(!store.workspaceRuntime.fullRebuildThreads.contains(aID))
        #expect(store.workspaceRuntime.dirtyMessagesByThread[aID] == [reply.id])
      }
      store.publishWorkspaceSnapshotIfDirty()
      #expect(client.pull())
      #expect(client.conversation(aID)?.messages.last?.text == String(repeating: "字", count: index))
      #expect(client.conversation(aID)?.cursor == client.cursor)
      #expect(client.conversations[aID] == client.conversation(aID))
    }
    #expect(current.withLock { $0 } == 50)
    #expect(other.withLock { $0 } == 0)
    #expect(catalog.withLock { $0 } == 0)
    #expect(client.catalog.cursor < client.cursor)
    #expect(client.pull())
  }

  @Test func streamingUsageMatchesTrimmedScalarScan() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let thread = try addThread(store, name: "Usage")
    let reply = Message(role: .assistant, text: "", sequence: 1)
    reply.run = Run(status: .running)
    thread.messages = [Message(role: .user, text: " a中 ", sequence: 0), reply]
    try container.mainContext.save()
    store.activeReplyByID[reply.id] = reply
    store.refreshWorkspaceAfterExternalChange()
    _ = store.workspaceContextUsage(for: thread.id)
    for text in ["  \n", "  \ne", "  \ne\u{301} 　", "  \ne\u{301} 　中文\t",
      "  \ne\u{301} 　中文\tabc", "a completely different longer text", "换", "换 😀  ", "", "hidden", "worker", "shown"] {
      reply.text = text
      reply.hidden = text == "hidden"
      if text == "worker" { reply.kind = .workerTask }
      if text == "shown" { reply.run?.status = .completed }
      store.markWorkspaceDirty(threadID: thread.id, messageID: reply.id)
      store.publishWorkspaceSnapshotIfDirty()
      var quarters = 0
      for message in thread.messages where !message.hidden && !message.isInFlightWorker {
        for scalar in message.text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
          quarters += scalar.isASCII ? 1 : 4
        }
      }
      #expect(store.workspaceRuntime.estimatedUsageCache[thread.id]?.quarters == quarters)
      let usage = try #require(store.workspaceContextUsage(for: thread.id))
      #expect(usage.usedTokens == (quarters + 3) / 4)
      #expect(usage.isEstimated)
    }
  }

  @Test func cachedDraftAndHistorySurviveMissingBackingRow() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let thread = try addThread(store, name: "History")
    let id = thread.id
    thread.messages = ["first", " second ", "second", "third"].enumerated().map {
      Message(role: .user, text: $0.element, sequence: $0.offset)
    }
    try container.mainContext.save()
    store.refreshWorkspaceAfterExternalChange()
    _ = try #require(store.workspaceConversation(id))
    let draft = store.workspaceComposerDraft(in: id)
    draft.text = "memory"
    container.mainContext.delete(thread)
    try container.mainContext.save()
    #expect(store.fetchThread(id) == nil)
    for _ in 0..<3 {
      #expect(store.workspaceComposerDraft(in: id) === draft)
      #expect(store.workspacePromptHistory(in: id, limit: 2) == ["second", "third"])
    }
  }

  @Test func journalSkipsSupersededWritesAndDrainsOnShutdown() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let container = try Persistence.makeContainer(at: directory.appending(path: "store.db"))
    let store = SessionStore(context: container.mainContext)
    let runtime = store.workspaceRuntime
    let url = try #require(runtime.journalURL)
    let gate = DispatchSemaphore(value: 0)
    let stalled = Mutex(false), staleWritten = Mutex(false)
    WorkspaceRuntime.journalQueue.async {
      if gate.wait(timeout: .now() + 5) == .timedOut { stalled.withLock { $0 = true } }
    }
    let first = UUID(), second = UUID()
    runtime.remember(.init(commandID: first, succeeded: true))
    #expect(runtime.journalDirty)
    runtime.flushPendingJournalIfNeeded()
    WorkspaceRuntime.journalQueue.async {
      staleWritten.withLock { $0 = FileManager.default.fileExists(atPath: url.path) }
    }
    runtime.remember(.init(commandID: second, succeeded: true))
    runtime.saveJournal()
    gate.signal()
    runtime.flushPendingJournalIfNeeded(blocking: true)
    #expect(!stalled.withLock { $0 })
    #expect(!staleWritten.withLock { $0 })
    func persisted() throws -> [UUID] {
      try JSONDecoder().decode(WorkspaceJournal.self, from: Data(contentsOf: url)).appliedCommandIDs
    }
    #expect(try persisted() == [first, second])
    let third = UUID()
    runtime.remember(.init(commandID: third, succeeded: true))
    runtime.flushPendingJournalIfNeeded(blocking: true)
    #expect(try persisted() == [first, second, third])
  }
}
