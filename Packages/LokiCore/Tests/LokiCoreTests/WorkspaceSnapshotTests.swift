import Foundation
import SwiftData
import Testing

@testable import LokiCore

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
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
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
      let store = SessionStore(context: container.mainContext)
      let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
      threadID = try #require(bot.botThreadID)
      let draft = store.workspaceComposerDraft(in: threadID)
      draft.text = "重启后还在"
      draft.replyToID = nil
      store.persistWorkspaceDraft(in: threadID)
      let thread = try #require(store.fetchThread(threadID))
      store.syncComposerDraft(in: thread)
      #expect(store.save())
    }

    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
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
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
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
      draft.text = "防抖草稿"
      client.persistDraft(in: threadID, debounced: true)
      #expect(store.workspaceDraft(threadID)?.text == "防抖草稿")
      client.syncAllDrafts()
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
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Ada", runtime: .claude, workdir: "/tmp"))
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
}
